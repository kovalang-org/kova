"""One compiler build per mode and set of seed, source and native tool inputs."""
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

PIN = 'd6f98ddd00e942e7b404ee80ea611fe14ce7400cd2ca929356785cacce243bff'
PUBLIC_SOURCE = '90fd482be5dec8e52f5e13f4014cfcbd7383a5aa'
PUBLIC_PIN = 'b3b3e6c8f269e93a7360c814ccc628aa4032d09a9716dc68cbad5c05e81a2e8c'
PUBLIC_ARCHIVE = '849e68d0d4e4e5a808b56471cd06494bf01d0491b2de8acbbf6206483edf0677'
STORE = shared_build.STORE.with_name(f'kova-native-{os.geteuid()}')


class PublicSeed(NamedTuple):
    source: str
    manifest: str
    archive: str


PUBLIC = {
    'linux-x86_64': PublicSeed(PUBLIC_SOURCE, PUBLIC_PIN, PUBLIC_ARCHIVE),
    'linux-arm64': PublicSeed(PUBLIC_SOURCE,
                              '0f5408f3b60e5e8d0e511391ce515270fc447255a2958a094532b17f1a565f9d',
                              '5649a7bc23d3983bbff6147995fcc2017c83b890fe4fdb21753532ebbbe755ee'),
    'macos-arm64': PublicSeed(PUBLIC_SOURCE,
                              '9ced7fbf378b1cb8c1dd347a8dd49897349401502e969f70c7b6fa7df041bfa7',
                              '5fc7732a9cc0ef0855708056ebec818b23100d786104c3b89c06eaf274b6a4cb'),
}


def location(pin=None):
    path = Path.home() / '.local/share/kova/seeds' / (pin or PIN)
    if not (path / 'manifest.json').is_file():
        raise ValueError(f'missing verified seed; install the pinned seed at {path} '
                         '(see tools/gate/README.md)')
    return path.resolve(strict=True)


def linux_host():
    return {'aarch64': 'linux-arm64', 'x86_64': 'linux-x86_64'}[platform.machine()]


def main_builder():
    # Only x86-64 Linux has a seed of its own beside the public ones.
    if os.environ.get('GITHUB_ACTIONS') == 'true' or sys.platform == 'darwin' or linux_host() != 'linux-x86_64':
        pin = PUBLIC['macos-arm64' if sys.platform == 'darwin' else linux_host()]
        return dict(manifest=pin.manifest, archive=pin.archive)
    return dict(manifest=PIN, toolchain=toolchain())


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
    tools = [(ld, 0), ('/usr/bin', 1), ('/etc/ld.so.cache', 0),
             ('/usr/include', sys.maxsize), ('/usr/local/include', sys.maxsize),
             ('/usr/lib/gcc', sys.maxsize), ('/usr/libexec/gcc', sys.maxsize),
             ('/usr/lib', 1), ('/usr/lib64', 1)]
    return dict(linker=ld, tools=baseline.tool_files(tools), system=list(os.uname()), cpu=baseline.cpu_identity())


def inputs(root, builder, compiler_mode='development', pin=None, *, reader_host=None):
    recipe = [Path(__file__), Path(seed.__file__), Path(__file__).with_name('verify_switch.py'),
              Path(__file__).parents[1] / 'cread.py']
    return dict(seed=pin or PIN, mode=compiler_mode, path=str(builder), compiler=compiler_sources(root), toolchain=toolchain(),
                reader=sources(root / 'vendor/cread' / (reader_host or linux_host())),
                recipe=[baseline.file_digest(path) for path in recipe])


def compiler_digest(key, binary):
    # A compiler and its checksum from another build must not validate under this key.
    return baseline.digest([key, seed.digest(binary)])


def candidate(root, out, build, deps, compiler_mode, pin):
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
    key = baseline.digest(metadata)
    binary = out / 'dev/bin/kova'
    entry, stage = STORE / key, STORE / f'stage-{key}'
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
            build(Path(env['KOVA']), 'dev', env)
        seed.verify(builder, pin)
        seed.require(inputs(root, builder, compiler_mode, pin) == metadata, 'compiler build inputs changed')
        if not hit:
            if stage.exists():
                shutil.rmtree(stage)
            stage.mkdir()
            shared_build.clone(binary, stage / 'kova')
            (stage / 'kova').chmod(0o555)
            (stage / 'sha256').write_text(compiler_digest(key, binary))
            with shared_build.flock(STORE / '.lock', fcntl.LOCK_SH, wait='waiting for compiler store'):
                baseline.publish(stage, entry, metadata)
    shared_build.prune(STORE, key)
    identity = (f'builder: seed sha256={seed.digest(builder / "bin/kova")} manifest={pin} '
                f'key={key} {"hit" if hit else "miss"} {time.monotonic() - start:.1f}s')
    return binary, identity, metadata, env
