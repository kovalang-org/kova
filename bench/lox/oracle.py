"""Extract deterministic output from the Lox benchmark inputs."""

from decimal import Decimal
import math


def equal(actual, expected):
    if actual != expected:
        raise ValueError(f"expected {expected!r}, got {actual!r}")

def lox_signature(data, name, size):
    rows = data.decode().splitlines()
    if name in ('equality', 'string_equality'):
        equal(rows[::2], ['loop', 'elapsed', 'equals'])
        stable, times = rows[::2], rows[1::2]
    elif name == 'zoo_batch':
        total, batches = map(Decimal, rows[:2])
        if not batches.is_finite() or batches != batches.to_integral_value() or batches <= 0:
            raise ValueError(f'invalid zoo batch count: {batches}')
        equal(total, batches * (6000 if size == 'smoke' else 60000))
        stable, times = [], rows[2:]
        equal(len(times), 1)
    else:
        stable, times = rows[:-1], rows[-1:]
        if name == 'zoo':
            stable = [str(int(Decimal(stable[0])))]
    if not times or not all(math.isfinite(float(x)) for x in times):
        raise ValueError(f'invalid Lox timing fields: {times!r}')
    return stable


if __name__ == '__main__':
    import argparse
    from pathlib import Path
    import subprocess

    parser = argparse.ArgumentParser(description='Check guest equality outside the timed inputs.')
    parser.add_argument('executable', type=Path, nargs='+')
    args = parser.parse_args()
    directory = Path(__file__).resolve().parent
    expected = (directory / 'equality-check.stdout').read_bytes()
    for exe in args.executable:
        process = subprocess.run([exe.resolve(strict=True), directory / 'equality-check.lox'],
                                 stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        try:
            equal((process.returncode, process.stdout, process.stderr), (0, expected, b''))
        except ValueError as error:
            parser.exit(1, f'{exe}: {error}\n')
        print(f'{exe}: equality oracle passed')
