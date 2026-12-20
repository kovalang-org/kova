"""Benchmark status builds; each runs under the host gate."""

import argparse
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
from kova_output import executable_path  # noqa: E402
from source_layout import source_target  # noqa: E402

CLASSIC = ('set', 'sort', 'map', 'lru', 'lox', 'trees', 'json')
SCALE = {'10k': 10_000, '30k': 30_000, '100k': 100_000, 'plain24k': None, 'generic300': None}
BENCHMARKS = {
    **{name: f'bench/{name}/kova' for name in (*CLASSIC, 'sieve', 'loc', 'llm_server', 'text_walks', 'http_tls')},
    'map-cases': 'bench/map/kova-cases', 'heap-strings': 'bench/heap_strings', **dict.fromkeys(SCALE),
}
TEST_BENCH = {'map-cases', 'heap-strings'}


def call(argv, cwd, env, seconds=120, **kwargs):
    print(shlex.join(map(str, argv)), flush=True)
    return subprocess.run(['timeout', '--kill-after=3s', f'{seconds}s', *argv],
                          check=True, cwd=cwd, env=env, **kwargs)


def fresh(path):
    # An interrupted build may have left mutable fixture or output files.
    if path.exists():
        shutil.rmtree(path)
    path.mkdir(parents=True)


def prepare_benchmark(name, pkg):
    if name in SCALE:
        sys.path.insert(0, str(ROOT / 'bench'))
        try:
            if size := SCALE[name]:
                from build_scale.gen import write_package
                write_package(pkg, size, seed=964)
            else:
                from build_scale.frontend_inputs import prepare
                prepare(pkg, name)
        finally:
            sys.path.pop(0)
        return
    shutil.copytree(ROOT / BENCHMARKS[name], pkg, symlinks=True)


def expected_output(name):
    """What a classic fixture or sieve prints: 42 from Lox's smoke script; nothing from json and set, which check
    their checksum inside the program; the checksum the frozen oracle records from the others."""
    if name == 'lox':
        return b'42\n'
    if name in ('json', 'set'):
        return b''
    actions = json.loads((ROOT / 'bench/frozen/oracle/manifest.json').read_bytes())['actions']
    return f'{actions[name + "-main"]["checksum"]}\n'.encode()


def benchmark_tiers(name):
    return ('release',) if name in CLASSIC else ('dev', 'release')


def benchmark(name, kova, work, verify_lowered):
    fresh(work)
    # The classic fixtures qualify the release executable; the other status
    # builds cover both program tiers. Each tier gets the same original source.
    for tier in benchmark_tiers(name):
        pkg = work / tier / name
        prepare_benchmark(name, pkg)
        out = work / tier / 'out'
        out.mkdir()
        env = dict(os.environ, CC='/bin/false', KOVA_TEST_FRESH='1',
                   XDG_CACHE_HOME=str(work / 'cache'))
        flags = ['--release'] if tier == 'release' else []
        if verify_lowered:
            flags.append('--internal-verify-lowered')
        if name in TEST_BENCH:
            call([kova, 'test', *flags, source_target(pkg)], out, env)
        else:
            built = call([kova, 'build', *flags, pkg], out, env, stdout=subprocess.PIPE, text=True)
            exe = executable_path(built.stdout, out)
            elf = call(['readelf', '-lWd', exe], out, env, stdout=subprocess.PIPE, text=True).stdout
            (out / 'elf.log').write_text(elf)
            if 'LOAD' not in elf or re.search(r'\b(?:INTERP|NEEDED)\b', elf):
                raise ValueError(f'{exe}: expected a static executable')
            if name in CLASSIC or name == 'sieve':
                args = []
                if name == 'lox':
                    (out / 'smoke.lox').write_text('print 42;\n')
                    args = ['smoke.lox']
                run = call([exe, *args], out, env, capture_output=True)
                expected = expected_output(name)
                if run.stdout != expected or run.stderr:
                    raise ValueError(f'{name}: unexpected output: {run.stdout!r}, {run.stderr!r}')
        print(f'bench: {name} {tier}: pass', flush=True)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('name', choices=BENCHMARKS)
    parser.add_argument('kova', type=Path)
    parser.add_argument('work', type=Path)
    parser.add_argument('--verify-lowered', action='store_true')
    args = parser.parse_args(argv)
    benchmark(args.name, args.kova, args.work, args.verify_lowered)


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f'bench: {exc}')
