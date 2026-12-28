"""Measure a warm edit and errors shown while typing a correct function name."""

import argparse
from pathlib import Path
from tempfile import TemporaryDirectory
from time import monotonic

from client import editor
from sessions import HEADER, LIB, MAIN, MANIFEST, Session, function, program, write


def package(lines):
    files = {MAIN: program('initial'), LIB: function('score'), 'kova.toml': MANIFEST, 'c.h': HEADER}
    # Keep the edited file small. Grow the number of modules and bodies,
    # not the text that has to travel through the editor on each keystroke.
    body = ''.join(f'    if x == {i} {{\n        return {i + 1}\n    }}\n' for i in range(8))
    unit = 'pub fn step_%d(x: u8) u8 {\n' + body + '    return x\n}\n'
    remaining = lines - sum(text.count('\n') for text in files.values())
    while remaining > 0:
        count = min(32, max(1, round(remaining / (unit.count('\n') + 1))))
        text = '\n'.join(unit % i for i in range(count))
        files[f'src/group_{len(files)}/steps.kova'] = text
        remaining -= text.count('\n')
    return files


def measure(kova, lines):
    files = package(lines)
    with TemporaryDirectory(prefix='typing-') as tmp:
        root = Path(tmp).resolve()
        for name, text in files.items():
            write(root / name, text)
        for header in (False, True):
            with editor(kova, root, True) as client:
                s = Session(client, kova, files)
                if header:
                    s.open('c.h')
                s.open(MAIN)
                exercise(s, sum(text.count('\n') for text in files.values()), header)
            s.unchanged()


def exercise(s, lines, header):
    client = s.client

    def error(word):
        return any(d[4] == 'unknown-function' and f'`{word}`' in d[5] for d in client.shown.get(MAIN, []))

    def clear():
        s.edit(MAIN, program('score'))
        client.pump(90, lambda: not client.shown[MAIN])

    client.pump(90, lambda: error('initial'))
    clear()
    label = f'{lines} lines, c.h {"open" if header else "closed"}'
    for burst in (False, True):
        for same in (False, True):
            # Break the call, or rename its declaration on another line.
            # During a burst keep editing that line before the final key.
            before = program('score')
            token = 'score()' if same else 'fn pick'
            if burst:
                for length in range(1, 41):
                    s.edit(MAIN, before.replace(token, ' ' * length + token))
                    client.pump(.03)
                before = s.opened[MAIN]
            typo = before.replace(token, 'scores()' if same else 'fn picks')
            sent = monotonic()
            s.edit(MAIN, typo)
            client.pump(90, lambda: error('scores' if same else 'pick'))
            elapsed = (client.publications[-1][0] - sent) * 1000
            print(f'{label}, burst={burst}, same={same}: {elapsed:.1f} ms', flush=True)
            clear()

    # Keep typing in the callee after breaking a call in an unchanged tab.
    s.open(LIB)
    client.pump(90, lambda: LIB in client.shown)
    start = monotonic()
    for length in range(1, 41):
        s.edit(LIB, function('score' + 's' * length))
        client.pump(.03)
    seen = next((t for t, name, ds in client.publications if t >= start and name == MAIN and ds), None)
    print(f'{label}, during typing: {round((seen - start) * 1000) if seen else "not seen"} ms')
    s.close(LIB)
    client.pump(90, lambda: not client.shown[MAIN])

    rows = []
    for pause in (0, 30, 100, 300):
        start = len(client.publications)
        for length in range(1, 5):
            s.edit(MAIN, program('score'[:length]))
            client.pump(pause / 1000)
        s.edit(MAIN, program('score'))
        client.pump(.55)
        flashed = {d[5] for _, name, ds in client.publications[start:] if name == MAIN
                   for d in ds if d[4] == 'unknown-function'}
        rows.append(f'{pause} ms: {len(flashed)}/4')
    print(f'{label}, partial words shown: ' + ', '.join(rows))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', type=Path)
    args = parser.parse_args()
    for size in (1900, 32000, 535000):
        measure(args.kova.resolve(), size)
