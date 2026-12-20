"""Produce the proof while capturing it; never infer optimisation from an executable or a log."""
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import shutil
import subprocess
import tarfile
import tempfile
import time
import tomllib

from bootstrap import seed
import cread
import native_assets
import seed_build
import std_objects
from release import version
from target_cases import host_target
import verdicts
import verify_switch


TARGET = host_target()


def linked_id(binary):
    # Recompute the Linux post-link ID over the image with an empty reservation.
    image = bytearray(binary.read_bytes())
    tag = b'Kova:compiler:v1Kova:content-id:'
    slots = [i + 32 for i in range(0, len(image), 4096) if image.startswith(tag, i)]
    seed.require(len(slots) == 1, f'missing or ambiguous compiler ID: {binary}')
    at = slots[0]
    filled = image[at:at + 64]
    image[at:at + 64] = bytes(64)
    digest = hashlib.sha256(b'Kova linked compiler v1')
    digest.update(image)
    seed.require(filled == digest.digest() * 2, f'invalid linked compiler ID: {binary}')
    return digest.hexdigest()


def shadow(source, proof):
    manifest = generate(source, proof, public=True)
    receipt = proof / 'release.json'
    receipt.write_text(json.dumps(manifest, indent=2, sort_keys=True) + '\n')
    return seed.digest(receipt)


def install(proof, expected, darwin, dest):
    """Publish only the final compiler and its freshly bound cross install."""
    seed.require(not dest.exists() and not dest.is_symlink(), f'expected a new directory: {dest}')
    data = (proof / 'release.json').read_bytes()
    seed.require(hashlib.sha256(data).hexdigest() == expected, 'wrong release manifest SHA-256')
    record = json.loads(data)
    seed.require(record['target'] == TARGET and record['checks'] is True and
                 record['parent'] == seed_build.PUBLIC[TARGET].manifest, 'expected a checked public seed build')
    builds = record['builds']
    final = builds['C']
    seed.require(final['product'] == 'kova' and final['flags'] == ['--no-cache', '--release'] and
                 final['sha256'] == final['driver'] == builds['B']['sha256'] and
                 final['sha256'] != record['std_writer'], 'expected the release fixpoint')
    linux = proof / 'reference'
    assets = linux / seed.ASSETS
    seed.require(seed.inventory(assets) == record['assets'], 'release assets changed')
    seed.require(seed.digest(linux / 'runtime_index') == record['index_writer'], 'index writer changed')
    stamp = record['runtime_id']
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        stage = Path(tmp)
        binary = stage / 'bin/kova'
        binary.parent.mkdir()
        shutil.copyfile(proof / 'C/kova', binary)
        binary.chmod(0o755)
        seed.require(seed.digest(binary) == final['sha256'] and linked_id(binary) == final['linked_id'],
                     'wrong release compiler')
        verify_switch.cross_install(proof / 'source', linux, stage, darwin, distribution=True)
        installed = stage / seed.ASSETS
        seed.require((installed / 'commit').read_text() == record['source'] + '\n', 'wrong release commit')
        pair = bytes.fromhex(final['linked_id'] + stamp)
        seed.require((installed / 'snapshot/driver').read_bytes() == pair, 'wrong release driver binding')
        std_objects.verify(installed)
        version.check_install(stage, version.trigger((proof / 'source' / version.ZON).read_text()), record['source'])
        native_assets.runtime.verify_indexes(binary.parent, stamp, full=True)
        for arch in seed.RUNTIMES:
            seed.require(seed.runtime_id(stage, arch) == stamp, f'wrong runtime identity for {arch}')
        # The bridge produced the packs. Require the final reader to open both
        # forms from its sibling install with no launcher or existing cache.
        verify_switch.run(stage, binary, '--internal-verify-std-packs', installed,
                          env=dict(HOME=tmp, LC_ALL='C', PATH=''))
        binary.parent.rename(dest)
    print(f"installed {record['source']} kova={final['sha256']} runtime={stamp}")


def capture(source, proof):
    manifest = generate(source, proof, public=False)
    pair = cread.verified(proof / 'source', TARGET)
    dest = proof / 'seed'
    result = seed.pack(dest, manifest, proof / 'C/kova', manifest['builds']['C']['sha256'], proof / 'reference', pair)
    seed.verify(dest, result)
    return result


