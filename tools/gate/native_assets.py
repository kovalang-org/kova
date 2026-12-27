"""Build native runtime and std assets. Local tests share C builds, not generated images."""
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import build_darwin  # noqa: E402
import remote_run  # noqa: E402
import build_runtime as runtime  # noqa: E402
import seed_build  # noqa: E402
import std_objects  # noqa: E402
import shared_build  # noqa: E402
from shared_build import baseline  # noqa: E402


def cached(name, root, prefix, inputs, build, *, keep=shared_build.KEEP):
    start = time.monotonic()
    store = shared_build.STORE.with_name(f'kova-{name}-{os.geteuid()}')
    baseline.private_store(store)
    metadata = inputs()
    key = baseline.digest(metadata)
    entry, stage = store / key, store / f'stage-{key}'

    def copy():
        shared_build.materialize(entry / 'install', prefix, root)
        if baseline.digest([key, runtime.tree(prefix)]) != (entry / 'sha256').read_text():
            raise ValueError(f'mixed or damaged {name} install: {entry}')
        os.utime(entry)

    with shared_build.flock(shared_build.bucket(store, key), fcntl.LOCK_EX, wait=f'waiting for {name} {key[:12]}'):
        with shared_build.flock(store / '.lock', fcntl.LOCK_SH, wait=f'waiting for {name} store'):
            hit = baseline.stored(entry, metadata)
            if hit:
                copy()
        if not hit:
            if stage.exists():
                shutil.rmtree(stage)
            install = stage / 'install'
            install.mkdir(parents=True)
            build(install, metadata)
            if inputs() != metadata:
                raise ValueError(f'{name} inputs changed during build')
            (stage / 'sha256').write_text(baseline.digest([key, runtime.tree(install)]))
            with shared_build.flock(store / '.lock', fcntl.LOCK_SH, wait=f'waiting for {name} store'):
                baseline.publish(stage, entry, metadata)
                copy()
    shared_build.prune(store, key, keep)
    print(f'{name}: {key[:12]} {"hit" if hit else "miss"} {time.monotonic() - start:.1f}s', flush=True)


def darwin(root, work):
    if os.environ.get('GITHUB_ACTIONS') == 'true':
        if not os.environ.get('DARWIN_MANIFEST'):
            raise remote_run.NotRun('no hosted Mac built the Darwin archives')
        return Path(os.environ['RUNNER_TEMP']) / 'darwin', os.environ['DARWIN_MANIFEST']
    if bundle := os.environ.get('KOVA_REMOTE_DARWIN'):
        return Path(bundle), os.environ['DARWIN_MANIFEST']

    def inputs():
        return dict(sources=build_darwin.inputs(root), recipe=runtime.digest(Path(build_darwin.__file__)))

    bundle = work / 'darwin'
    cached('darwin', root, bundle, inputs, lambda dest, meta: remote_darwin(root, dest, meta))
    return bundle, runtime.digest(bundle / 'manifest.json')


def remote_darwin(root, dest, metadata):
    # A commit isn't the input to a working-tree check. Send the same finite
    # snapshot the SDK build consumes, including dirty and new headers.
    host = os.environ.get('KOVA_REMOTE_HOST')
    if not host:
        raise remote_run.NotRun('Darwin archive cache miss; set KOVA_REMOTE_HOST to an arm64 Mac')
    command = """set -eu
mkdir -p ~/kova-work
work=$(mktemp -d ~/kova-work/darwin.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
cd "$work"
tar -xzf -
/opt/homebrew/bin/python3.13 tools/build_darwin.py out >&2
tar -czf - -C out .
"""
    with tempfile.TemporaryFile() as payload, tempfile.TemporaryFile() as result:
        with tarfile.open(fileobj=payload, mode='w:gz', dereference=True) as tar:
            tar.add(build_darwin.__file__, 'tools/build_darwin.py')
            for name in metadata['sources']:
                tar.add(root / name, name, recursive=False)
        payload.seek(0)
        proc = subprocess.run([*remote_run.SSH, '--', host, command], stdin=payload, stdout=result)
        if proc.returncode == 255:
            raise remote_run.NotRun('Darwin archive cache miss; cannot reach KOVA_REMOTE_HOST')
        proc.check_returncode()
        result.seek(0)
        with tarfile.open(fileobj=result, mode='r:gz') as tar:
            for name in (*build_darwin.ARCHIVES, 'manifest.json'):
                member = tar.getmember('./' + name)
                if not member.isfile():
                    raise ValueError(f'invalid Darwin bundle member: {name}')
                with tar.extractfile(member) as source:
                    (dest / name).write_bytes(source.read())
    build_darwin.verify(root, dest, runtime.digest(dest / 'manifest.json'))


