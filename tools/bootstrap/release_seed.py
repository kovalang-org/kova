"""Produce the proof while capturing it; never infer optimisation from an executable or a log."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import chdir
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import time
import tomllib

from bootstrap import function_order, seed
import build_darwin
import check_cread_archive
import cread
import native_assets
import seed_build
import std_objects
from release import version
from target_cases import host_target
import verify_switch


TARGET = host_target()
MAC = 'macos-arm64'
# Compiler block counts and inline sites, recorded on x86-64 Linux for every target
# (src/mir/layout_profile.kova). This is a build input, not something regenerated during bootstrap.
LAYOUT_PROFILE = 'tools/bootstrap/layout.profile'
FLOOR_SEED = Path('/opt/seed/kova')  # tools/release/Containerfile.linux-arm64


def linked_id(binary, target=TARGET):
    # Recompute the Linux post-link ID over the image with an empty reservation.
    image = bytearray(binary.read_bytes())
    tag = b'Kova:compiler:v1Kova:content-id:'
    slots = [i + 32 for i in range(0, len(image), 4096) if image.startswith(tag, i)]
    seed.require(len(slots) == 1, f'missing or ambiguous compiler ID: {binary}')
    at = slots[0]
    filled = image[at:at + 64]
    if target == MAC:
        # codesign replaced the original linker's signature after filling
        # the slot. Verify the signed image and both copies of the ID instead.
        seed.require(len(filled) == 64 and any(filled) and filled[:32] == filled[32:],
                     f'invalid signed compiler ID: {binary}')
        subprocess.run(['/usr/bin/codesign', '--verify', '--strict', '-R=identifier kova', binary], check=True)
        return filled[:32].hex()
    image[at:at + 64] = bytes(64)
    digest = hashlib.sha256(b'Kova linked compiler v1')
    digest.update(image)
    seed.require(filled == digest.digest() * 2, f'invalid linked compiler ID: {binary}')
    return digest.hexdigest()


def laid_out(log, profile):
    """Count input rows independently: the ordinary reader skips bad and duplicate rows."""
    note = re.search(r'^note: layout profile: (\d+) of (\d+) functions still have the blocks it lists; '
                     r'(\d+) plan-only rows; (\d+) of (\d+) callers matched; (\d+) of (\d+) sites spliced$', log, re.M)
    seed.require(note, f'the compiler took no layout from {LAYOUT_PROFILE}')
    matched, total, plans, replayed, callers, spliced, sites = map(int, note.groups())
    print(note[0], flush=True)
    return dict(matched=matched, total=total, plans=plans, rows=len(profile.splitlines()) - 1,
                replayed=replayed, callers=callers, spliced=spliced, sites=sites)


def require_coverage(coverage):
    seed.require(coverage and coverage['total'] + coverage['plans'] == coverage['rows'],
                 f'missing, malformed or duplicate rows in {LAYOUT_PROFILE}')
    matched, total = coverage['matched'], coverage['total']
    seed.require(matched <= total, 'more profile matches than rows')
    seed.require(total and 90 * total <= 100 * matched,
                 f'layout profile: {matched} of {total} functions: below 90%; '
                 'run python3 tools/profile/record.py before release')
    # A stale call plan can still leave nearly all final block hashes intact.
    replayed, callers = coverage.get('replayed', 0), coverage.get('callers', 0)
    seed.require(callers and 80 * callers <= 100 * replayed <= 100 * callers,
                 f'layout profile: {replayed} of {callers} callers: expected at least 80%; '
                 'run python3 tools/profile/record.py before release')
    seed.require(0 < coverage['spliced'] <= coverage['sites'], 'expected planned sites to splice')


def shadow(source, proof, target=TARGET):
    manifest = generate(source, proof, target=target)
    receipt = proof / 'release.json'
    receipt.write_text(json.dumps(manifest, indent=2, sort_keys=True) + '\n')
    return seed.digest(receipt)


def local(source, proof, ancestor):
    """The compiler that shadow() builds, for this machine alone: from ANCESTOR, the release-built kova of an earlier
    commit, instead of the seed, and without the proof. Returns the compiler; its runtime is in PROOF/reference.

    The ancestor's code generator makes only the first compiler. That one makes A, as the seed's development bridge
    does in shadow(), so from A on both build the same bytes."""
    generate(source, proof, ancestor=ancestor)
    return proof / 'B/kova'


def first(source, proof, ancestor):
    """Like local(), but the first compiler, which ANCESTOR's code generator made: it runs SOURCE's compiler and
    builds what local()'s builds, at another speed and size. For what a commit does, never for how fast it is."""
    generate(source, proof, ancestor=ancestor, only_first=True)
    return proof / 'ancestor/kova'


