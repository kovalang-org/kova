#!/usr/bin/env python3
"""Build, bind and transfer development installs. Never change source or the default compiler."""
import argparse
from contextlib import chdir, nullcontext
import hashlib
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PY = [sys.executable, '-B']
sys.path.insert(0, str(ROOT / 'tools'))
import build_darwin  # noqa: E402
import build_runtime  # noqa: E402
import compiler_package  # noqa: E402
import cread  # noqa: E402
import native_assets  # noqa: E402
import std_objects  # noqa: E402
from executable import copy_executable  # noqa: E402
from macos_target import MACOS_MIN  # noqa: E402
from remote_run import NotRun  # noqa: E402
from bootstrap import seed  # noqa: E402
import seed_build  # noqa: E402
import shared_build  # noqa: E402
from shared_host import SHARED_HOST  # noqa: E402


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def run(root, *args, **kwargs):
    print('+', shlex.join(map(str, args)), flush=True)
    subprocess.run(args, cwd=root, check=True, **kwargs)


def std_inputs(root):
    """Capture all named source bytes before building any assets."""
    inputs = {}
    for directory in ('lib/std', 'lib/runtime', 'docs'):
        files = {}
        tree = root / directory
        require(tree.is_dir() and not tree.is_symlink(), f'invalid snapshot directory: {tree}')
        for path in sorted(tree.rglob('*'), key=os.fsencode):
            require(not path.is_symlink(), f'unexpected snapshot symlink: {path}')
            if not path.is_dir():
                require(path.is_file(), f'invalid snapshot file: {path}')
                files[os.fsencode(path.relative_to(tree))] = path.read_bytes()
        inputs[directory] = files
    return inputs


def binding(assets, inputs):
    """Bind the producer's build ID to the external sources once, at install time."""
    builds = set()
    for index in assets.glob('*/runtime-*.idx'):
        with index.open('rb') as stream:
            require(stream.read(8) == b'KOVARIX\x03', f'invalid runtime index: {index}')
            builds.add(stream.read(32))
    require(len(builds) == 1, 'missing or inconsistent runtime build identities')
    build = builds.pop()
    require(len(build) == 32, 'short runtime index')
    return build + std_objects.std_digest(build, inputs['lib/std'])


STD_ASSETS = ('std-prefix.image', 'std-written.pack', 'std-hosted.pack', 'std-release.pack')


def inventory(assets, inputs, record):
    # Names are byte-sorted relative paths, not absolute install locations.
    names = inputs['lib/std']
    require(names and all(b'\n' not in n for n in names), 'invalid std inventory')
    guides = [name for name in inputs['docs'] if name.endswith(b'.md') and b'/' not in name]
    require(guides and all(b'\n' not in n for n in guides), 'invalid documentation inventory')
    hashes = b''.join(bytes.fromhex(digest(assets / name)) for name in STD_ASSETS)
    return b'KOVASTD2' + record + hashes + b'\n'.join(names) + b'\n\n' + b'\n'.join(guides)


def runtime_files(assets):
    for path in sorted(assets.rglob('*')):
        name = path.relative_to(assets)
        if name.parts[0] == 'snapshot' or name.name in (*STD_ASSETS, 'std.inputs', 'commit'):
            continue
        require(not path.is_symlink(), f'unexpected runtime symlink: {path}')
        if path.is_file():
            yield name.as_posix()


def runtime_manifest(assets):
    return ''.join(f'{digest(assets / name)} {name}\n' for name in runtime_files(assets))


