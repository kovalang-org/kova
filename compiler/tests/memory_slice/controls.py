"""Make two invalid tapes from a release capture with an edited simplify row."""

from pathlib import Path
import shutil
import subprocess
import sys


def check(driver, out, rows, expected):
    (out / 'graphs.tsv').write_text(''.join('\t'.join(row) for row in rows))
    result = subprocess.run([driver, 'receipt', out], capture_output=True, text=True)
    if result.returncode == 0 or expected not in result.stderr:
        raise SystemExit(f'expected refusal: {expected}\n{result.stdout}{result.stderr}')
    print(f'refused: {expected}')


def main(driver, capture, out):
    capture, out = Path(capture), Path(out)
    out.mkdir()
    shutil.copyfile(capture / 'graphs.rows', out / 'graphs.rows')
    rows = [line.split('\t') for line in (capture / 'graphs.tsv').read_text().splitlines(keepends=True)]
    at, stage = next((i, row) for i, row in enumerate(rows) if row[0] == 'graph' and row[10:12] == ['simplify', 'edited'])
    lane, ordinal = stage[1:3]
    pre = next(i for i in range(at - 1, -1, -1)
               if rows[i][0] == 'graph' and rows[i][10] == 'pre-opt'
               and rows[i][1] == lane and rows[i][3:10] == stage[3:10])
    # Change just the upstream status. The nonempty kind-1 frame stays intact.
    stage[11] = 'skipped'
    check(driver, out, rows, f'lane {lane} ordinal {ordinal} simplify: status skipped contradicts its graph frame')
    stage[11] = 'edited'
    check(driver, out, rows[:pre] + rows[pre + 1:],
          f'lane {lane} ordinal {ordinal} simplify: no preceding pre-opt frame')


if __name__ == '__main__':
    main(*sys.argv[1:])
