"""One development compiler build per set of seed, source and native tool inputs."""
import fcntl
import os
from pathlib import Path
import shutil
import sys
import time

from bootstrap import seed
import shared_build
from shared_build import baseline

PIN = '8fce57017720a76d3817d8242813aba8c3747338d03465702ca8898dac4c9a0b'
STORE = shared_build.STORE.with_name(f'kova-native-{os.geteuid()}')


def location():
    path = Path.home() / '.local/share/kova/seeds' / PIN
    if not (path / 'manifest.json').is_file():
        raise ValueError(f'missing verified seed; run python3 tools/bootstrap/seed.py capture PROOF {path} '
                         '(see tools/gate/README.md)')
    return path.resolve(strict=True)


def main_builder():
    if os.environ.get('GITHUB_ACTIONS') == 'true' and os.environ.get('KOVA_HOSTED_REFERENCE_BOOTSTRAP') == '1':
        return 'hosted-reference'
    return dict(manifest=PIN, toolchain=toolchain())


def linker():
    directory = os.environ.get('KOVA_TOOL_LINKER_DIR')
    return Path(directory).absolute() / 'ld' if directory else Path('/usr/bin/ld.lld')


def sources(directory):
    def fail(error):
        raise error

    files = {}
    for base, dirs, names in os.walk(directory, onerror=fail):
        if 'kova-out' in dirs:
            dirs.remove('kova-out')
        for name in dirs + names:
            path = Path(base, name)
            seed.require(not path.is_symlink(), f'unexpected compiler input symlink: {path}')
            files[str(path.relative_to(directory))] = None if path.is_dir() else seed.digest(path)
    return baseline.digest(files)


def toolchain():
    # The builder sees only the copied compiler sources, its own pinned runtime,
    # std, the vendored C dependencies and system tools. No checkout outputs or user caches.
    tools = [(str(linker()), 0), ('/usr/bin', 1), ('/etc/ld.so.cache', 0),
             ('/usr/include', sys.maxsize), ('/usr/local/include', sys.maxsize),
             ('/usr/lib/gcc', sys.maxsize), ('/usr/libexec/gcc', sys.maxsize),
             ('/usr/lib', 1), ('/usr/lib64', 1)]
    return dict(linker=str(linker()), tools=baseline.tool_files(tools), system=list(os.uname()), cpu=baseline.cpu_identity())


def inputs(root, builder):
    recipe = [Path(__file__), Path(seed.__file__), Path(__file__).with_name('verify_switch.py'),
              Path(__file__).parents[1] / 'cread.py']
    return dict(seed=PIN, path=str(builder), compiler=sources(root / 'compiler'), toolchain=toolchain(),
                reader=sources(root / 'vendor/cread/linux-x86_64'), stash=sources(root / seed.STASH),
                recipe=[baseline.file_digest(path) for path in recipe])


def candidate(root, out, build, deps):
    start = time.monotonic()
    builder = location()
    work = out / 'work'
    work.mkdir()
    ld = linker()
    seed.require(ld.is_file() and os.access(ld, os.X_OK), f'not an executable linker: {ld}')
    env = seed.environment(builder, PIN, work, linker=ld)
    # Link the current C dependencies, not the historical kit used for seed reproduction.
    env.pop('LIBRARY_PATH')
    env.update(deps)
    metadata = inputs(root, builder)
    seed.require(sources(out / 'compiler') == metadata['compiler'], 'compiler inputs changed while copying')
    key = baseline.digest(metadata)
    binary = out / 'dev/bin/kova'
    entry, stage = STORE / key, STORE / f'stage-{key}'
    baseline.private_store(STORE)
    with shared_build.flock(shared_build.bucket(STORE, key), fcntl.LOCK_EX, wait=f'waiting for compiler {key[:12]}'):
        with shared_build.flock(STORE / '.lock', fcntl.LOCK_SH, wait='waiting for compiler store'):
            hit = baseline.stored(entry, metadata)
            if hit:
                binary.parent.mkdir(parents=True)
                shared_build.clone(entry / 'kova', binary)
                seed.require(seed.digest(binary) == (entry / 'sha256').read_text(), 'stored compiler digest mismatch')
                os.utime(entry)
        if not hit:
            build(Path(env['KOVA']), 'dev', env)
        seed.verify(builder, PIN)
        seed.require(inputs(root, builder) == metadata, 'compiler build inputs changed')
        if not hit:
            if stage.exists():
                shutil.rmtree(stage)
            stage.mkdir()
            shared_build.clone(binary, stage / 'kova')
            (stage / 'kova').chmod(0o555)
            (stage / 'sha256').write_text(seed.digest(binary))
            with shared_build.flock(STORE / '.lock', fcntl.LOCK_SH, wait='waiting for compiler store'):
                baseline.publish(stage, entry, metadata)
    shared_build.prune(STORE, key)
    identity = (f'builder: seed sha256={seed.digest(builder / "bin/kova")} manifest={PIN} '
                f'key={key} {"hit" if hit else "miss"} {time.monotonic() - start:.1f}s')
    return binary, identity