def pin_files(assets, snapshot, inputs, *, distribution=False):
    # Local inode identities change when a verified distribution is unpacked.
    # Keep source pins separate: only source consumers need to open them.
    pin = content_pin if distribution else file_pin
    sources = [f'{directory}/{os.fsdecode(name)}' for directory, files in inputs.items() for name in files]
    binaries, headers = [], []
    for name in runtime_files(assets):
        # Optional PIE members are in the transfer manifest. Verify their bytes
        # on demand against the pinned receipts, not on every compiler startup.
        if name.startswith('std-pie/'):
            continue
        (headers if name.startswith('include/') else binaries).append(name)
    for filename, root, names in [('sources', snapshot, sources), ('runtime', assets, binaries),
                                  ('headers', assets, headers)]:
        rows = [f'{pin(root / name)} {name}' for name in names]
        with (snapshot / filename).open('x') as f:
            f.write('\n'.join(rows))
    with (snapshot / 'seal').open('x') as f:
        f.write(seal(assets, snapshot, distribution=distribution))


def private_release(kova, runtime, release):
    """Test a portable install without changing the shared development kit."""
    assets = release / 'kova-runtime'
    shutil.copytree(runtime, assets)
    exe = release / 'kova'
    copy_executable(kova, exe)
    snapshot = assets / 'snapshot'
    for name in ('seal', 'headers', 'runtime', 'sources'):
        (snapshot / name).unlink()
    (assets / 'commit').unlink(missing_ok=True)
    (assets / 'commit').write_text('0' * 40)
    pin_files(assets, snapshot, std_inputs(snapshot), distribution=True)
    return exe


def content_pin(path):
    return 'sha256:' + digest(path)


def seal(assets, snapshot, *, distribution=False):
    files = [snapshot / name for name in ('inventory', 'runtime', 'sources', 'headers')]
    files.extend(assets / name for name in ('std.inputs', *STD_ASSETS))
    if distribution:
        files.extend((snapshot / 'manifest', snapshot / 'driver', assets / 'commit'))
        return ','.join(map(content_pin, files))
    return ','.join(map(file_pin, files))


def verify_snapshot(assets, snapshot, inputs, record):
    require((snapshot / 'manifest').read_text() == runtime_manifest(assets), 'installed runtime mismatch')
    require(std_inputs(snapshot) == inputs, 'installed std source mismatch')
    require((snapshot / 'inventory').read_bytes() == inventory(assets, inputs, record),
            'installed std inventory mismatch')
    require((assets / 'std.inputs').read_bytes() == record, 'installed std binding mismatch')
    for name in STD_ASSETS:
        require((assets / name).stat().st_size > 0, f'missing std asset: {name}')


def bind_std(assets, inputs, *, portable=False):
    # The runtime is private until publication. Never update a published
    # generation in place, even if the new build has the same runtime ID.
    dest = assets / 'snapshot'
    require(not dest.exists(), 'std already published')
    record = binding(assets, inputs)
    with tempfile.TemporaryDirectory(dir=assets.parent) as tmp:
        stage = Path(tmp) / 'snapshot'
        for directory, files in inputs.items():
            for name, data in files.items():
                path = stage / directory / os.fsdecode(name)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                path.chmod(0o444)
        (stage / 'inventory').write_bytes(inventory(assets, inputs, record))
        (stage / 'inventory').chmod(0o444)
        with (assets / 'std.inputs').open('xb') as f:
            f.write(record)
        (stage / 'manifest').write_text(runtime_manifest(assets))
        if not portable:
            pin_files(assets, stage, inputs)
        verify_snapshot(assets, stage, inputs, record)
        stage.rename(dest)


def file_pin(path):
    st = path.stat()
    seconds, nanos = divmod(st.st_ctime_ns, 1_000_000_000)
    return f'{st.st_dev}:{st.st_ino}:{st.st_size}:{seconds}:{nanos}'


def assets(binary):
    return seed_build.sources(binary.with_name('kova-runtime').resolve(strict=True))


def driver_id(binary):
    # Match running_compiler: a filled, page-aligned compiler ID slot, or
    # the whole executable for a builder without a linked ID.
    image = binary.read_bytes()
    tag = b'Kova:compiler:v1Kova:content-id:'
    ids = [image[i + 32:i + 64] for i in range(0, len(image) - 95, 4096)
           if image.startswith(tag, i) and image[i + 32:i + 64] == image[i + 64:i + 96]]
    require(len(ids) <= 1, 'ambiguous compiler identity')
    return ids[0] if ids and any(ids[0]) else hashlib.sha256(image).digest()


