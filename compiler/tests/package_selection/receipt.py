#!/usr/bin/env python3
"""Compare the Kova package selection with the existing compiler's, input by input.

  receipt.py KOVA PORT WORK INPUT...

KOVA is a reference install's `kova`; PORT is `package_selection` built from this package; WORK
must be new. Each INPUT is a package directory; a `repos/` beside its `kova.toml` holds Git
packages by name and version, which become repositories that `https://git.example/<name>` and
`file://git.example/<name>` reach, as the case runner makes them (a case's `git-protocols.txt`
sets `GIT_ALLOW_PROTOCOL`, else `file`).

For each input, each side gets its own copy, cache, home and temporary directory. KOVA runs
`check` on the copy, recording its front end (`KOVA_INTERNAL_SEAM_FIXTURES`); where it recorded
`front-0.ksf`, PORT selects the same copy and compares the package and source rows (`select`);
a source whose recorded text is the reference's rewrite (its formatter's, typed locals' or a
fix's) and whose other fields match is counted as skipped;
where it didn't, the selection failed, and PORT compares its diagnostics with KOVA's output
(`fail`). Three rounds: a cold cache, the same cache again (every entry pinned and verified, none
fetched), and the cache with a file of every entry changed, which each side fetches again; an
input whose cold round cached nothing has only that round. The last line totals the rows of every
comparison.
"""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

TALLY = re.compile(r': (?:package|source|diagnostic|incoming diagnostic) rows: (\d+) expected, (\d+) matched, (\d+) skipped, (\d+) unmatched')


def git(args, env, cwd=None):
    subprocess.run(['git', *args], env=env, cwd=cwd, check=True, capture_output=True)


def older(version):
    return tuple(int(part) for part in version.split('.'))


def make_repos(source, into, env):
    """Each `repos/<name>/<version>/` as a commit tagged `v<version>` of the repository `into/<name>`."""
    repos = source / 'repos'
    if not repos.is_dir():
        return
    for package in sorted(p for p in repos.iterdir() if p.is_dir()):
        repo = into / package.name
        git(['init', '--quiet', str(repo)], env)
        for version in sorted((v.name for v in package.iterdir() if v.is_dir()), key=older):
            tag = f'v{version}'
            where = [f'--git-dir={repo}/.git', f'--work-tree={package / version}']
            git([*where, 'add', '--all'], env)
            git([*where, '-c', 'user.name=receipt', '-c', 'user.email=receipt@git.example', 'commit', '--quiet',
                 '--allow-empty', '-m', tag], env)
            git([f'--git-dir={repo}/.git', 'tag', tag], env)


def git_settings(side, protocols='file', config=()):
    """Git configuration isolated from the user's home, system config and hooks."""
    for leaf in ('cache', 'home', 'tmp'):
        (side / leaf).mkdir(exist_ok=True)
    config = (*config, ('core.hooksPath', '/dev/null'))
    env = {
        'XDG_CACHE_HOME': str(side / 'cache'), 'HOME': str(side / 'home'), 'TMPDIR': str(side / 'tmp'),
        'LC_ALL': 'C', 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null',
        'GIT_ALLOW_PROTOCOL': protocols, 'GIT_CONFIG_COUNT': str(len(config)),
    }
    for i, (key, value) in enumerate(config):
        env[f'GIT_CONFIG_KEY_{i}'] = key
        env[f'GIT_CONFIG_VALUE_{i}'] = value
    return env


def side_env(side, source, repos):
    env = {k: v for k, v in os.environ.items() if not k.startswith(('KOVA_', 'GIT_', 'XDG_'))}
    rewrite = f'url.file://{repos}/.insteadOf'
    protocols = source / 'git-protocols.txt'
    return env | git_settings(side, protocols.read_text().strip() if protocols.exists() else 'file',
                              ((rewrite, 'https://git.example/'), (rewrite, 'file://git.example/')))


def change_cache(side):
    """Appends a byte to the first file of every cache entry, so its hash no longer holds."""
    deps = side / 'cache/kova/deps'
    if not deps.is_dir():
        return 0
    changed = 0
    for entry in sorted(deps.glob('b3-*')):
        first = next((f for f in sorted(entry.rglob('*')) if f.is_file()), None)
        if first is not None:
            first.chmod(0o644)
            with first.open('ab') as out:
                out.write(b'\n')
            changed += 1
    return changed


def main(argv):
    if len(argv) < 5:
        sys.exit(__doc__)
    kova, port, work = Path(argv[1]).resolve(), Path(argv[2]).resolve(), Path(argv[3])
    work.mkdir()
    work = work.resolve()
    totals = [0, 0, 0, 0]
    for given in argv[4:]:
        source = Path(given).resolve()
        name = source.name
        base = work / name
        repos = base / 'repos'
        repos.mkdir(parents=True)
        make_repos(source, repos, {k: v for k, v in os.environ.items() if not k.startswith('GIT_')})
        sides = {}
        for who in ('zig', 'port'):
            side = base / who
            side.mkdir()
            shutil.copytree(source, side / name, symlinks=True, ignore=shutil.ignore_patterns('expected.txt'))
            sides[who] = (side, side_env(side, source, repos))
        for round_name in ('cold', 'warm', 'changed'):
            entries = list((sides['zig'][0] / 'cache/kova/deps').glob('b3-*'))
            if round_name != 'cold' and not entries:
                continue
            if round_name == 'changed':
                changed = [change_cache(sides[who][0]) for who in sides]
                if changed[0] == 0:
                    continue
                print(f'{name} {round_name}: changed {changed[0]} cache entries on each side')
            zside, zenv = sides['zig']
            record = zside / f'record-{round_name}'
            record.mkdir()
            ran = subprocess.run([str(kova), 'check', name], cwd=zside, capture_output=True, env={
                **zenv, 'KOVA_INTERNAL_SEAM_FIXTURES': str(record),
                'KOVA_INTERNAL_CORE_GRAPHS': str(record / 'graphs.tsv')})
            output = zside / f'output-{round_name}.txt'
            output.write_bytes(ran.stdout + ran.stderr)
            pside, penv = sides['port']
            if (record / 'front-0.ksf').exists():
                args = ['select', name, str(record / 'front-0.ksf')]
            else:
                args = ['fail', name, str(output)]
            mine = subprocess.run([str(port), *args], cwd=pside, capture_output=True, env=penv, text=True)
            print(f'{name} {round_name}: reference exit {ran.returncode}, port {args[0]}')
            sys.stdout.write(mine.stdout)
            if mine.returncode:
                print(f'{name} {round_name}: PORT FAILED (exit {mine.returncode})\n{mine.stderr}')
                totals[3] += 1
            for match in TALLY.finditer(mine.stdout):
                for k in range(4):
                    totals[k] += int(match.group(k + 1))
    print(f'TOTAL rows: {totals[0]} expected, {totals[1]} matched, {totals[2]} skipped, {totals[3]} unmatched')
    return 1 if totals[3] else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
