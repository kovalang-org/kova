"""Build a matching, self-contained compiler Worker for a static playground."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from stage import HERE, ROOT, stage


def build(kova, out):
    out = out.resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as directory:
        work = Path(directory)
        root = stage(work)
        kit = work / 'kit'
        kit.mkdir()
        subprocess.run([kova, '--internal-browser-std', kit], check=True)
        subprocess.run([kova, 'build', '--release', '--target=browser-wasm', '--internal-wasm-maximum-pages=2048',
                        '--internal-wasm-compact',
                        f'--out-dir={kit}', root], check=True)
        (kit / 'app.d.ts').unlink()
        inputs = Path(kova).resolve().parent / 'kova-runtime/std.inputs'
        # Read the same installation that supplied the prefix, not a possibly newer checkout.
        manifest = json.loads((kit / 'std.json').read_bytes())
        library = inputs.parent / 'snapshot/lib/std'
        texts = [(library / path).read_bytes().decode() for path in manifest['paths'] if path.endswith('.kova')]
        docs = json.dumps(texts, ensure_ascii=False).encode()
        manifest['docs'] = {'name': 'std.docs.json', 'sha256': hashlib.sha256(docs).hexdigest()}
        (kit / 'std.json').write_text(json.dumps(manifest, separators=(',', ':')))
        pin = {'build': inputs.read_bytes()[:32].hex(),
               'sha256': hashlib.sha256((kit / 'std.json').read_bytes()).hexdigest(),
               'wasm': hashlib.sha256((kit / 'app.wasm').read_bytes()).hexdigest(),
               'size': sum(p.stat().st_size for p in kit.iterdir() if p.name != 'app.js')}
        (kit / 'std.docs.json').write_bytes(docs)
        (kit / 'kit.mjs').write_text('export const pin = ' + json.dumps(pin) + ';\n')
        for name in ('tasks.mjs', 'trace.mjs'):
            shutil.copyfile(ROOT / 'lib/runtime/os/browser' / name, kit / name)
        for name in ('compiler.js', 'std.mjs'):
            shutil.copyfile(HERE / name, kit / name)
        kit.rename(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path, help='new output directory')
    args = parser.parse_args()
    if args.directory.exists():
        parser.error('choose a new directory for the kit')
    kova = os.environ.get('KOVA') or subprocess.check_output(
        [sys.executable, '-B', ROOT / 'tools/dev_compiler.py'], text=True, cwd=ROOT).strip()
    build(kova, args.directory)


if __name__ == '__main__':
    main()