def threaded_digest(binary, fixture=None):
    fixture = fixture or binary.with_name('kova-threads')
    require(not fixture.is_symlink() and fixture.is_file() and os.access(fixture, os.X_OK),
            f'missing or invalid threaded fixture: {fixture}')
    assets = fixture.with_name('kova-runtime')
    std = (assets / 'std.inputs').read_bytes()[:32]
    normal, threaded = driver_id(binary), driver_id(fixture)
    require(normal != threaded, 'threaded fixture duplicates the compiler')
    for name, identity in [('driver', normal), ('driver-threads', threaded)]:
        require((assets / 'snapshot' / name).read_bytes() == identity + std, f'wrong {name} binding')
    return digest(fixture)


def bind_driver(binary, assets, name='driver'):
    identity = driver_id(binary)
    with (assets / 'snapshot' / name).open('xb') as f:
        f.write(identity + (assets / 'std.inputs').read_bytes()[:32])
    return identity


def runtime(root, prefix):
    bin_dir = (prefix / 'bin').resolve(strict=True)
    assets = bin_dir / 'kova-runtime'
    require(not assets.is_symlink(), 'expected a concrete runtime generation')
    record = (assets / 'std.inputs').read_bytes()
    require(len(record) == 64, 'invalid std input record')
    identity = record[:32]
    pins = (assets / 'snapshot/seal').read_text()
    require(pins == seal(assets, assets / 'snapshot'), 'changed runtime installation')
    return dict(KOVA_SELFHOST_RUNTIME_BIN=str(bin_dir), KOVA_SELFHOST_RUNTIME_ID=identity.hex(),
                KOVA_SELFHOST_STD_PREFIX=str(assets / 'std-prefix.image'), KOVA_SELFHOST_STD_SNAPSHOT=pins)


class BootstrapFailure(ValueError):
    """A compiler build or product check failed, not the setup of its tools."""


def cross_install(root, native, target, cross, *, distribution=False, macos=False, kits=None):
    """Publish a separate generation; never overlay the tested native install. Without `cross`, a plain copy."""
    source = native / 'bin/kova-runtime'
    dest = target / 'bin/kova-runtime'
    inputs = std_inputs(root)
    record = binding(source, inputs)
    verify_snapshot(source, source / 'snapshot', inputs, record)
    require(not dest.exists(), 'target runtime already published')
    # Install archives before their indexes: newer inputs invalidate the index.
    if (source / 'commit').is_file():
        dest.mkdir(parents=True)
        shutil.copy2(source / 'commit', dest / 'commit')
    for name in sorted([*runtime_files(source), *STD_ASSETS]):
        path = dest / name
        path.parent.mkdir(parents=True, exist_ok=True)
        shared_build.clone(source / name, path)
        if path.suffix in ('.o', '.a') and shared_build.sealed(source / name):
            shared_build.seal(path)

    mac = seed.RUNTIMES['arm64']
    stamp = record[:32].hex()
    if macos or distribution:
        from release import linux_kits
        transfer = kits if distribution else cross
        require(transfer is not None, 'missing Linux kits transfer')
        commit = (dest / 'commit').read_text().strip()
        linux_kits.install(dest, commit, *transfer, release=distribution, android_only=not macos)
        if macos and distribution:
            from release import ios_kits
            require(cross is not None, 'missing iOS kits transfer')
            ios_kits.install(dest, commit, *cross)
    if macos:
        run(root, native / 'runtime_index', target / 'bin', stamp, 'full')
    else:
        # An install copied as it is brings its own archives and index.
        require(cross is None or not (target / mac).exists(), 'unexpected Darwin assets in Linux install')
        if cross is not None:
            if distribution:
                import build_windows
                build_windows.release(dest)
            build_darwin.install(root, target / mac, *cross)
            run(root, native / 'runtime_index', target / 'bin', stamp, 'darwin')
    for mode in () if cross is None else ('dev', 'release'):
        require((target / mac / f'runtime-{mode}.idx').is_file(), f'missing Darwin {mode} index')
    bind_std(dest, inputs, portable=distribution)
    binary = target / 'bin/kova'
    if binary.exists():
        bind_driver(binary, dest)
        fixture = binary.with_name('kova-threads')
        if fixture.exists():
            bind_driver(fixture, dest, 'driver-threads')
    if distribution:
        # Seal only after pairing the final driver. No launcher environment.
        pin_files(dest, dest / 'snapshot', inputs, distribution=True)
        return
    return runtime(root, target)


