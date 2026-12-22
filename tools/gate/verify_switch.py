#!/usr/bin/env python3
"""Collect development compiler evidence. Never change source, baselines or the default compiler."""
import argparse
from collections import Counter
from contextlib import chdir
import csv
import hashlib
import json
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
import cread  # noqa: E402
import native_assets  # noqa: E402
import std_objects  # noqa: E402
from macos_target import MACOS_MIN  # noqa: E402
from remote_run import NotRun  # noqa: E402
from bootstrap import seed  # noqa: E402
import seed_build  # noqa: E402
import zig_reference  # noqa: E402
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


STD_ASSETS = ('std-prefix.image', 'std-written.pack', 'std-hosted.pack')


def inventory(assets, inputs, record):
    # Names are byte-sorted relative paths, not absolute install locations.
    names = inputs['lib/std']
    require(names and all(b'\n' not in n for n in names), 'invalid std inventory')
    guides = [name for name in inputs['docs'] if name.endswith(b'.md') and b'/' not in name]
    require(guides and all(b'\n' not in n for n in guides), 'invalid documentation inventory')
    hashes = b''.join(bytes.fromhex(digest(assets / name)) for name in STD_ASSETS)
    return b'KOVASTD1' + record + hashes + b'\n'.join(names) + b'\n\n' + b'\n'.join(guides)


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


def reference_build(*, portable=False):
    # Bootstrap and fast's separate release prefix must request the same shared install.
    return ['zig', 'build', 'install', 'cases-runner', '-Doptimize=ReleaseFast',
            *(['-Dcpu=baseline'] if portable else []), '--summary', 'line']


def zig_environment(env):
    # Neither the native linker nor the command comparison selects a different Zig install.
    return {k: v for k, v in env.items() if k not in ('KOVA_TOOL_LINKER_DIR', 'KOVA_COMMAND_QUALIFY')}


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


def install_reference(root, prefix, *, portable=False, queue=(), environment=None):
    require(not (prefix / 'bin/kova-runtime').exists(), 'runtime already published')
    snapshot = std_inputs(root)
    run(root, *PY, 'tools/shared_build.py', '--into', prefix, *queue,
        *reference_build(portable=portable), env=zig_environment(environment or os.environ))
    print('reference', digest(prefix / 'bin/kova'), flush=True)
    require(snapshot == std_inputs(root), 'std changed during install')
    zig_reference.filter_std(snapshot['lib/std'])
    bind_std(prefix / 'bin/kova-runtime', snapshot, portable=portable)


def cross_install(root, native, target, cross, *, distribution=False, macos=False):
    """Publish a separate generation; never overlay the tested native install."""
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
    if macos:
        from release import linux_kits
        linux_kits.install(dest, (dest / 'commit').read_text().strip(), *cross)
        run(root, native / 'runtime_index', target / 'bin', stamp, 'full')
    else:
        require(not (target / mac).exists(), 'unexpected Darwin assets in Linux install')
        build_darwin.install(root, target / mac, *cross)
        run(root, native / 'runtime_index', target / 'bin', stamp, 'darwin')
    for mode in ('dev', 'release'):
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
    # Only the pinned entry, never the builder's other caches.
    seed.compiler_deps(out, {'XDG_CACHE_HOME': str(dest / 'cache')})
    (dest / 'linux.sha256').write_text(seed_build.sources(dest / 'linux'))
    (dest / 'source').write_text(sha)


def pair_manifest(prefix):
    entries = []
    for name in ('kova', 'cases'):
        path = prefix / 'bin' / name
        require(not path.is_symlink() and path.is_file() and path.stat().st_size and os.access(path, os.X_OK),
                f'missing or invalid executable: {path}')
        entries.append(f'{digest(path)}  bin/{name}\n')
    return ''.join(entries)


def export_pair(prefix, sha):
    (prefix / 'pair.sha256').write_text(pair_manifest(prefix))
    (prefix / 'source').write_text(sha)


