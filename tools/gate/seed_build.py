"""One compiler build per mode and set of seed, source and native tool inputs."""
from contextlib import contextmanager
import fcntl
import os
import platform
from pathlib import Path
import shutil
import stat
import sys
import time
from typing import NamedTuple

from bootstrap import seed
import compiler_package
import shared_build
from shared_build import baseline

PUBLIC_SOURCE = '4e47a8d768f189b28950931a70d198ba56a717ff'
STORE = shared_build.STORE.with_name(f'kova-native-{os.geteuid()}')


class PublicSeed(NamedTuple):
    source: str
    manifest: str
    archive: str


PUBLIC = {
    'linux-x86_64': PublicSeed(PUBLIC_SOURCE,
                               'c7317a9e1355668ef227fccd32be0926e16ae798d76499da92a18894fad5755c',
                               'c36b68c1414567c30537efa7b06f9ff78614ed37525c1192f1ac6f54e8fffaca'),
    'linux-arm64': PublicSeed(PUBLIC_SOURCE,
                              '4e4975cb38fa93dfe4f339b9b313f57d11f95ff5d178b1c8c43a6a589b9ea787',
                              'f57dbcf4725ecbedd47ee132d6909949e589dcda1113d817ca4b7cba04488b5e'),
    'macos-arm64': PublicSeed(PUBLIC_SOURCE,
                              '2df76e26fc53d08b803c132681d647ed9face410c3dd3802bd515c071ef2701b',
                              'a59322ccd9f9976fbf041971f3c3cb4885f1a66dcd4f789a4946916541c724c7'),
}


def location(pin):
    path = Path.home() / '.local/share/kova/seeds' / pin
    if not (path / 'manifest.json').is_file():
        raise ValueError(f'missing seed {path}; install it with: python3 tools/gate/workflow.py seed')
    return path.resolve(strict=True)


def linux_host():
    return {'aarch64': 'linux-arm64', 'x86_64': 'linux-x86_64'}[platform.machine()]


def main_builder():
    pin = PUBLIC['macos-arm64' if sys.platform == 'darwin' else linux_host()]
    return dict(manifest=pin.manifest, archive=pin.archive)


def sources(directory, parts=None):
    """One digest of a tree or, with `parts`, of those entries of it alone."""
    def fail(error):
        raise error

    files = {}
    for base, dirs, names in os.walk(directory, onerror=fail):
        if parts and base == str(directory):
            dirs[:] = [name for name in dirs if name in parts]
            names = [name for name in names if name in parts]
        if 'kova-out' in dirs:
            dirs.remove('kova-out')
        for name in dirs + names:
            path = Path(base, name)
            seed.require(not path.is_symlink(), f'unexpected compiler input symlink: {path}')
            files[str(path.relative_to(directory))] = None if path.is_dir() else seed.digest(path)
    return baseline.digest(files)


def compiler_sources(root):
    return sources(root, compiler_package.PARTS)


def toolchain():
    # The builder sees only the copied compiler sources, its own pinned runtime,
    # std, the vendored C reader and system tools. No checkout outputs or user caches.
    ld = str(seed.linker() or '/usr/bin/ld')
    tools = [('/usr/bin', 1), ('/etc/ld.so.cache', 0),
             ('/usr/include', sys.maxsize), ('/usr/local/include', sys.maxsize),
             ('/usr/lib/gcc', sys.maxsize), ('/usr/libexec/gcc', sys.maxsize),
             ('/usr/lib', 1), ('/usr/lib64', 1)]
    # The linker apart: what is keyed by its content, wherever it is, needs only the rest.
    return dict(linker=ld, linker_file=baseline.tool_files([(ld, 0)]), tools=baseline.tool_files(tools),
                system=list(os.uname()), cpu=baseline.cpu_identity())


def inputs(root, builder, compiler_mode, pin, *, reader_host=None):
    recipe = [Path(__file__), Path(seed.__file__), Path(__file__).with_name('verify_switch.py'),
              Path(__file__).parents[1] / 'cread.py']
    return dict(seed=pin, mode=compiler_mode, path=str(builder), compiler=compiler_sources(root), toolchain=toolchain(),
                reader=sources(root / 'vendor/cread' / (reader_host or linux_host())),
                recipe=[baseline.file_digest(path) for path in recipe])


def compiler_digest(key, binary):
    # A compiler and its checksum from another build must not validate under this key.
    return baseline.digest([key, seed.digest(binary)])