def export_install(out, dest, sha):
    # Transfer the exact generation used to build C, including its index writer.
    dest.mkdir()
    (dest / 'dev/bin').mkdir(parents=True)
    (out / 'rebuild/bin/kova').rename(dest / 'dev/bin/kova')
    (out / 'builder.txt').rename(dest / 'builder.txt')
    (out / 'reference').rename(dest / 'linux')
    # Include the optional sibling in the transferred generation's checksum.
    fixture = out / 'rebuild/bin/kova-threads'
    if fixture.exists():
        fixture.rename(dest / 'linux/bin/kova-threads')
    (dest / 'linux.sha256').write_text(seed_build.sources(dest / 'linux'))
    (dest / 'source').write_text(sha)


def import_install(root, dest, sha):
    require((dest / 'source').read_text() == sha, 'wrong bootstrap commit')
    binary = dest / 'dev/bin/kova'
    builder = (dest / 'builder.txt').read_text().strip()
    require(builder.endswith(' C=' + digest(binary)), 'wrong development compiler')
    require(seed_build.sources(dest / 'linux') == (dest / 'linux.sha256').read_text(), 'Linux runtime mismatch')
    fixture = dest / 'linux/bin/kova-threads'
    if fixture.exists():
        threaded_digest(binary, fixture)
        binary.with_name('kova-threads').hardlink_to(fixture)
    try:
        darwin = native_assets.darwin(root, dest)
    except NotRun as exc:
        print(f'not run: macOS cross install: {exc}', flush=True)
        darwin = None
    return binary, cross_install(root, dest / 'linux', dest / 'dev', darwin)