def verify_pair(prefix, sha, role):
    require((prefix / 'source').read_text() == sha, f'wrong {role} commit')
    require(pair_manifest(prefix) == (prefix / 'pair.sha256').read_text(), f'{role} executable mismatch')


def verify_reference(root, reference, sha):
    verify_pair(reference, sha, 'reference')
    assets = reference / 'bin/kova-runtime'
    inputs = std_inputs(root)
    zig_reference.filter_std(inputs['lib/std'])
    verify_snapshot(assets, assets / 'snapshot', inputs, binding(assets, inputs))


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
    return binary, cross_install(root, dest / 'linux', dest / 'dev', native_assets.darwin(root, dest))


# Later code generators need not reproduce the frozen Zig compiler's output.
SWITCH_SHA = '2dabda44b17ed670bff1783f3aec3f1e72bf2d24'


def require_switch(source, mode):
    require(source == SWITCH_SHA and mode == 'reference',
            f'Zig byte comparisons require the reference bootstrap at {SWITCH_SHA}; '
            'use --bootstrap-only for a development install')


def mac_bootstrap(root, out, source, *, kits, threaded=False):
    """The Mac's compiler and install from the public seed: the release recipe, with development builds. With `kits`,
    the install links for the Linux targets too."""
    host = 'macos-arm64'
    pin = seed_build.PUBLIC[host].manifest
    builder = seed_build.location(pin)
    out.mkdir()
    shutil.copytree(root / 'compiler', out / 'compiler', ignore=shutil.ignore_patterns('kova-out'))
    sources, inputs = seed_build.sources(root / 'compiler'), std_inputs(root)
    deps = dict(cread.release_env(root, host), MACOSX_DEPLOYMENT_TARGET=MACOS_MIN, ZERO_AR_DATE='1')
    native, target = out / 'reference', out / 'target'

    def build(name, driver, command='kova'):
        work, dest = out / name, out / name / 'bin'
        dest.mkdir(parents=True)
        env = seed.environment(builder, pin, work)
        env.pop('LIBRARY_PATH')
        env.update(deps)
        seed.compiler_deps(root, env)
        if name != 'A':
            env.pop('KOVA_SELFHOST_STD_SOURCE')
            env.update(runtime(root, native), KOVA=str(driver))
        run(out, driver, 'build', '--no-cache', f'--out-dir={dest}', f'compiler/cmd/{command}', env=env)
        binary = dest / command
        if name == 'A':  # The seed leaves the ID reservation empty.
            run(out, binary, '--internal-finish-compiler', dest / 'identified', env=env)
            (dest / 'identified').replace(binary)
        return binary

    first = build('A', builder / 'bin/kova')
    with chdir(root):
        native_assets.install_darwin(native, first, builder)
    assets = native / seed.ASSETS
    (assets / 'commit').write_text(source + '\n')
    bind_std(assets, inputs)
    second = build('B', first)
    binary = build('C', second)
    require(digest(second) == digest(binary), 'macOS compiler fixpoint mismatch')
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
    seed.verify(builder, pin)
    require(sources == seed_build.sources(out / 'compiler') == seed_build.sources(root / 'compiler')
            and inputs == std_inputs(root), 'sources changed during bootstrap')
    (out / 'builder.txt').write_text(f'builder: seed manifest={pin} A={digest(first)} B={digest(second)} '
                                     f'C={digest(binary)}\n')
    return binary, env