def generate(source, proof, *, public):
    host = seed.host(minimum=(2, 34)) if public else seed.host()
    seed.require(TARGET == 'linux-x86_64' or (public and TARGET == 'linux-arm64'), 'unsupported release host')
    seed.require(re.fullmatch('[0-9a-f]{40}', source), 'expected a full commit ID')
    seed.require(not os.environ.get('KOVA_TOOL_LINKER_DIR'), 'remove linker override for capture')
    expected = seed_build.PUBLIC[TARGET] if public else None
    pin = expected.manifest if public else seed_build.PIN
    parent = seed_build.location(pin)
    origin = seed.verify(parent, pin)
    if public:
        seed.require(origin['source'] == expected.source, 'wrong public seed source')
    tree = subprocess.check_output(['git', 'rev-parse', source + '^{commit}^{tree}'], text=True).strip()
    proof.mkdir()
    root = proof / 'source'
    with (proof / 'source.tar').open('w+b') as archive:
        subprocess.run(['git', 'archive', source], stdout=archive, check=True)
        archive.seek(0)
        with tarfile.open(fileobj=archive) as tar:
            tar.extractall(root, filter='data')
    package = tomllib.loads((root / 'compiler/kova.toml').read_text())
    seed.require(package.get('release', {}).get('checks', True) is True, 'compiler disables release checks')
    std = verify_switch.std_inputs(root)
    reference = proof / 'reference'
    deps = cread.release_env(root, TARGET)
    if public:
        # Enterprise Linux 9 defaults to x86-64-v2, above the release baseline.
        deps['CC'] += ' ' + ' '.join(native_assets.runtime.baseline(host['arch']))
        if TARGET == 'linux-x86_64':
            deps['CC'] += ' -mtune=generic'
        else:
            # GNU ld records the temporary kova-code.o path in the arm64
            # symbol table. Use the same pinned LLD as the runtime links.
            deps['CC'] += ' -fuse-ld=lld'
    results = {}
    products = {parent / 'bin/kova': seed.digest(parent / 'bin/kova')}
    metadata = seed_build.inputs(root, parent, pin=pin, reader_host=TARGET)

    if public:
        seed.require(package.get('deps') == {'kstash': seed.KSTASH}, 'unexpected release dependencies')
        stamp = native_assets.asset_stamp(root, metadata)

    def run(name, args, env):
        print(name, os.getloadavg(), *args, flush=True)
        start = time.monotonic()
        before = resource.getrusage(resource.RUSAGE_CHILDREN)
        with (proof / f'{name}.log').open('wb') as log:
            subprocess.run(args, cwd=root, env=env, stdout=log, stderr=subprocess.STDOUT, check=True)
        after = resource.getrusage(resource.RUSAGE_CHILDREN)
        cpu = after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime
        print(f'{name}: {cpu:.2f}s CPU, {time.monotonic() - start:.2f}s wall', flush=True)
        seed.require(seed_build.sources(root / 'compiler') == metadata['compiler'], f'{name} changed compiler sources')
        if public:
            seed.compiler_deps(root, env, stage=False)

    def environment(work, driver):
        work.mkdir()
        env = seed.environment(parent, pin, work)
        env.pop('LIBRARY_PATH')
        env.update(deps)
        seed.compiler_deps(root, env)
        if driver:
            env.pop('KOVA_SELFHOST_STD_SOURCE')
            env.update(verify_switch.runtime(root, reference), KOVA=str(driver))
        elif TARGET == 'linux-arm64':
            # The public seed alone needs a newer libc. Don't pass a library
            # search path to its children (especially the C compiler/linker).
            env['KOVA'] = '/opt/seed/kova'
        return env

    def build(name, driver=None, *, release=False, command='kova'):
        work = proof / name
        env = environment(work, driver)
        builder = driver or parent / 'bin/kova'
        seed.require(products[builder] == seed.digest(builder), f'{name} driver changed')
        flags = ['--no-cache', *(['--release'] if release else [])]
        run(name, [env['KOVA'], 'build', *flags, f'--out-dir={work}', f'compiler/cmd/{command}'], env)
        product = work / command
        if not driver and command == 'kova':
            staged = work / 'identified'
            run('finish', [product, '--internal-finish-compiler', staged], env)
            staged.replace(product)
        seed.require(product.is_file() and not product.is_symlink() and product.stat().st_size and
                     os.access(product, os.X_OK), f'{name} did not produce an executable')
        products[product] = seed.digest(product)
        results[name] = dict(driver=products[builder], flags=flags, product=command, sha256=products[product])
        if public and command == 'kova':
            results[name]['linked_id'] = linked_id(product)
        print(name, results[name]['sha256'], flush=True)
        return product

    bridge = build('development')
    old_fmt = build('development-format', command='kova_format')
    # The bridge writes the current image and packs without the seed's sidecars.
    asset_env = environment(proof / 'assets', None)
    native_assets.install(root, reference, bridge, metadata, asset_env, [], os.environ, cold=public, reader_host=TARGET)
    if public:
        seed.compiler_deps(root, asset_env, stage=False)
        writer = seed.digest(reference / 'runtime_index')
    assets = reference / seed.ASSETS
    (assets / 'commit').write_text(source + '\n')
    seed.require(std == verify_switch.std_inputs(root), 'std changed during install')
    verify_switch.bind_std(assets, std)
    binding = (assets / 'std.inputs').read_bytes()
    if public:
        seed.require(binding[:32].hex() == stamp, 'runtime does not match release inputs')
        inventory = seed.inventory(assets)
    c = qualify(build, bridge, old_fmt)
    if public:
        seed.require(native_assets.asset_stamp(root, metadata) == stamp, 'release asset inputs changed')
        seed.require(seed.digest(reference / 'runtime_index') == writer, 'index writer changed')
        seed.require(seed.inventory(assets) == inventory, 'release assets changed')
        seed.require(seed_build.inputs(root, parent, pin=pin, reader_host=TARGET) == metadata, 'release inputs changed')
    else:
        check_package(run, proof, c, environment(proof / 'tests', c))
    for name, record in results.items():
        seed.require(seed.digest(proof / name / record['product']) == record['sha256'], f'{name} product changed')
    seed.require(std == verify_switch.std_inputs(root) and binding == (assets / 'std.inputs').read_bytes(),
                 'std inputs changed during capture')
    seed.verify(parent, pin)
    manifest = dict(source=source, tree=tree, host=host, tools=seed.tools(),
                    origin='native checked release via development bridge', parent=pin,
                    parent_source=origin['source'], builds=results,
                    std_writer=seed.digest(bridge))
    if public:
        manifest.update(target=TARGET, checks=True, assets=inventory, inputs=metadata,
                        dependency=seed.KSTASH_TREE, index_writer=writer, runtime_id=stamp)
    else:
        manifest['tests'] = seed.digest(proof / 'tests.log')
    return manifest