# Kova and prose beside the C. Any other kind of file may be an include, so it counts as one.
NOT_C = ('.kova', '.md')
# An entry is about 45 MB, and each checkout that edits C needs its own.
KEEP_C = 24


def c_sources(root, compiled):
    return {name: {path: digest for path, digest in runtime.tree(root / name).items()
                   if not (compiled and path.endswith(NOT_C))}
            for name in ('lib/runtime', 'lib/std', 'vendor/mimalloc')}


def c_inputs(root, linker, *, compiled=False):
    """What the runtimes' C and std's is built from, for an install's identity: every file of their directories. With
    COMPILED, for reuse of the objects: without the files that no C can include."""
    for triple, pin in runtime.PINS.items():
        bundle = runtime.bundle(triple)
        if runtime.digest(root / bundle) != pin:
            raise ValueError(f'wrong SHA-256: {bundle}')
    sources = c_sources(root, compiled)
    tools = {name: runtime.digest(Path('/usr/bin') / name) for name in ('clang', 'ar', 'wasm-ld')}
    tools['linker'] = runtime.digest(Path(linker))
    return baseline.digest(dict(host=runtime.host_arch(), targets=runtime.PINS, tools=tools,
                                recipe=runtime.digest(root / 'tools/build_runtime.py'),
                                driver=runtime.digest(Path(__file__)), objects=runtime.digest(Path(std_objects.__file__)),
                                headers=runtime.tree(headers()), sources=sources))


def headers():
    resource = subprocess.check_output(['/usr/bin/clang', '--no-default-config', '-print-resource-dir'], text=True)
    return Path(resource.strip()) / 'include'


def asset_stamp(root, metadata):
    # The host SDK fingerprint and the seed's location constrain local reuse,
    # but neither a checkout path nor inode numbers belong in installed data.
    sources = {name: metadata[name] for name in ('compiler', 'reader', 'seed', 'recipe')}
    return baseline.digest(dict(c=c_inputs(root, metadata['toolchain']['linker']), sources=sources,
                                 writer=runtime.digest(root / runtime.WRITER),
                                 pack_roots=runtime.digest(root / 'tools/std_demand.txt')))


def install(root, prefix, binary, metadata, seed_env, queue, environment, *, cold=False, reader_host=None):
    """The runtimes and, written by BINARY, the std assets. Without BINARY, the runtimes alone: they need only sources,
    so a release builds them beside its first compiler and calls write_std itself. COLD compiles the C anew."""
    sdk = metadata['toolchain']['tools']
    linker = metadata['toolchain']['linker']

    def inputs():
        stamp = asset_stamp(root, metadata)
        return dict(stamp=stamp, builder=baseline.digest(metadata), std_writer=binary and runtime.digest(binary))

    def build(dest, record):
        subprocess.run([*queue, '/usr/bin/env', '-i', *(f'{k}={v}' for k, v in seed_env.items()),
                        sys.executable, '-B', __file__, dest, record['stamp'], binary or '', sdk, linker,
                        *(['--cold'] if cold else [])],
                       cwd=root, env=environment, check=True)
        builder = Path(metadata['path'])
        seed_build.seed.verify(builder, metadata['seed'])
        if seed_build.inputs(root, builder, metadata['mode'], metadata['seed'], reader_host=reader_host) != metadata:
            raise ValueError('compiler inputs changed while generating assets')

    if cold or not binary:
        prefix.mkdir()
        record = inputs()
        build(prefix, record)
        if inputs() != record:
            raise ValueError('compiler asset inputs changed during build')
    else:
        cached('compiler-assets', root, prefix, inputs, build)


def produce(dest, stamp, binary, sdk, linker, mode=None):
    root = Path.cwd()
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        work = Path(tmp)

        def compile_c(stage, record):
            runtime.C_ENV['PATH'] = '/usr/bin'
            assets = stage / 'bin/kova-runtime'
            resources = headers()
            runtime.build_c(assets, work / 'obj', resources, host_linker=linker)
            std_objects.build(assets, resources)
            for path in assets.glob('*-linux-musl/*'):
                if path.suffix in ('.a', '.o'):
                    shared_build.seal(path)

        if mode == '--cold':
            compile_c(dest, None)
        else:
            cached('compiler-c', root, dest, lambda: dict(c=c_inputs(root, linker, compiled=True), sdk=sdk),
                   compile_c, keep=KEEP_C)
        std_objects.bind(dest / 'bin/kova-runtime', stamp)
        # Only the index writer builds against the seed kit. A checks today's std
        # without a prefix, packs, or a runtime directory beside its executable.
        runtime.write_index(work, os.environ['KOVA'], dest / 'bin', stamp, full=True)
        # Cross installs index the Darwin archives once those arrive separately.
        (work / 'runtime_index').rename(dest / 'runtime_index')
        if binary:
            write_std(binary, dest / 'bin/kova-runtime', std_env(root, stamp, tmp))