def install(proof, expected, cross, dest, target=TARGET, *, kits=None):
    """Publish only the final compiler and its freshly bound cross install."""
    seed.require(not dest.exists() and not dest.is_symlink(), f'expected a new directory: {dest}')
    data = (proof / 'release.json').read_bytes()
    seed.require(hashlib.sha256(data).hexdigest() == expected, 'wrong release manifest SHA-256')
    record = json.loads(data)
    seed.require(record['target'] == target and record['checks'] is True and
                 record['parent'] == seed_build.PUBLIC[target].manifest, 'expected a checked public seed build')
    builds = record['builds']
    final = builds['C']
    seed.require(final['product'] == 'kova' and final['flags'] == ['--no-cache', '--release'] and
                 final['sha256'] == final['driver'] == builds['B']['sha256'] and
                 final['sha256'] != record['std_writer'], 'expected the release fixpoint')
    require_coverage(final.get('coverage'))
    native = proof / 'reference'
    assets = native / seed.ASSETS
    seed.require(seed.inventory(assets) == record['assets'], 'release assets changed')
    seed.require(seed.digest(native / 'runtime_index') == record['index_writer'], 'index writer changed')
    stamp = record['runtime_id']
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp)
        binary = stage / 'bin/kova'
        binary.parent.mkdir()
        shutil.copyfile(proof / 'C/kova', binary)
        binary.chmod(0o755)
        seed.require(seed.digest(binary) == final['sha256'] and linked_id(binary, target) == final['linked_id'],
                     'wrong release compiler')
        verify_switch.cross_install(proof / 'source', native, stage, cross, distribution=True, macos=target == MAC, kits=kits)
        installed = stage / seed.ASSETS
        seed.require((installed / 'commit').read_text() == record['source'] + '\n', 'wrong release commit')
        pair = bytes.fromhex(final['linked_id'] + stamp)
        seed.require((installed / 'snapshot/driver').read_bytes() == pair, 'wrong release driver binding')
        if target != MAC:  # Only Linux installs ship precompiled std PIE objects.
            std_objects.verify(installed)
        version.check_install(stage, version.parse((proof / 'source' / version.PACKAGE).read_text()), record['source'])
        native_assets.runtime.verify_indexes(binary.parent, stamp, full=True)
        for arch in seed.RUNTIMES:
            seed.require(seed.runtime_id(stage, arch) == stamp, f'wrong runtime identity for {arch}')
        # The bridge produced the packs. Require the final reader to open both
        # forms from its sibling install with no launcher or existing cache.
        verify_switch.run(stage, binary, '--internal-verify-std-packs', installed,
                          env=dict(HOME=tmp, LC_ALL='C', PATH=''))
        binary.parent.rename(dest)
    print(f"installed {record['source']} kova={final['sha256']} runtime={stamp}")
    return final['sha256']