def check_package(run, proof, compiler, env):
    run('list', [compiler, 'test', '--list', 'compiler'], env)
    run('tests', [compiler, 'test', '--no-cache', 'compiler'], env)
    errors = verdicts.package_results((proof / 'list.log').read_text().splitlines(),
                                      (proof / 'tests.log').read_text().splitlines())
    seed.require(not errors, '; '.join(errors))


def qualify(build, bridge, old_fmt):
    a = build('A', bridge, release=True)
    seed.require(seed.digest(a) != seed.digest(bridge), 'release A matches development bridge')
    b = build('B', a, release=True)
    c = build('C', b, release=True)
    seed.require(seed.digest(b) == seed.digest(c), 'release fixpoint mismatch')
    seed.require(seed.digest(c) != seed.digest(bridge), 'release product matches development bridge')
    fmt = build('release-format', b, release=True, command='kova_format')
    again = build('rebuilt-format', c, release=True, command='kova_format')
    seed.require(seed.digest(fmt) == seed.digest(again), 'release formatter mismatch')
    seed.require(seed.digest(fmt) != seed.digest(old_fmt), 'release formatter matches development formatter')
    # The pin may emit different code. Compare two builders running the current code generator.
    for name, command, label, released in (('development', 'kova', 'compiler', c),
                                           ('format', 'kova_format', 'formatter', fmt)):
        expected = build('bridge-' + name, bridge, command=command)
        actual = build('candidate-' + name, c, command=command)
        seed.require(seed.digest(actual) == seed.digest(expected), f'development {label} mismatch')
        seed.require(seed.digest(actual) != seed.digest(released), f'release {label} matches development {label}')
        if command == 'kova':
            seed.require(seed.digest(actual) != seed.digest(a), 'release A matches development compiler')
    return c
