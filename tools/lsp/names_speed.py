"""Time requests and errors in two open tabs, with file watching negotiated."""
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from time import monotonic

from client import editor
from sessions import LIB, MAIN, Session, program, write
from typing_speed import package


def measure(kova, lines):
    files = package(lines)
    files[MAIN] = program('score')
    files[LIB] = 'pub fn score() u8 {\n    let x: u8 = 1\n    return x\n}\n'
    with TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        for name, text in files.items():
            write(root / name, text)
        with editor(kova, root, True) as c:
            s = Session(c, kova, files)
            s.open(MAIN)
            s.open(LIB)
            c.pump(90, lambda: LIB in c.shown and MAIN in c.shown)
            times = {}

            def error(label):
                start = monotonic()
                s.edit(MAIN, program('score').replace('fn pick', 'fn picks'))
                c.pump(90, lambda: bool(c.shown[MAIN]))
                times[label] = c.publications[-1][0] - start
                s.edit(MAIN, program('score'))
                c.pump(90, lambda: not c.shown[MAIN])

            def ask(name):
                line, col = (5, 22) if name == MAIN else (2, 11)
                return c.request('textDocument/hover', textDocument=s.doc(name),
                                 position=dict(line=line, character=col))

            def hover(label, *tabs):
                start = monotonic()
                ids = [ask(name) for name in tabs]
                c.pump(90, lambda: all(i in c.answers for i in ids))
                times[label] = monotonic() - start
                for i in ids:
                    assert c.answers.pop(i)['result']['contents']['value'] == 'u8'

            error('error before')
            c.notify('textDocument/didSave', textDocument=s.doc(MAIN))
            hover('behind save', MAIN)
            hover('same', MAIN)
            hover('switch', LIB)
            hover('back', MAIN)
            hover('split', LIB, MAIN)
            hover('reverse split', MAIN, LIB)
            error('error after')
            print(sum(v.count('\n') for v in files.values()), 'lines:',
                  ', '.join(f'{key} {value*1000:.2f} ms' for key, value in times.items()), flush=True)


if __name__ == '__main__':
    for size in (1900, 32000, 535000):
        measure(Path(sys.argv[1]).resolve(), size)