@contextmanager
def incremental_environment(out, env):
    # Each private copy is another checkout of one project to the seed. Give
    # it a common identity without pointing it into the actual repository.
    baseline.private_store(STORE)
    (out / '.git').write_text(f'gitdir: {STORE}\n')
    # A failure may require discarding the seed cache. Never remove it under a builder.
    with shared_build.flock(STORE / '.lock', fcntl.LOCK_SH, wait='waiting for seed cache'):
        yield dict(env, XDG_CACHE_HOME=str(STORE), KOVA_CACHE_MIB='1024')


def stage_compiler(key, binary):
    stage = STORE / f'stage-{key}'
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir()
    shared_build.clone(binary, stage / 'kova')
    (stage / 'kova').chmod(0o555)
    (stage / 'sha256').write_text(compiler_digest(key, binary))
    return stage


def recheck(binary, clean, metadata=None):
    if seed.digest(binary) == seed.digest(clean):
        return 'Incremental compiler matches a clean build; the failure stands.'
    # Only Linux keeps whole compilers. Replace the suspect entry while no
    # reader can see the gap. The clean compiler also stays in the failure log.
    key = baseline.digest(['incremental', metadata])
    with shared_build.flock(shared_build.bucket(STORE, key), fcntl.LOCK_EX, wait='waiting for compiler'), \
            shared_build.flock(STORE / '.lock', fcntl.LOCK_EX, wait='waiting for seed builds'):
        if (STORE / 'kova').exists():
            shutil.rmtree(STORE / 'kova')
        if metadata is not None:
            stage = stage_compiler(key, clean)
            if (STORE / key).exists():
                shutil.rmtree(STORE / key)
            baseline.publish(stage, STORE / key, metadata)
    return f'Incremental compiler DIFFERS from a clean build; cleared the seed cache. Retry fast. Clean compiler: {clean}'


def candidate(root, out, build, deps, compiler_mode, pin, *, fast):
    start = time.monotonic()
    builder = location(pin)
    work = out / 'work'
    work.mkdir()
    env = seed.environment(builder, pin, work)
    # Link the current C reader, not the historical kit used for seed reproduction.
    env.pop('LIBRARY_PATH')
    env.update(deps)
    metadata = inputs(root, builder, compiler_mode, pin)
    seed.require(compiler_sources(out / 'compiler') == metadata['compiler'], 'compiler inputs changed while copying')
    # A clean build must never take the product of an incremental build.
    incremental = fast and compiler_mode == 'development'
    fast_key = baseline.digest(['incremental', metadata])
    key = fast_key if incremental else baseline.digest(metadata)
    binary = out / 'dev/bin/kova'
    entry = STORE / key
    baseline.private_store(STORE)
    with shared_build.flock(shared_build.bucket(STORE, key), fcntl.LOCK_EX, wait=f'waiting for compiler {key[:12]}'):
        with shared_build.flock(STORE / '.lock', fcntl.LOCK_SH, wait='waiting for compiler store'):
            hit = baseline.stored(entry, metadata)
            if hit:
                stored = entry / 'kova'
                seed.require(stored.lstat().st_mode == (stat.S_IFREG | 0o555), 'invalid stored compiler mode')
                binary.parent.mkdir(parents=True)
                shared_build.clone(stored, binary)
                seed.require(compiler_digest(key, binary) == (entry / 'sha256').read_text(),
                             'stored compiler digest mismatch')
                os.utime(entry)
        if not hit:
            if incremental:
                with incremental_environment(out, env) as cached:
                    build(Path(env['KOVA']), 'dev', cached)
            else:
                build(Path(env['KOVA']), 'dev', env)
        seed.verify(builder, pin)
        seed.require(inputs(root, builder, compiler_mode, pin) == metadata, 'compiler build inputs changed')
        if not hit:
            stage = stage_compiler(key, binary)
            with shared_build.flock(STORE / '.lock', fcntl.LOCK_SH, wait='waiting for compiler store'):
                if not fast and baseline.stored(STORE / fast_key, metadata):
                    seed.require(seed.digest(STORE / fast_key / 'kova') == seed.digest(binary),
                                 'incremental compiler differs from clean build')
                baseline.publish(stage, entry, metadata)
    shared_build.prune(STORE, key)
    identity = (f'builder: seed sha256={seed.digest(builder / "bin/kova")} manifest={pin} '
                f'key={key} {"hit" if hit else "miss"} {time.monotonic() - start:.1f}s')
    return binary, identity, metadata, env
