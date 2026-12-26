"""A fresh page in each installed browser."""

from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
import browser

built = Path(sys.argv[1])
files = {f'/{file.relative_to(built)}': file.read_bytes() for file in built.rglob('*') if file.is_file()}
script = Path(__file__).with_name('page.mjs').read_text()
found = {name: path for name in browser.BROWSERS if (path := browser.find(name))}
if not found:
    sys.exit('no browser')
for name, path in found.items():
    said = browser.run(path, name, files, script, 120)
    if said != 'ok':
        sys.exit(f'{name}: {said}')