def bootstrap(root, out, source, *, mode, compare=False, cross=False, reference=False, queue_log=None,
              compiler_mode='development', threaded=False):
    """Keep all inputs fixed across the system-linked development builds."""
    require(not threaded or not compare, 'threaded fixture requires a native bootstrap')
    if compare:
        require_switch(source, mode)
    else:
        require(mode in ('fast', 'main', 'hosted', 'install'), f'unknown bootstrap mode: {mode}')
    require(compiler_mode == 'development' or (mode == 'fast' and compiler_mode == 'release'),
            'only fast can request a release compiler')
    if platform.system() == 'Darwin':
        require(mode in ('hosted', 'install'), 'the Mac bootstrap builds a whole install')
        return mac_bootstrap(root, out, source, kits=mode == 'hosted', threaded=threaded)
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
    shutil.copytree(root / 'compiler', out / 'input', ignore=shutil.ignore_patterns('kova-out'))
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

    def build(driver, name, env, command='kova', **options):
        dest = out / name / 'bin'
        dest.mkdir(parents=True)
        if not compare and name in ('self', 'rebuild', 'threads'):
            work = dest.parent / 'work'
            work.mkdir()
            # HOME is part of the C driver key. Give both builds the same empty
            # configuration, but separate scratch and all non-std caches.
            env = dict(env, HOME=str(out / 'home'), TMPDIR=str(work), XDG_CACHE_HOME=str(work / 'cache'),
                       KOVA_INTERNAL_BOOTSTRAP_STD_C=str(out / 'std-c'))
            seed.compiler_deps(root, env)
        with (out / (name + '.log')).open('w') as log:
            # Queue as the caller, then enter the isolated build environment.
            isolate = []
            if not compare:
                isolate = ['/usr/bin/env', '-i', *(f'{k}={v}' for k, v in env.items())]
            flags = ['--release'] if compiler_mode == 'release' else []
            check(name, *queue('candidate'), *isolate, driver, 'build', *flags, f'--out-dir={dest}',
                  f'compiler/cmd/{command}',
                  env=environment if isolate else env | options, stdout=log, stderr=subprocess.STDOUT)
            binary = dest / command
            if not binary.is_file() or not binary.stat().st_size:
                raise BootstrapFailure(f'missing product: {binary}')
            # Older builders leave the ID reservation empty. Use the
            # newly linked driver's own post-link operation before storage.
            if (name == 'dev' and mode != 'reference') or name in ('seed', 'reference-compiler'):
                staged = dest / 'identified'
                check(name, *queue('candidate'), *isolate, binary, '--internal-finish-compiler', staged,
                      env=environment if isolate else env | options, stdout=log, stderr=subprocess.STDOUT)
                if not staged.is_file() or not staged.stat().st_size:
                    raise BootstrapFailure(f'missing identified product: {binary}')
                staged.replace(binary)
        check(name, 'diff', '-qr', 'input', 'compiler')
        print(name, digest(binary), flush=True)
        return binary

    if compare:
        # The original switch proof starts from Zig and keeps its historical layout.
        install_reference(root, prefix, queue=queue('build'), environment=environment)
        zig = prefix / 'bin/kova'
        builder = f'builder: reference sha256={digest(zig)}'
    else:
        pin = seed_build.PUBLIC[seed_build.linux_host()].manifest if mode == 'hosted' else seed_build.PIN
        binary, builder, metadata, seed_env = seed_build.candidate(root, out, build, deps, compiler_mode, pin)
        print(builder, flush=True)
        snapshot = std_inputs(root)
        native_assets.install(root, prefix, binary, metadata, seed_env, queue('candidate'), environment)
        require(snapshot == std_inputs(root), 'std changed during install')
        if mode != 'fast':
            (prefix / 'bin/kova-runtime/commit').write_text(source + '\n')
        bind_std(prefix / 'bin/kova-runtime', snapshot)
        if reference:  # Independent command recordings and comparisons.
            install_reference(root, out / 'zig-reference', queue=queue('build'), environment=environment)
        if cross or mode == 'install':
            try:
                darwin = native_assets.darwin(root, out)
            except NotRun as exc:
                if cross:
                    raise ValueError(str(exc)) from exc
                print(f'not run: macOS cross install: {exc}', flush=True)
            else:
                cross_install(root, prefix, out / 'target', darwin)
                prefix = out / 'target'
    inputs = runtime(root, prefix)
    if compare:
        env = cread.tool_env(environment | inputs | deps)
        binary = build(zig, 'seed', env)
    else:
        env = dict(inputs, **deps, PATH=f'{out}/work:/usr/bin', LC_ALL='C')
    generations = f'A={digest(binary)}'
    if not compare and (mode != 'fast' or threaded):
        (out / 'home').mkdir()
        (out / 'std-c').mkdir()
    if mode != 'fast':
        if compare:
            fmt = build(binary, 'formatter', env, 'kova_format')
            ref = build(zig, 'reference-formatter', env, 'kova_format', KOVA_INTERNAL_NO_STD_PACK='1')
            run(out, 'cmp', fmt, ref)
        first = build(binary, 'self', env)
        if compare:
            ref = build(zig, 'reference-compiler', env, KOVA_INTERNAL_NO_STD_PACK='1')
            run(out, 'cmp', first, ref)
        last = build(first, 'dev' if compare else 'rebuild', env)
        check('compiler fixpoint', 'cmp', first, last)
        generations += f' B={digest(first)} C={digest(last)}'
        if mode in ('install', 'hosted', 'reference'):
            binary = last
    assets_dir = prefix / 'bin/kova-runtime'
    if not compare:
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
    if compare:
        run(root, *queue('test'), 'bash', 'compiler/tests/std_assets/stale.sh',
            env=dict(env, KOVA=str(binary), TMPDIR=str(out)))
    label = f' mode={compiler_mode}' if mode == 'fast' else ''
    identity = f'compiler: {binary}{label} sha256={digest(binary)} source={source}'
    print(identity, flush=True)
    (out / 'compiler.txt').write_text(identity + '\n')
    (out / 'builder.txt').write_text(f'{builder} {generations}\n')
    require(inputs == runtime(root, prefix), 'runtime changed during bootstrap')
    return binary, inputs


