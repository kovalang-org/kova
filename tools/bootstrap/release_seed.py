"""Produce the proof while capturing it; never infer optimisation from an executable or a log."""
import os
from pathlib import Path
import re
import resource
import subprocess
import tarfile
import time
import tomllib

from bootstrap import seed
import cread
import native_assets
import seed_build
import verdicts
import verify_switch


def capture(source, proof):
    seed.require(seed.host()['arch'] == 'x86_64', 'release capture requires Linux x86-64')
    seed.require(re.fullmatch('[0-9a-f]{40}', source), 'expected a full commit ID')
    seed.require(not os.environ.get('KOVA_TOOL_LINKER_DIR'), 'remove linker override for capture')
    parent = seed_build.location()
    pin = seed_build.PIN
    origin = seed.verify(parent, pin)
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
    compiler = seed_build.sources(root / 'compiler')
    std = verify_switch.std_inputs(root)
    pair = cread.verified(root, 'linux-x86_64')
    reference = proof / 'reference'
    deps = cread.compiler_env(root, 'linux-x86_64', reference)
    results = {}

    def run(name, args, env):
        print(name, os.getloadavg(), *args, flush=True)
        start = time.monotonic()
        before = resource.getrusage(resource.RUSAGE_CHILDREN)
        with (proof / f'{name}.log').open('wb') as log:
            subprocess.run(args, cwd=root, env=env, stdout=log, stderr=subprocess.STDOUT, check=True)
        after = resource.getrusage(resource.RUSAGE_CHILDREN)
        cpu = after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime
        print(f'{name}: {cpu:.2f}s CPU, {time.monotonic() - start:.2f}s wall', flush=True)
        seed.require(seed_build.sources(root / 'compiler') == compiler, f'{name} changed compiler sources')

    def environment(work, driver):
        work.mkdir()
        env = seed.environment(parent, pin, work)
        env.pop('LIBRARY_PATH')
        env.update(deps)
        seed.compiler_deps(root, env)
        if driver:
            env.pop('KOVA_SELFHOST_STD_SOURCE')
            env.update(verify_switch.runtime(root, reference), KOVA=str(driver))
        return env

    def build(name, driver=None, *, release=False, command='kova'):
        work = proof / name
        env = environment(work, driver)
        flags = ['--no-cache', *(['--release'] if release else [])]
        run(name, [env['KOVA'], 'build', *flags, f'--out-dir={work}', f'compiler/cmd/{command}'], env)
        product = work / command
        if not driver and command == 'kova':
            staged = work / 'identified'
            run('finish', [product, '--internal-finish-compiler', staged], env)
            staged.replace(product)
        results[name] = dict(driver=seed.digest(Path(env['KOVA'])), flags=flags, product=command,
                             sha256=seed.digest(product))
        print(name, results[name]['sha256'], flush=True)
        return product

    bridge = build('development')
    old_fmt = build('development-format', command='kova_format')
    # The bridge writes the current image and packs without the seed's sidecars.
    metadata = seed_build.inputs(root, parent, pin=pin)
    native_assets.install(root, reference, bridge, metadata, environment(proof / 'assets', None), [], os.environ)
    assets = reference / seed.ASSETS
    (assets / 'commit').write_text(source + '\n')
    seed.require(std == verify_switch.std_inputs(root), 'std changed during install')
    verify_switch.bind_std(assets, std)
    binding = (assets / 'std.inputs').read_bytes()
    c = qualify(build, bridge, old_fmt)
    check_package(run, proof, c, environment(proof / 'tests', c))
    for name, record in results.items():
        seed.require(seed.digest(proof / name / record['product']) == record['sha256'], f'{name} product changed')
    seed.require(std == verify_switch.std_inputs(root) and binding == (assets / 'std.inputs').read_bytes(),
                 'std inputs changed during capture')
    seed.verify(parent, pin)
    manifest = dict(source=source, tree=tree, host=seed.host(), tools=seed.tools(),
                    origin='native checked release via development bridge', parent=pin,
                    parent_source=origin['source'], builds=results, tests=seed.digest(proof / 'tests.log'),
                    std_writer=seed.digest(bridge))
    dest = proof / 'seed'
    result = seed.pack(dest, manifest, c, results['C']['sha256'], reference, pair)
    seed.verify(dest, result)
    return result


def check_package(run, proof, compiler, env):
    run('list', [compiler, 'test', '--list', 'compiler'], env)
    run('tests', [compiler, 'test', '--no-cache', 'compiler'], env)
    errors = verdicts.package_results((proof / 'list.log').read_text().splitlines(),
                                      (proof / 'tests.log').read_text().splitlines())
    seed.require(not errors, '; '.join(errors))


def qualify(build, bridge, old_fmt):
    a = build('A', bridge, release=True)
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
    return c
