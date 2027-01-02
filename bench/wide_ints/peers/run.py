"""Build the two wide-integer programs outside the scoreboard and check every row."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess as sp

import cases

HERE = Path(__file__).resolve().parent
LANES = ('clang', 'intx', 'zig', 'rust', 'go')
HEADER = 'cc1580a31f8472ed01df55aa75d0a1d3cd8c695c69e522c69d232fb6e1522dc5'
LIMBS = {'pidigits': '13124335889109293308', 'mulhash': '13637911440367556603 11900787461508787339'}


def build(directory, lane, program, v3=False, release=True):
    """Stage a clean package. Return source, executable, command and environment for both builds."""
    directory.mkdir(parents=True)
    limbs = program == 'limbs'
    cpu = 'x86-64-v3' if v3 else 'x86-64'
    env = dict(os.environ, GOAMD64='v3' if v3 else 'v1', GOCACHE=str(directory / 'gocache'),
               RUSTFLAGS=f'-Ctarget-cpu={cpu}', ZIG_GLOBAL_CACHE_DIR=str(directory / 'zigcache'))
    for key in ('CARGO_ENCODED_RUSTFLAGS', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'GOFLAGS'):
        env.pop(key, None)
    exe = directory / 'app'
    if lane in ('clang', 'intx'):
        source = HERE.parent / 'c/main.c' if limbs else HERE / 'main.cpp'
        flags = ['-O3', '-DNDEBUG'] if release else ['-O0']
        if lane == 'intx':
            include = Path(os.environ.get('INTX_INCLUDE', '/usr/local/include')).resolve()
            header = include / 'intx/intx.hpp'
            if not header.is_file() or hashlib.sha256(header.read_bytes()).hexdigest() != HEADER:
                raise SystemExit('Set INTX_INCLUDE to the include directory of intx v0.16.1')
            flags += ['-DINTX', '-I', include]
        driver = ['clang'] if limbs and lane == 'clang' else ['clang++', '-std=c++20', '-x', 'c++']
        cmd = [*driver, '--no-default-config', f'-march={cpu}', *flags, source.name, '-o', exe]
    elif lane == 'zig':
        source = HERE / ('limbs.zig' if limbs else 'main.zig')
        cmd = ['zig', 'build-exe', '-lc', '-O', 'ReleaseFast' if release else 'Debug',
               '-mcpu=' + ('x86_64_v3' if v3 else 'baseline'), source.name, f'-femit-bin={exe}']
    elif lane == 'rust':
        root = HERE.parent / 'rust' if limbs else HERE
        source = root / ('src/main.rs' if limbs else 'main.rs')
        for name in ('Cargo.toml', 'Cargo.lock'):
            shutil.copy(root / name, directory)
        exe = directory / 'target' / ('release' if release else 'debug') / ('wide_ints' if limbs else 'wide-peers')
        env['CARGO_TARGET_DIR'] = str(directory / 'target')
        cmd = ['cargo', 'build', '--locked', '--offline', *(['--release'] if release else [])]
    elif lane == 'go':
        root = HERE.parent / 'go' if limbs else HERE
        source = root / 'main.go'
        shutil.copy(root / 'go.mod', directory)
        if not limbs:
            shutil.copy(root / 'go.sum', directory)
        cmd = ['go', 'build', '-mod=readonly', *([] if release else ['-gcflags=all=-N -l']), '-o', exe, 'main.go']
    else:
        raise ValueError(lane)
    target = directory / ('src/main.rs' if limbs and lane == 'rust' else source.name)
    target.parent.mkdir(exist_ok=True)
    shutil.copy(source, target)
    return target, exe, cmd, env


def check(exe, args, data, expected, timed_field=False):
    output = sp.check_output([exe, *map(str, args)], input=data, timeout=300).decode().strip()
    if timed_field:
        output, ns = output.rsplit(' ', 1)
        int(ns)
    if output != expected:
        raise SystemExit(f'{exe} {args}: expected {expected}, got {output}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    parser.add_argument('--v3', action='store_true')
    parser.add_argument('--signed', action='store_true', help='use the signed rows and ledger')
    parser.add_argument('--full', action='store_true', help='check full inputs instead of three passes')
    args = parser.parse_args()
    inputs = cases.signed_rows() if args.signed else cases.rows()
    rows = [row if args.full else (*row[:3], 3) for row in inputs]
    expected_rows = {row: cases.oracle(*row) for row in rows}
    for row, expected in expected_rows.items():
        if expected == cases.oracle(*row[:3], 1):
            raise SystemExit(f'{row}: checksum does not distinguish one pass')
    for lane in LANES:
        for program in ('limbs', 'peers'):
            directory = args.out.resolve() / lane / program
            _, exe, cmd, env = build(directory, lane, program, args.v3)
            sp.run(cmd, cwd=directory, env=env, check=True)
            if program == 'limbs':
                for op, expected in LIMBS.items():
                    check(exe, [op], b'', expected, lane != 'zig')
            else:
                for row, expected in expected_rows.items():
                    check(exe, row, cases.fixture(*row[:2]), expected)
        print(f'wide_ints {lane}: {len(rows) + len(LIMBS)} checks passed', flush=True)


if __name__ == '__main__':
    main()