def actions(rows):
    result = {}
    for unit, name in [('action', 'commands.tsv'), ('evidence', 'cases.tsv')]:
        path = rows / name
        print(path, digest(path))
        counts = Counter()
        with path.open(newline='') as f:
            for r in csv.DictReader(f, delimiter='\t', strict=True):
                key = (unit, r['case'], r['command'], r['fixture'], r['occurrence'])
                verdict = r['verdict']
                require(key not in result and r['sidecars'] == 'absent' and verdict in
                        ('equal', 'unported', 'differs', 'reference-only skip'), f'invalid row {key}')
                result[key] = verdict
                counts[verdict] += 1
                if verdict == 'reference-only skip':
                    require(r['command'] == 'case' and r['detail'], f'unexplained skip {key}')
                    print('review skip:', r['case'], r['detail'])
        print(unit, dict(counts))
        require(counts['equal'], f'no equal rows in {path}')
    return result


def paired_actions(before):
    recursive = before / 'recursive'
    require(not (recursive / 'single-engine').exists(), 'need independent checker observations')
    modes = [mode for mode in ('frame', 'default') if (recursive / f'paired-{mode}').is_file()]
    require(len(modes) == 1, 'expected one paired checker receipt')
    mode, = modes
    stamp = (recursive / f'paired-{mode}').read_text().splitlines()
    require(len(stamp) == 7 and all(re.fullmatch('[0-9a-f]{40}', s) for s in stamp[:3]),
            'invalid paired checker receipt')
    tip, tree, checked = stamp[:3]

    def git(*args):
        return subprocess.check_output(['git', *args], cwd=ROOT, text=True).strip()

    require(git('rev-parse', tip + '^{tree}') == tree, 'paired source tree mismatch')
    source = git('show', tip + ':compiler/src/checker/check_package.kova')
    selector = '!= "frame"' if mode == 'frame' else '== "recursive"'
    require(f'env::get("KOVA_SELFHOST_CHECKER", io) {selector}' in source, 'not the dual checker source')
    print('paired source:', tip, 'tree:', tree, 'checked as:', checked)
    paths = git('ls-tree', '-r', '--name-only', tip, 'tests/cases').splitlines()
    cases = {'/'.join(p.parts[2:4]) for p in map(Path, paths) if len(p.parts) == 5 and p.name == 'expected.txt'}
    tables = ('commands.tsv', 'cases.tsv')
    require(all(not (before / name).samefile(recursive / name) for name in tables), 'reused checker rows')
    expected = [f'{label} {name} {digest(root / name)}'
                for label, root in [(mode, before), ('recursive', recursive)] for name in tables]
    require(expected == stamp[3:], 'paired row digests disagree')
    old, new = actions(before), actions(recursive)
    for rows in (old, new):
        for unit in ('action', 'evidence'):
            require({k[1] for k in rows if k[0] == unit} == cases, f'incomplete paired {unit} inventory')
    return old, new