def mac_bootstrap(root, out, source, *, mode, threaded=False, on_failure=None):
    """The Mac's compiler and install from the public seed: the release recipe, with development builds. When hosted,
    the install links for the Linux targets too."""
    kits = mode == 'hosted'
    host = 'macos-arm64'
    pin = seed_build.PUBLIC[host].manifest
    builder = seed_build.location(pin)
    out.mkdir()
    compiler_package.copy(root, out / 'compiler')
    sources, inputs = seed_build.compiler_sources(root), std_inputs(root)
    deps = dict(cread.release_env(root, host), MACOSX_DEPLOYMENT_TARGET=MACOS_MIN, ZERO_AR_DATE='1')
    native, target = out / 'reference', out / 'target'

    def build(name, driver, command='kova'):
        work, dest = out / name, out / name / 'bin'
        dest.mkdir(parents=True)
        env = seed.environment(builder, pin, work)
        env.pop('LIBRARY_PATH')
        env.update(deps)
        if name not in ('A', 'clean'):
            env.pop('KOVA_SELFHOST_STD_SOURCE')
            env.update(runtime(root, native), KOVA=str(driver))
        reuse = mode == 'fast' and name == 'A'
        flags = [] if reuse else ['--no-cache']
        with seed_build.incremental_environment(out, env) if reuse else nullcontext(env) as build_env:
            run(out, driver, 'build', *flags, f'--out-dir={dest}', f'compiler/cmd/{command}', env=build_env)
        binary = dest / command
        if name in ('A', 'clean'):  # The seed leaves the ID reservation empty.
            run(out, binary, '--internal-finish-compiler', dest / 'identified', env=env)
            (dest / 'identified').replace(binary)
        return binary

    first = build('A', builder / 'bin/kova')
    if mode == 'fast' and on_failure is not None:
        def confirm():
            clean = build('clean', builder / 'bin/kova')
            seed.verify(builder, pin)
            require(sources == seed_build.compiler_sources(out / 'compiler') == seed_build.compiler_sources(root),
                    'compiler inputs changed during clean build')
            return seed_build.recheck(first, clean)
        on_failure.append(confirm)
    with chdir(root):
        native_assets.install_darwin(native, first, builder, fast=mode == 'fast')
        if mode == 'install':  # In fast it comes with the native C build, on hosted with the Linux targets.
            with tempfile.TemporaryDirectory(dir=out) as obj:
                build_runtime.build_browser(native / seed.ASSETS / build_runtime.BROWSER, Path(obj), native_assets.headers())
    assets = native / seed.ASSETS
    (assets / 'commit').write_text(source + '\n')
    bind_std(assets, inputs)
    binary = first
    generations = f'A={digest(first)}'
    if mode != 'fast':
        second = build('B', first)
        binary = build('C', second)
        require(digest(second) == digest(binary), 'macOS compiler fixpoint mismatch')
        generations += f' B={digest(second)} C={digest(binary)}'
    if kits:
        # The Linux targets need Linux's C tools. Another job builds them from this commit.
        archive = Path(os.environ['RUNNER_TEMP']) / 'kits.tar.gz'
        env = cross_install(root, native, target, (archive, os.environ['LINUX_KITS']), macos=True)
        assets = target / seed.ASSETS
    else:
        env = runtime(root, native)
    bind_driver(binary, assets)
    if threaded:
        fixture = build('threads', binary, 'kova_threads').rename(binary.with_name('kova-threads'))
        bind_driver(fixture, assets, 'driver-threads')
    binary.with_name('kova-runtime').symlink_to(os.path.relpath(assets, binary.parent))
    (out / 'compiler.txt').write_text(f'compiler: {binary} sha256={digest(binary)} source={source}\n')
    seed.verify(builder, pin)
    require(sources == seed_build.compiler_sources(out / 'compiler') == seed_build.compiler_sources(root)
            and inputs == std_inputs(root), 'sources changed during bootstrap')
    (out / 'builder.txt').write_text(f'builder: seed manifest={pin} {generations}\n')
    return binary, env


