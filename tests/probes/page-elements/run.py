"""Runs the program in DIR in each browser of this machine, and compares what it said with EXPECTED."""

import difflib
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
import browser

built, expected = map(Path, sys.argv[1:])
files = {f'/{file.relative_to(built)}': file.read_bytes() for file in built.rglob('*') if file.is_file()}
script = Path(__file__).with_name('page.mjs').read_text()
found = {name: path for name in browser.BROWSERS if (path := browser.find(name))}
wrong = not found
for name, path in found.items():
    said = browser.run(path, name, files, script, 120)
    if said != expected.read_text():
        wrong = True
        print(f'in {name}:')
        print(''.join(difflib.unified_diff(expected.read_text().splitlines(True), said.splitlines(True), n=1)))
sys.exit(wrong)