def generate(source, proof, *, target=TARGET, ancestor=None, only_first=False):
    host = seed.host()
    seed.require(target == TARGET, f'wrong release host for {target}')
    seed.require(target in seed_build.PUBLIC, 'unsupported release host')
    mac = target == MAC
    seed.require(re.fullmatch('[0-9a-f]{40}', source), 'expected a full commit ID')
    seed.require(not os.environ.get('KOVA_TOOL_LINKER_DIR'), 'remove linker override for capture')
    expected = seed_build.PUBLIC[target]
    pin = expected.manifest
    parent = seed_build.location(pin)
    origin = seed.verify(parent, pin)
    seed.require(origin['source'] == expected.source, 'wrong public seed source')
    tree = subprocess.check_output(['git', 'rev-parse', source + '^{commit}^{tree}'], text=True).strip()
    proof.mkdir()
    root = proof / 'source'
    with (proof / 'source.tar').open('w+b') as archive:
        subprocess.run(['git', 'archive', source], stdout=archive, check=True)
        archive.seek(0)
        with tarfile.open(fileobj=archive) as tar:
            tar.extractall(root, filter='data')
    package = tomllib.loads((root / 'kova.toml').read_text())
    seed.require(package.get('release', {}).get('checks', True) is True, 'compiler disables release checks')
    std = verify_switch.std_inputs(root)
    reference = proof / 'reference'
    deps = cread.release_env(root, target)
    if mac:
        reader = Path(deps['CPATH']) / 'libkova_cread.a'
        check_cread_archive.check_macos(reader)
        print(f'pinned {target} reader {seed.digest(reader)}')
        deps.update(MACOSX_DEPLOYMENT_TARGET=check_cread_archive.MACOS_MIN, ZERO_AR_DATE='1')
    else:
        # Enterprise Linux 9 defaults to x86-64-v2, above the release baseline.
        deps['CC'] += ' ' + ' '.join(native_assets.runtime.baseline(host['arch']))
        if target == 'linux-x86_64':
            deps['CC'] += ' -mtune=generic'
        else:
            # GNU ld records the temporary kova-code.o path in the arm64
            # symbol table. Use the same pinned LLD as the runtime links.
            deps['CC'] += ' -fuse-ld=lld'
    results = {}
    products = {path: seed.digest(path) for path in (parent / 'bin/kova', *([ancestor] if ancestor else []))}

    def inputs():
        if mac:
            with chdir(root):
                return dict(seed=pin, compiler=seed_build.compiler_sources(root),
                            reader=seed_build.sources(root / 'vendor/cread' / target),
                            toolchain=build_darwin.sdk_inputs().record)
        return seed_build.inputs(root, parent, 'development', pin, reader_host=target)

    metadata = inputs()

    seed.require('deps' not in package, 'unexpected release dependencies')
    if not mac:
        stamp = native_assets.asset_stamp(root, metadata)

    def run(name, args, env):
        print(name, os.getloadavg(), *args, flush=True)
        start = time.monotonic()
        with (proof / f'{name}.log').open('wb') as log:
            process = subprocess.Popen(args, cwd=root, env=env, stdout=log, stderr=subprocess.STDOUT)
            _, status, used = os.wait4(process.pid, 0)  # its own use: other builds may run beside it
            process.returncode = os.waitstatus_to_exitcode(status)
        print(f'{name}: {used.ru_utime + used.ru_stime:.2f}s CPU, {time.monotonic() - start:.2f}s wall', flush=True)
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, args)
        seed.require(seed_build.compiler_sources(root) == metadata['compiler'], f'{name} changed compiler sources')

    def environment(work, driver):
        work.mkdir()
        env = seed.environment(parent, pin, work)
        env.pop('LIBRARY_PATH')
        env.update(deps)
        if ancestor and driver == ancestor:  # it finds its own runtime and std beside it
            env = {k: v for k, v in env.items() if not k.startswith('KOVA_SELFHOST_')} | dict(KOVA=str(driver))
        elif driver:
            env.pop('KOVA_SELFHOST_STD_SOURCE')
            env.update(verify_switch.runtime(root, reference), KOVA=str(driver))
        elif target == 'linux-arm64' and FLOOR_SEED.exists():
            # In the release container, the seed runs on a newer libc, which seeds older than 90fd482be need.
            # Don't pass a library search path to its children (especially the C
            # compiler/linker). Elsewhere the seed runs on the host's own libc.
            env['KOVA'] = str(FLOOR_SEED)
        return env

    order = proof / 'order.txt'

    def record(compiler, name='order'):
        print(name, flush=True)
        start, work = time.monotonic(), proof / name
        work.with_suffix('.txt').write_text(function_order.record(compiler, root, work, environment(work, compiler)))
        print(f'{name}: {time.monotonic() - start:.2f}s wall', flush=True)
        return seed.digest(work.with_suffix('.txt'))

    def build(name, driver=None, *, release=False, command='kova'):
        work = proof / name
        env = environment(work, driver)
        builder = driver or parent / 'bin/kova'
        seed.require(products[builder] == seed.digest(builder), f'{name} driver changed')
        flags = ['--no-cache', *(['--release'] if release else [])]
        # A is made to be recorded and to build B: B and C, which must be equal, are the ones laid out.
        if release and command == 'kova' and name in ('B', 'C'):
            if order.exists():
                env['KOVA_INTERNAL_FUNCTION_ORDER'] = str(order)
            if (root / LAYOUT_PROFILE).exists():
                env['KOVA_INTERNAL_LAYOUT_PROFILE'] = str(root / LAYOUT_PROFILE)
        run(name, [env['KOVA'], 'build', *flags, f'--out-dir={work}', f'cmd/{command}'], env)
        product = work / command
        if not driver and command == 'kova':
            staged = work / 'identified'
            run('finish', [product, '--internal-finish-compiler', staged], env)
            staged.replace(product)
        seed.require(product.is_file() and not product.is_symlink() and product.stat().st_size and
                     os.access(product, os.X_OK), f'{name} did not produce an executable')
        products[product] = seed.digest(product)
        results[name] = dict(driver=products[builder], flags=flags, product=command, sha256=products[product])
        if 'KOVA_INTERNAL_LAYOUT_PROFILE' in env:
            log = (proof / f'{name}.log').read_text()
            results[name]['coverage'] = laid_out(log, (root / LAYOUT_PROFILE).read_bytes())
        if command == 'kova':
            results[name]['linked_id'] = linked_id(product, target)
        print(name, results[name]['sha256'], flush=True)
        return product

    assets = reference / seed.ASSETS
    with ThreadPoolExecutor(3) as pool:
        if not mac:  # The runtimes need only sources.
            asset_env = environment(proof / 'assets', None)
            runtimes = pool.submit(native_assets.install, root, reference, None, metadata, asset_env, [], os.environ,
                                   cold=not ancestor, reader_host=target)
        if ancestor:
            bridge = build('ancestor', ancestor, release=True)
        else:
            old_fmt = pool.submit(build, 'development-format', command='kova_format')
            bridge = build('development')
            old_fmt = old_fmt.result()
        # The bridge writes the current image and packs without the seed's sidecars.
        if mac:
            with chdir(root):
                stamp = native_assets.install_darwin(reference, bridge, parent)
        else:
            runtimes.result()
            identity = seed.runtime_id(reference, host['arch'])
            native_assets.write_std(bridge, assets, native_assets.std_env(root, identity, proof / 'assets'))
    writer = seed.digest(reference / 'runtime_index')
    (assets / 'commit').write_text(source + '\n')
    seed.require(std == verify_switch.std_inputs(root), 'std changed during install')
    verify_switch.bind_std(assets, std)
    binding = (assets / 'std.inputs').read_bytes()
    seed.require(binding[:32].hex() == stamp, 'runtime does not match release inputs')
    inventory = seed.inventory(assets)
    recorder = None if mac else record
    if not only_first:
        if ancestor:
            chain(build, bridge, recorder)
        else:
            qualify(build, bridge, old_fmt, recorder)
    with chdir(root):
        current = native_assets.darwin_stamp(build_darwin.sdk_inputs()) if mac else native_assets.asset_stamp(root, metadata)
    seed.require(current == stamp, 'release asset inputs changed')
    seed.require(seed.digest(reference / 'runtime_index') == writer, 'index writer changed')
    seed.require(seed.inventory(assets) == inventory, 'release assets changed')
    seed.require(inputs() == metadata, 'release inputs changed')
    for name, record in results.items():
        seed.require(seed.digest(proof / name / record['product']) == record['sha256'], f'{name} product changed')
    seed.require(std == verify_switch.std_inputs(root) and binding == (assets / 'std.inputs').read_bytes(),
                 'std inputs changed during capture')
    seed.verify(parent, pin)
    manifest = dict(source=source, tree=tree, host=host, tools=seed.tools(),
                    origin='native checked release via development bridge', parent=pin,
                    parent_source=origin['source'], builds=results,
                    std_writer=seed.digest(bridge), target=target, checks=True, assets=inventory, inputs=metadata,
                    index_writer=writer, runtime_id=stamp)
    if order.exists():
        manifest['function_order'] = seed.digest(order)
    return manifest


