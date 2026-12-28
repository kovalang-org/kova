"""Measure the triggering edit through the complete list on the stdio pipe."""
import os
from pathlib import Path
from shlex import quote
import sys
from tempfile import TemporaryDirectory
from time import monotonic, sleep

from client import editor
from sessions import MAIN, Session, write
from typing_speed import package


def measure(kova, size):
    files = package(size)
    files[MAIN] = '''struct Point {
    value: u8,
}

fn main() u8 {
    let p: Point = Point{ value: score() }
    return p.value
}
'''
    with TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        for name, text in files.items():
            write(root / name, text)
        started = root / 'started'
        worker = root / 'worker'
        worker.write_text(f'#!/bin/sh\n: > {quote(str(started))}\nexec {quote(str(kova))} "$@"\n')
        worker.chmod(0o700)
        os.environ['KOVA_INTERNAL_LSP_WORKER'] = str(worker)
        with editor(kova, root, True) as c:
            session = Session(c, kova, files)
            session.open(MAIN)
            c.pump(120, lambda: MAIN in c.shown)
            times = []
            for busy in (False, True):
                if busy:
                    # Wait for the worker, not an estimate of the debounce interval.
                    started.unlink()
                    session.edit(MAIN, files[MAIN])
                    deadline = monotonic() + 120
                    while not started.exists():
                        assert monotonic() < deadline
                        sleep(.0002)
                start = monotonic()
                session.edit(MAIN, files[MAIN].replace('p.value', 'p.'))
                req = c.request('textDocument/completion', textDocument=session.doc(MAIN),
                                position=dict(line=6, character=13))
                c.pump(120, lambda: req in c.answers)
                times.append((monotonic() - start) * 1000)
                result = c.answers[req]['result']
                assert result and [item['label'] for item in result['items']] == ['value'], result
            print(sum(text.count('\n') for text in files.values()), 'lines, idle %.1f ms, busy %.1f ms' % tuple(times), flush=True)


if __name__ == '__main__':
    for size in (1900, 32000, 60000, 535000):
        measure(Path(sys.argv[1]).resolve(), size)