def train(rows, before):
    current = actions(rows)
    with (rows / 'verdicts.tsv').open(newline='') as f:
        recorded = {tuple(r[:5]): r[5] for r in csv.reader(f, delimiter='\t') if r[0] in ('action', 'evidence')}
    require(current == recorded, f'{rows}: comparison and recorded verdict sets disagree')
    inventory = {str(p.parent.relative_to(ROOT / 'tests/cases')) for p in (ROOT / 'tests/cases').glob('*/*/expected.txt')}
    require({k[1] for k in current if k[0] == 'action'} == inventory, 'incomplete case inventory')
    failures = [k for k, v in current.items() if k[0] == 'action' and v in ('differs', 'unported')]
    require(not failures, f'{len(failures)} ordinary failures: {failures[:5]}')
    old, new = paired_actions(before)
    gaps = [k for k, v in old.items() if v == 'equal' and new.get(k) != 'equal']
    require(not gaps and 'differs' not in new.values(), f'engine: lost keys {gaps[:5]} or recursive differs')


def whole(sha, binary, env, out):
    expected = digest(binary)
    log = out / 'main.log'
    with log.open('w') as f:
        run(ROOT, *PY, 'tools/test.py', 'main', '--at', sha, '--candidate', binary, '-v',
            env=os.environ | env, stdout=f, stderr=subprocess.STDOUT)
    paths = re.findall(r'^Test receipts: (.+)$', log.read_text(errors='replace'), re.M)
    require(len(paths) == 1, 'no unique fresh receipt')
    directory = Path(paths[0])
    check_report(directory, sha, expected, str(binary))
    require(digest(binary) == expected, 'compiler changed during main')
    for name in ('plan.json', 'verdicts.json', 'REPORT.md'):
        shutil.copyfile(directory / name, out / name)


def check_report(directory, sha, expected, compiler):
    print(directory / 'REPORT.md')
    plan = json.loads((directory / 'plan.json').read_text())
    require(plan['candidate'] == sha and plan['options']['compiler'] == compiler and
            not any(plan['options'].get(k) for k in ('only', 'branch', 'full', 'reuse', 'reference_prefix')) and
            (directory / 'result').read_text().strip() == 'pass', 'wrong run or verdict')
    data = json.loads((directory / 'verdicts.json').read_text())
    required = {'core', 'kova-check', 'cases', 'cases-diagnostics', 'checking-heap', 'check-docs', 'c-table-parity', 'difftest'}
    for lane, lines in data['compilers'].items():
        for line in lines:
            if line.startswith('compiler: candidate '):
                require(f' sha256={expected} ' in line, f'{lane}: wrong compiler')
                if compiler == 'development':
                    require(line.endswith(f' source={sha}'), f'{lane}: wrong compiler source')
                if data['lanes'][lane][0] == 'pass':
                    required.discard(lane)
    require(not required, f'missing candidate passes: {sorted(required)}')
    require(any(line.startswith('compiler: zig-') for line in data['compilers']['core']), 'missing LLVM oracle')