def chain(build, bridge, record):
    """The release compiler as the bridge makes it, A, and as A makes it, B, in the order A's functions run."""
    a = build('A', bridge, release=True)
    order = record(a) if record else None
    b = build('B', a, release=True)
    seed.require(not record or seed.digest(a) != seed.digest(b), 'the function order changed nothing')
    return a, b, order


def qualify(build, bridge, old_fmt, record):
    commands = {'development': 'kova', 'format': 'kova_format'}
    # Builds that don't need each other's product run side by side, at most three with the chain's own.
    with ThreadPoolExecutor(2) as pool:
        def side(name, driver, **options):
            return pool.submit(build, name, driver, **options)

        # The pin may emit different code. Compare two builders running the current code generator.
        expected = {name: side('bridge-' + name, bridge, command=command) for name, command in commands.items()}
        a, b, order = chain(build, bridge, record)
        seed.require(seed.digest(a) != seed.digest(bridge), 'release A matches development bridge')
        # B and C share one order, so their comparison can't show that it changes from run to run.
        again = pool.submit(record, a, 'order-again') if record else None
        fmt = side('release-format', b, release=True, command='kova_format')
        c = build('C', b, release=True)
        seed.require(seed.digest(b) == seed.digest(c), 'release fixpoint mismatch')
        seed.require(seed.digest(c) != seed.digest(bridge), 'release product matches development bridge')
        rebuilt = side('rebuilt-format', c, release=True, command='kova_format')
        actual = {name: side('candidate-' + name, c, command=command) for name, command in commands.items()}
        if record:
            seed.require(again.result() == order, 'two recordings of the function order differ')
        fmt = fmt.result()
        seed.require(seed.digest(fmt) == seed.digest(rebuilt.result()), 'release formatter mismatch')
        seed.require(seed.digest(fmt) != seed.digest(old_fmt), 'release formatter matches development formatter')
        for name, label, released in (('development', 'compiler', c), ('format', 'formatter', fmt)):
            product = actual[name].result()
            seed.require(seed.digest(product) == seed.digest(expected[name].result()), f'development {label} mismatch')
            seed.require(seed.digest(product) != seed.digest(released), f'release {label} matches development {label}')
            if name == 'development':
                seed.require(seed.digest(product) != seed.digest(a), 'release A matches development compiler')
    return c
