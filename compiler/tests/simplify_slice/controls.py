"""Check that changing only a simplify row's status makes the receipt fail."""

from pathlib import Path
import shutil
import subprocess
import sys


def main(driver, capture, out):
    capture, out = Path(capture), Path(out)
    out.mkdir()
    shutil.copyfile(capture / 'graphs.rows', out / 'graphs.rows')
    rows = [line.split('\t') for line in (capture / 'graphs.tsv').read_text().splitlines()]
    for stage, old, new, why in (
        ('simplify-after-promote', 'skipped', 'unchanged', 'pipeline would skip, recorded unchanged'),
        ('simplify-after-promote', 'unchanged', 'skipped', 'pipeline would run, recorded skipped'),
        ('simplify', 'edited', 'skipped', 'simplify: status skipped contradicts its graph frame'),
    ):
        row = next(r for r in rows if r[0] == 'graph' and r[10:12] == [stage, old])
        row[11] = new
        (out / 'graphs.tsv').write_text(''.join('\t'.join(r) + '\n' for r in rows))
        result = subprocess.run([driver, 'receipt', out], capture_output=True, text=True)
        row[11] = old
        if result.returncode == 0 or why not in result.stdout + result.stderr:
            raise SystemExit(f'expected refusal: {why}\n{result.stdout}{result.stderr}')
        print(f'refused: {why}')


if __name__ == '__main__':
    main(*sys.argv[1:])
