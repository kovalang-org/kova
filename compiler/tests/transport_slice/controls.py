"""Require strict transport replay to refuse damaged development captures."""

from pathlib import Path
import struct
import subprocess
import sys


def check(driver, out, release, rows, frames, expected):
    (out / 'graphs.tsv').write_text(''.join('\t'.join(row) for row in rows))
    (out / 'graphs.rows').write_bytes(frames)
    result = subprocess.run([driver, 'strict', out, release], capture_output=True, text=True)
    if result.returncode == 0 or expected not in result.stdout:
        raise SystemExit(f'expected refusal: {expected}\n{result.stdout}{result.stderr}')
    print(f'refused: {expected}')


def change_index(frames, ordinal):
    at = 4  # CGI3 magic
    while at + 20 <= len(frames):
        size, lane, row, kind, part = struct.unpack_from('<IIIII', frames, at)
        end = at + 4 + size
        if (lane, row, kind) == (0, ordinal, 0):
            assert at + 20 + part < end  # mutate the index, not the graph or verifier inputs
            changed = bytearray(frames)
            changed[end - 1] ^= 1
            return changed
        at = end
    raise ValueError(f'no verified graph frame {ordinal}')


def main(driver, dev, release, out):
    dev, out = Path(dev), Path(out)
    out.mkdir()
    (out / 'core-0.ksc').symlink_to((dev / 'core-0.ksc').resolve())
    rows = [line.split('\t') for line in (dev / 'graphs.tsv').read_text().splitlines(keepends=True)]
    frames = (dev / 'graphs.rows').read_bytes()
    # Drop the last, unpaired row so only the tape's final reconciliation can find it.
    at = max(i for i, row in enumerate(rows) if row[:2] == ['graph', '0'] and row[10] == 'pre-opt')
    ordinal = int(rows[at][2])
    assert rows[at][7:10] == ['function', 'ordinary', 'base']
    check(driver, out, release, rows[:at] + rows[at + 1:], frames,
          f'verified frame {ordinal} has no pre-opt TSV row')
    bad = [row[:] for row in rows]
    bad[at][4] = '00'  # A nonexistent source in the declaration key.
    check(driver, out, release, bad, frames, f'unresolved graph entry join at {ordinal}')
    last_binding = max(i for i, row in enumerate(rows) if row[:2] == ['binding', '0'])
    check(driver, out, release, rows[:last_binding] + rows[last_binding + 1:], frames,
          'unresolved callee join')
    check(driver, out, release, rows, change_index(frames, ordinal), 'pre-opt index differs at byte')


if __name__ == '__main__':
    main(*sys.argv[1:])