def std_env(root, stamp, home):
    return dict(PATH='/usr/bin', LC_ALL='C', HOME=str(home), TMPDIR=str(home), KOVA_SELFHOST_RUNTIME_ID=stamp,
                KOVA_SELFHOST_STD_SOURCE=str(root / 'lib/std'))


def darwin_stamp(sdk):
    return baseline.digest(dict(sdk=sdk.record, seed=seed_build.PUBLIC['macos-arm64'].manifest,
                                compiler=seed_build.compiler_sources(Path()), std=runtime.tree(Path('lib/std')),
                                pack_roots=runtime.digest(Path('tools/std_demand.txt')),
                                recipes=[runtime.digest(Path(p)) for p in (__file__, runtime.__file__, runtime.WRITER)]))


def darwin_c_inputs(sdk):
    # The browser also ships scripts and compiles against the generated entry table.
    sources = c_sources(Path.cwd(), compiled=True)
    tools = [runtime.digest(Path(shutil.which(tool))) for tool in ('clang', runtime.browser_linker())]
    return dict(native=sdk.record, sources=sources, tools=tools, headers=runtime.tree(headers()),
                entries=runtime.runtime_entries.header(), recipe=runtime.digest(Path(runtime.__file__)),
                driver=runtime.digest(Path(__file__)))


def install_darwin(prefix, binary, builder, *, fast=False):
    """Native assets from the checkout. Leave binding and cross kits to the installer."""
    if prefix.exists() or prefix.is_symlink():
        raise ValueError(f'expected a new Darwin prefix: {prefix}')
    pin = seed_build.PUBLIC['macos-arm64'].manifest
    sdk = build_darwin.sdk_inputs()
    stamp = darwin_stamp(sdk)
    bridge = runtime.digest(binary)
    with tempfile.TemporaryDirectory(dir=prefix.parent) as tmp:
        work = Path(tmp)
        stage = work / 'install'
        assets = stage / 'bin/kova-runtime'
        if fast:
            # Both local targets need the same C snapshot across compiler edits.
            # Index and bind a private copy, never the shared archives.
            def build(dest, record):
                build_darwin.build(work / 'c', dest, native_sdk=sdk)
                runtime.build_browser(dest / runtime.BROWSER, work / 'browser', headers())
                if build_darwin.sdk_inputs().record != record['native']:
                    raise ValueError('Darwin inputs changed during C build')

            cached('darwin-native', Path.cwd(), assets, lambda: darwin_c_inputs(sdk), build)
        else:
            build_darwin.build(work / 'c', assets, native_sdk=sdk)
        # Only the index writer builds against the seed kit.
        seed_env = seed_build.seed.environment(builder, pin, work)
        runtime.build_index_writer(work, seed_env['KOVA'], seed_env)
        writer = stage / 'runtime_index'
        (work / 'runtime_index').rename(writer)
        env = dict(build_darwin.ENV, HOME=tmp, TMPDIR=tmp, KOVA_SELFHOST_RUNTIME_ID=stamp,
                   KOVA_SELFHOST_STD_SOURCE=str(Path.cwd() / 'lib/std'))
        subprocess.run([writer, stage / 'bin', stamp, 'darwin'], env=env, check=True)
        for mode in runtime.MODES:
            runtime.verify_index(assets / 'aarch64-macos' / f'runtime-{mode}.idx', stamp)
        write_std(binary, assets, env)
        seed_build.seed.verify(builder, pin)
        if darwin_stamp(build_darwin.sdk_inputs()) != stamp or runtime.digest(binary) != bridge:
            raise ValueError('Darwin asset inputs changed during build')
        stage.rename(prefix)
    return stamp


def write_std(binary, directory, env):
    for name, *args in [('std-prefix.image', '--internal-std-prefix-image'),
                        ('std-written.pack', '--internal-std-pack', 'written'),
                        ('std-hosted.pack', '--internal-std-pack', 'hosted'),
                        ('std-release.pack', '--internal-std-pack', 'release')]:
        product = directory / name
        subprocess.run([binary, *args, product], env=env, check=True)
        if not product.is_file() or not product.stat().st_size:
            raise ValueError(f'missing generated {name}')
    subprocess.run([binary, '--internal-verify-std-packs', directory], env=env, check=True)


if __name__ == '__main__':
    produce(Path(sys.argv[1]), *sys.argv[2:])
