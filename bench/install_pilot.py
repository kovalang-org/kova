#!/usr/bin/env python3
"""Stage the ship fixture as a compiler-shaped install using an existing Kova seed."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shlex
import shutil
import subprocess as sp
import sys

from ship_route import FIXTURE, ROOT, digest, wrapper


SCHEMAS = {'recipe': 1, 'catalog': 1, 'pack': 'ship-pack-1', 'cread-wire': 1}
ENV = dict(PATH=os.defpath, LC_ALL='C', SOURCE_DATE_EPOCH='1', KOVA_CACHE='0')
RUN_ENV = dict(ENV, PATH='/empty')


def canonical(value):
    return (json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n').encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def files(directory):
    return sorted(p.relative_to(directory).as_posix() for p in directory.rglob('*') if p.is_file())


def tree(directory):
    return {name: digest(directory / name) for name in files(directory)}


def checked(argv, env, cwd, **kwargs):
    run = sp.run(argv, env=env, cwd=cwd, capture_output=True, timeout=120, **kwargs)
    if run.returncode:
        raise ValueError(f'{argv}: exit {run.returncode}\n{(run.stdout + run.stderr).decode(errors="replace")}')
    return run.stdout


def isolated(directory):
    env = dict(ENV)
    for key, name in [('HOME', 'home'), ('XDG_CACHE_HOME', 'cache'), ('TMPDIR', 'temp')]:
        path = directory / name
        path.mkdir()
        env[key] = str(path)
    return env


def toolchain(directory, fixture, zig, cc, env):
    def run(*args, **kwargs):
        return checked([cc, *args], env, directory, **kwargs).decode().strip()

    tools = {}
    for name in ('cc1', 'as', 'collect2', 'ld'):
        tool = shutil.which(run(f'-print-prog-name={name}'), path=ENV['PATH'])
        if tool is None:
            raise ValueError(f'GCC could not locate {name}')
        tools[name] = Path(tool)
    tools.update(cc=cc, python=Path(sys.executable), zig=zig)
    # Record the system headers the fixture uses and Linux's PIE link inputs.
    # The files under the package and the Kova-supplied objects/archives have their own rows.
    deps = run('-M', '-MT', 'deps', str(fixture / 'platform.c')).replace('\\\n', '')
    headers = [Path(p).resolve() for p in shlex.split(deps)[1:]]
    trace = run('-pie', '-x', 'c', '-', '-o', 'link-probe', '-Wl,-t', '-lm', '-ldl',
                input=b'int main(void) { return 0; }\n')
    libraries = [Path(p).resolve() for p in trace.splitlines()]
    return {
        'gcc-target': run('-dumpmachine'),
        'executables': {name: digest(path) for name, path in tools.items()},
        'headers': [(p.name, digest(p)) for p in headers if not p.is_relative_to(fixture)],
        'pie-link': [(p.name, digest(p)) for p in libraries if not p.is_relative_to(directory)],
    }


def run_pilot(out, seed_prefix, reader, reader_header, stash, stash_header, zig):
    out.mkdir()
    seed = out / 'seed/bin'
    seed.mkdir(parents=True)
    shutil.copy2(seed_prefix / 'bin/kova', seed / 'kova')
    # Do not use seed packs or seed install metadata as candidate inputs. The seed
    # reads its own std sources and uses its matching precompiled C/runtime objects.
    shutil.copytree(seed_prefix / 'bin/kova-runtime', seed / 'kova-runtime',
                    ignore=shutil.ignore_patterns('commit', 'std-prefix.image', 'std-*.pack'))
    kova = seed / 'kova'
    seed_inputs = tree(seed)
    seed_env = isolated(seed.parent)
    version = checked([kova, 'version'], seed_env, seed.parent).decode().strip()
    print(f'seed: {version}; install sha256 {sha(canonical(seed_inputs))}', flush=True)

    archives = out / 'archives'
    archives.mkdir()
    for name, source in [('libkova_cread.a', reader), ('libkstash.a', stash)]:
        shutil.copy2(source, archives / name)
    source = out / 'source'
    shutil.copytree(FIXTURE, source)
    cmd = Path('cmd/install_candidate')
    (source / cmd).mkdir(parents=True)
    shutil.copy2(ROOT / 'compiler/pilots/install_dag/main.kova', source / cmd)
    shutil.copy2(reader_header, source / 'src/kova_cread.h')
    shutil.copy2(stash_header, source / 'src/kstash.h')

    cc = Path('/usr/bin/gcc')
    driver = wrapper(out / 'cc', f'exec {shlex.join([str(cc), f"-L{archives}"])} "$@"\n')
    probe = out / 'toolchain'
    probe.mkdir()
    toolchain_inputs = toolchain(probe, source, zig, cc, isolated(probe))
    target = 'linux-' + platform.machine().replace('aarch64', 'arm64')
    flags = ['build', '--release', '--no-cache', f'--target={target}']
    options = {'kova': flags, 'link': ['-L<archives>'], 'build-env': ENV, 'run-env': RUN_ENV}
    docs = out / 'docs'
    shutil.copytree(ROOT / 'docs', docs)

    def prepare(directory):
        package = directory / 'package'
        shutil.copytree(source, package)
        # A miniature carried source/doc bundle with a sorted name index. Its
        # canonical encoding is generated; the recipe keys the original assets.
        asset_roots = {'docs': docs, 'std': ROOT / 'lib/std', 'input': package / 'input'}
        assets = {f'{role}/{name}': (root / name).read_bytes()
                  for role, root in asset_roots.items() for name in files(root)
                  if name.endswith(('.md', '.kova', '.h'))}
        catalog = canonical({'schema': SCHEMAS['catalog'],
                             'files': {name: data.decode('utf-8') for name, data in assets.items()}})
        recipe = {
            'schemas': SCHEMAS,
            'sources': tree(package),
            'generators': {name: digest(ROOT / name) for name in (
                'build.zig', 'build.zig.zon', 'bench/install_pilot.py', 'bench/ship_route.py')},
            'assets': {name: sha(data) for name, data in assets.items()},
            'target': target,
            'options': options,
            'archives': tree(archives),
            'seed': seed_inputs,
            'toolchain': toolchain_inputs,
            'profile': {'mode': 'none'},  # Native lane. No implicit profile environment.
        }
        manifest = canonical(recipe)
        (directory / 'recipe.json').write_bytes(manifest)
        identity = sha(manifest)
        generated = [f'fn pack_schema() String {{\n    return "{SCHEMAS["pack"]}"\n}}\n',
                     f'fn recipe_identity() String {{\n    return "{identity}"\n}}\n']
        for name, data in [('catalog', catalog), ('header', assets['input/c.h']), ('token', assets['input/token.h'])]:
            rows = ''.join(f'        {b},\n' for b in hashlib.sha256(data).digest())
            generated.append(f'fn {name}_digest() [32]u8 {{\n    return [\n{rows}    ]\n}}\n')
        (package / cmd / 'recipe.kova').write_text('\n'.join(generated))
        return package, identity, catalog

    def build(directory, producer=None):
        package, identity, catalog = prepare(directory)
        install = directory / 'install'
        install.mkdir()
        args = [kova, *flags, f'--out-dir={install}', package / cmd]
        if producer:
            args[:0] = [producer, 'build']
        env = dict(isolated(directory), CC=driver)
        (directory / 'build.log').write_bytes(checked(args, env, package))
        exe = install / 'install_candidate'
        (install / 'catalog.json').write_bytes(catalog)
        return exe, identity, package / 'input'

    def exercise(exe, inputs):
        # Execution only: no seed, C driver, archives, or source tree on PATH.
        directory = exe.parent.parent
        env = dict(RUN_ENV, HOME=str(directory / 'home'))
        payload = checked([exe, 'emit', inputs, directory / 'store'], env, directory)
        pack = exe.with_name('header.pack')
        pack.write_bytes(payload)
        for _ in range(2):
            if checked([exe, 'use'], env, directory) != payload:
                raise ValueError('installed pack differs from the source-generated table')
        return pack

    results = []
    producer = None
    for stage in ('stage-1', 'stage-2', 'stage-3'):
        directory = out / stage
        exe, identity, inputs = build(directory, producer)
        pack = exercise(exe, inputs)
        row = (identity, digest(exe), digest(exe.with_name('catalog.json')), digest(pack))
        print(f'{stage}: recipe, executable, catalog, pack: {" ".join(row)}', flush=True)
        results.append(row)
        producer = exe
    if len({row[0] for row in results}) != 1 or results[1] != results[2]:
        raise ValueError('stage-2 and stage-3 did not converge on one install recipe and payload')

    def refuses(argv, reason):
        result = sp.run(argv, env=RUN_ENV, cwd=out, capture_output=True, timeout=10)
        if (result.returncode, result.stdout, result.stderr) != (1, b'', reason + b'\n'):
            raise ValueError(f'expected the install to refuse reuse: {result}')

    mismatch = b'pack schema or recipe does not match the install'
    added = docs / 'install-asset.md'
    added.write_text('A newly installed topic.\n')
    changed_exe, changed_id, changed_inputs = build(out / 'added-asset', producer)
    rebuild = [changed_exe, 'build', '/does-not-exist', 'build']
    if changed_id == results[2][0]:
        raise ValueError('adding an asset did not change the install recipe')
    changed_pack = changed_exe.with_name('header.pack')
    changed_pack.write_bytes(pack.read_bytes())
    refuses(rebuild, mismatch)
    changed_catalog = changed_exe.with_name('catalog.json')
    catalog = changed_catalog.read_bytes()
    changed_catalog.write_bytes(producer.with_name('catalog.json').read_bytes())
    refuses(rebuild, b'catalog does not match the installed recipe')
    changed_catalog.write_bytes(catalog)
    same_recipe_pack = exercise(changed_exe, changed_inputs).read_bytes()
    changed_pack.write_bytes(same_recipe_pack.replace(b'ship-pack-1\n', b'ship-pack-0\n', 1))
    refuses(rebuild, mismatch)
    changed_pack.write_bytes(same_recipe_pack)
    token = changed_inputs / 'token.h'
    original = token.read_bytes()
    token.write_bytes(original + b'\n')
    refuses([changed_exe, 'emit', changed_inputs, out / 'unused-store'], b'sources do not match the installed recipe')
    token.write_bytes(original)
    added.unlink()
    _, restored_id, restored_catalog = prepare(out / 'removed-asset')
    if restored_id != results[2][0] or sha(restored_catalog) != results[2][2]:
        raise ValueError('removing the added asset did not restore the recipe and catalog')
    if tree(seed) != seed_inputs:
        raise ValueError('the staged seed install changed during convergence')
    print('install pilot: PASS (stage-2 = stage-3; warm read, asset add/remove, stale source/catalog/pack and old schema)', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('out', 'seed', 'reader', 'reader_header', 'stash', 'stash_header', 'zig'):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    try:
        run_pilot(*(path.resolve() for path in vars(args).values()))
    except (ValueError, OSError, sp.SubprocessError) as e:
        sys.exit(str(e))


if __name__ == '__main__':
    main()