def bootstrap(root, out, source, *, mode, cross=False, queue_log=None, compiler_mode='development', threaded=False,
              on_failure=None):
    """Keep all inputs fixed across the system-linked development builds."""
    require(mode in ('fast', 'main', 'hosted', 'install'), f'unknown bootstrap mode: {mode}')
    require(compiler_mode == 'development' or (mode == 'fast' and compiler_mode == 'release'),
            'only fast can request a release compiler')
    if platform.system() == 'Darwin':
        require(mode in ('fast', 'hosted', 'install'), 'the Mac bootstrap builds a whole install')
        return mac_bootstrap(root, out, source, mode=mode, threaded=threaded, on_failure=on_failure)
    require(not os.environ.get('KOVA_SELFHOST_CHECKER'), 'remove checker override; test the default dispatch')
    out.mkdir()
    prefix = out / 'reference'
    try:
        deps = cread.release_env(root, seed_build.linux_host())
    except SystemExit as exc:
        raise BootstrapFailure(str(exc)) from exc

    def queue(kind):
        return [root / 'tools/heavy.sh', kind, '--'] if SHARED_HOST else []

    environment = os.environ | ({'KOVA_SELFHOST_QUEUE_LOG': str(queue_log)} if queue_log else {})
    compiler_package.copy(root, out / 'input')
    shutil.copytree(out / 'input', out / 'compiler')

    def check(name, *args, **kwargs):
        try:
            run(out, *args, **kwargs)
        except subprocess.CalledProcessError as exc:
            # diff and cmp reserve 1 for a difference; higher codes mean trouble running the check.
            code = exc.returncode
            if args[0] in ('diff', 'cmp'):
                if code != 1:
                    raise
            elif not 0 < code <= 125:
                # A direct child reports -signal; a shell wrapper can report 128 + signal.
                crash = -code if code < 0 else code - 128
                if crash not in (signal.SIGABRT, signal.SIGSEGV, signal.SIGILL, signal.SIGBUS, signal.SIGFPE, signal.SIGTRAP):
                    raise
            raise BootstrapFailure(f'{name}: {exc}') from exc

    def build(driver, name, env, command='kova'):
        dest = out / name / 'bin'
        dest.mkdir(parents=True)
        if name in ('self', 'rebuild', 'threads'):
            work = dest.parent / 'work'
            work.mkdir()
            # HOME is part of the C driver key. Give both builds the same empty
            # configuration, but separate scratch and all non-std caches.
            env = dict(env, HOME=str(out / 'home'), TMPDIR=str(work), XDG_CACHE_HOME=str(work / 'cache'),
                       KOVA_INTERNAL_BOOTSTRAP_STD_C=str(out / 'std-c'))
        with (out / (name + '.log')).open('w') as log:
            # Queue as the caller, then enter the isolated build environment.
            isolate = ['/usr/bin/env', '-i', *(f'{k}={v}' for k, v in env.items())]
            flags = ['--release'] if compiler_mode == 'release' else []
            if name == 'clean':
                flags.append('--no-cache')
            check(name, *queue('candidate'), *isolate, driver, 'build', *flags, f'--out-dir={dest}',
                  f'compiler/cmd/{command}', env=environment, stdout=log, stderr=subprocess.STDOUT)
            binary = dest / command
            if not binary.is_file() or not binary.stat().st_size:
                raise BootstrapFailure(f'missing product: {binary}')
            # Older builders leave the ID reservation empty. Use the
            # newly linked driver's own post-link operation before storage.
            if name in ('dev', 'clean'):
                staged = dest / 'identified'
                check(name, *queue('candidate'), *isolate, binary, '--internal-finish-compiler', staged,
                      env=environment, stdout=log, stderr=subprocess.STDOUT)
                if not staged.is_file() or not staged.stat().st_size:
                    raise BootstrapFailure(f'missing identified product: {binary}')
                staged.replace(binary)
        check(name, 'diff', '-qr', 'input', 'compiler')
        print(name, digest(binary), flush=True)
        return binary

    pin = seed_build.PUBLIC[seed_build.linux_host()].manifest
    binary, builder, metadata, seed_env = seed_build.candidate(
        root, out, build, deps, compiler_mode, pin, fast=mode == 'fast')
    if mode == 'fast' and compiler_mode == 'development' and on_failure is not None:
        def confirm():
            driver = Path(seed_env['KOVA'])
            clean = build(driver, 'clean', seed_env)
            seed.verify(driver.parents[1], pin)
            require(seed_build.inputs(root, driver.parents[1], compiler_mode, pin) == metadata,
                    'compiler inputs changed during clean build')
            return seed_build.recheck(binary, clean, metadata)
        on_failure.append(confirm)
    print(builder, flush=True)
    snapshot = std_inputs(root)
    native_assets.install(root, prefix, binary, metadata, seed_env, queue('candidate'), environment)
    require(snapshot == std_inputs(root), 'std changed during install')
    if mode != 'fast':
        (prefix / 'bin/kova-runtime/commit').write_text(source + '\n')
    bind_std(prefix / 'bin/kova-runtime', snapshot)
    if cross or mode == 'install':
        try:
            darwin = native_assets.darwin(root, out)
        except NotRun as exc:
            if mode == 'main':  # a local run's pass is the next one's baseline: it has every target
                raise ValueError(str(exc)) from exc
            print(f'not run: macOS cross install: {exc}', flush=True)
        else:
            cross_install(root, prefix, out / 'target', darwin)
            prefix = out / 'target'
    inputs = runtime(root, prefix)
    env = dict(inputs, **deps, PATH=f'{out}/work:/usr/bin', LC_ALL='C')
    generations = f'A={digest(binary)}'
    if mode != 'fast' or threaded:
        (out / 'home').mkdir()
        (out / 'std-c').mkdir()
    if mode != 'fast':
        first = build(binary, 'self', env)
        last = build(first, 'rebuild', env)
        check('compiler fixpoint', 'cmp', first, last)
        generations += f' B={digest(first)} C={digest(last)}'
        if mode in ('install', 'hosted'):
            binary = last
    assets_dir = prefix / 'bin/kova-runtime'
    driver_id = bind_driver(binary, assets_dir)
    if threaded:
        # Build with the selected candidate before attaching its runtime. Both
        # entry points use the same sealed assets but require distinct IDs.
        fixture = build(binary, 'threads', env, 'kova_threads')
        fixture = fixture.rename(binary.with_name('kova-threads'))
        fixture_id = bind_driver(fixture, assets_dir, 'driver-threads')
        require(fixture_id != driver_id, 'threaded fixture duplicates the compiler')
        print(f'threaded compiler: {fixture} sha256={digest(fixture)} source={source}', flush=True)
    binary.with_name('kova-runtime').symlink_to(os.path.relpath(assets_dir, binary.parent))
    label = f' mode={compiler_mode}' if mode == 'fast' else ''
    identity = f'compiler: {binary}{label} sha256={digest(binary)} source={source}'
    print(identity, flush=True)
    (out / 'compiler.txt').write_text(identity + '\n')
    (out / 'builder.txt').write_text(f'{builder} {generations}\n')
    require(inputs == runtime(root, prefix), 'runtime changed during bootstrap')
    return binary, inputs