def defaults(sha, fast):
    common = subprocess.check_output(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'],
                                     cwd=ROOT, text=True).strip()
    lines = fast.read_text().splitlines()
    compilers = [line for line in lines if line.startswith('note: compiler: ')]
    require(len(compilers) == 1 and any(
        line.startswith('PASS ') and ' · cases ' in line and ' · saved' not in line for line in lines),
        'need a fresh fast cases pass with provenance')
    match = re.search(r' sha256=([0-9a-f]{64}) source=' + sha +
                      r'(?: runtime=[0-9a-f]{64} assets=[0-9a-f]{64})?$', compilers[0])
    require(match, 'wrong fast compiler source')
    check_report(Path(common) / 'kova-test/main' / sha, sha, match[1], 'development')
    print('Default fast and main:', sha, match[1])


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
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('sha')
    p.add_argument('--published', type=Path, help='published comparison store, keyed by 12 hex digits')
    p.add_argument('--before', type=Path, help='paired checker rows with a default or frame receipt')
    p.add_argument('--out', type=Path, help='new directory outside the checkout')
    mode = p.add_mutually_exclusive_group()
    mode.add_argument('--bootstrap-only', action='store_true', help='build a local development install, not evidence')
    mode.add_argument('--plan', action='store_true')
    mode.add_argument('--rows-only', action='store_true')
    mode.add_argument('--defaults', type=Path, metavar='FAST_LOG', help='check default fast and main receipts only')
    a = p.parse_args()
    require(re.fullmatch('[0-9a-f]{9,40}', a.sha), 'give a main commit ID')
    sha = subprocess.check_output(['git', 'rev-parse', '--verify', a.sha + '^{commit}'], cwd=ROOT, text=True).strip()
    run(ROOT, 'git', 'merge-base', '--is-ancestor', sha, 'refs/heads/main')
    if not (a.bootstrap_only or a.defaults or a.rows_only):
        require_switch(sha, 'reference')
        print(sha, 'published ordinary rows; pre-switch exact keys; formatter, compiler and rebuild cmp; main --candidate')
        print('Manual review required: dispatch removal, four witnesses, direct spellings, skips, semantic differences, defaults.')
    if a.plan:
        print('No execution. Full run requires --published STORE --before ROWS --out NEW_DIR')
        print('zig build install cases-runner -Doptimize=ReleaseFast; dev seed; formatter vs unpacked Zig;')
        print('self vs unpacked Zig; dev vs self; tools/test.py main --at', sha, '--candidate NEW_DIR/dev/bin/kova -v')
        return
    if a.defaults:
        defaults(sha, a.defaults)
        return
    require(platform.system() == 'Linux' and platform.machine() == 'x86_64', 'needs x86-64 Linux')

    def clean():
        require(subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip() == sha and
                not subprocess.check_output(['git', 'status', '--porcelain'], cwd=ROOT), 'need clean checkout at requested SHA')
        ignored = subprocess.check_output(['git', 'ls-files', '-oi', '--exclude-standard', 'compiler'], cwd=ROOT)
        require(not any(b'/kova-out/' not in p for p in ignored.splitlines()), 'ignored compiler inputs')

    clean()
    if a.bootstrap_only:
        require(a.out and not a.out.resolve().is_relative_to(ROOT), 'need new --out outside checkout')
        out = a.out.resolve()
        binary, env = bootstrap(ROOT, out, sha, mode='install')
        clean()
        write_environment(out, binary, env)
        print('Development install only; no parity or suite verdict.')
        return
    require(a.published and a.before, 'need --published and --before')
    rows = a.published.resolve() / sha[:12] / 'rows'
    require(not rows.parent.is_symlink(), 'need published SHA directory, not a link')
    for path in (ROOT / 'compiler').rglob('*.kova'):
        for n, line in enumerate(path.read_text().splitlines(), 1):
            if '// stage0:' in line or 'KOVA_SELFHOST_CHECKER' in line:
                print('review dispatch/spelling:', path, n, line.strip())
    train(rows, a.before.resolve())
    if a.rows_only:
        print('Rows only; no builds or suite run.')
        return
    require(a.out and not a.out.resolve().is_relative_to(ROOT), 'need new --out outside checkout')
    require(not any(k.startswith(('KOVA_SELFHOST_', 'KOVA_INTERNAL_')) for k in os.environ), 'remove compiler overrides')
    out = a.out.resolve()
    binary, env = bootstrap(ROOT, out, sha, mode='reference', compare=True)
    clean()
    whole(sha, binary, env, out)
    clean()
    print('Automated comparisons complete; manual review still required.')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as e:
        sys.exit(str(e))