def write_environment(out, binary, runtime_env):
    deps = cread.compiler_env(ROOT, 'linux-x86_64')
    env = cread.tool_env(dict(runtime_env, KOVA=str(binary), **deps))
    # Keep the sourcing shell's search path, not the one used to build the install.
    search = [shlex.quote(str(binary.parent))]
    if env.pop('PATH', None):
        search.append(shlex.quote(str(Path(os.environ['KOVA_TOOL_LINKER_DIR']).absolute())))
    exports = ''.join(f'export {k}={shlex.quote(v)}\n' for k, v in env.items())
    staged = out / 'env.sh.new'
    staged.write_text('unset KOVA_SELFHOST_STD_SOURCE\n' + exports + 'export PATH=' + ':'.join(search) + ':"$PATH"\n')
    staged.replace(out / 'env.sh')


def main():
    p = argparse.ArgumentParser(description='Build a development install of a commit of main, with an env.sh for shells.')
    p.add_argument('sha')
    p.add_argument('--bootstrap-only', action='store_true', required=True,
                   help='build a local development install, not evidence')
    p.add_argument('--out', type=Path, required=True, help='new directory outside the checkout')
    a = p.parse_args()
    require(re.fullmatch('[0-9a-f]{9,40}', a.sha), 'give a main commit ID')
    sha = subprocess.check_output(['git', 'rev-parse', '--verify', a.sha + '^{commit}'], cwd=ROOT, text=True).strip()
    run(ROOT, 'git', 'merge-base', '--is-ancestor', sha, 'refs/heads/main')
    require(platform.system() == 'Linux' and platform.machine() == 'x86_64', 'needs x86-64 Linux')
    out = a.out.resolve()
    require(not out.is_relative_to(ROOT), 'need new --out outside checkout')

    def clean():
        require(subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip() == sha and
                not subprocess.check_output(['git', 'status', '--porcelain'], cwd=ROOT), 'need clean checkout at requested SHA')
        ignored = subprocess.check_output(['git', 'ls-files', '-oi', '--exclude-standard', '--', *compiler_package.PARTS],
                                          cwd=ROOT)
        require(not ignored, 'ignored compiler inputs')

    clean()
    binary, env = bootstrap(ROOT, out, sha, mode='install')
    clean()
    write_environment(out, binary, env)
    print('Development install only; no parity or suite verdict.')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as e:
        sys.exit(str(e))
