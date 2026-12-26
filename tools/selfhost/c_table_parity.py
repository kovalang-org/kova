#!/usr/bin/env python3
"""Check the interpreted C table and include receipt against independent wire bytes."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
import cread  # noqa: E402
from dev_compiler import KOVA  # noqa: E402
from target_cases import host_target  # noqa: E402

FIXTURE = ROOT / 'tools/selfhost/c_table'
VECTORS = FIXTURE / 'linux-x86_64'  # the receipts and target check, the same on every target
WIRE_SHA256 = {
    'c': 'd8586966da710ef96c95ef38eba17bc373ccdbd2d74c1a0ffb011057079713a2',
    'missing': '1821216dd43d23d491c74e4cd38940587e00b45ebd8296f0c6e5d0dfce140a96',
}
ARM_SHA256 = {
    ('linux-arm64', 'c'): '797c16a263f681a829a7ce470bf0c0eb48f03254077bc450050939ced29d6d02',
    ('linux-arm64', 'missing'): '22253fb92936dc201ffd723a97d5297f45f5fea97d8b2c0c472d8e8921b7e6d3',
    ('macos-arm64', 'c'): '030ee6cb86ff70cd949de37f3c96dcb7d4bf6ac31595bbbe8f488afc2ec277a5',
    ('macos-arm64', 'missing'): '8f1b972d70b59c42739b50c179060dce961c00a07883d6e71b4e5ab613a13173',
}
# The reader names its own machine's target, not one it reads for from elsewhere (musl on Linux).
TRIPLES = {'linux-x86_64': b'x86_64-linux-gnu', 'linux-arm64': b'aarch64-linux-gnu',
           'macos-arm64': b'aarch64-macos.15.0-none'}


def vector(scratch, name, profile, target='linux-x86_64'):
    """Bind only host-dependent fields in the archived receipt, never in the pilot output."""
    table = bytes.fromhex((VECTORS / f'{name}.table.hex').read_text())
    receipt = bytearray.fromhex((VECTORS / f'{name}.receipt.hex').read_text())
    if hashlib.sha256(table + receipt).hexdigest() != WIRE_SHA256[name]:
        raise SystemExit(f'{name}: archived wire changed')
    if target != 'linux-x86_64':
        table = bytes.fromhex((FIXTURE / target / f'{name}.table.hex').read_text())
        if hashlib.sha256(table).hexdigest() != ARM_SHA256[target, name]:
            raise SystemExit(f'{target} {name}: archived table changed')
    if name == 'c':
        for offset, path in ((127, 'c.h'), (270, 'includes/included.h'), (359, 'local.h')):
            st = (scratch / 'input' / path).stat()
            receipt[offset:offset + 8] = st.st_ino.to_bytes(8, 'little')
            receipt[offset + 16:offset + 28] = st.st_mtime_ns.to_bytes(12, 'little', signed=True)
            receipt[offset + 28:offset + 40] = st.st_ctime_ns.to_bytes(12, 'little', signed=True)
    # PROFILE has the target prefix, two native strings, zero includes and no trace.
    triple = TRIPLES[target]
    head = receipt[:4] + len(triple).to_bytes(4, 'little') + triple + b'\x01'
    if not profile.startswith(head) or not profile.endswith(bytes(5)):
        raise SystemExit('wrong native C reader profile')
    receipt[:71] = profile[:-5]
    return table + receipt


def compare(target, name, expected, actual, guard, text):
    if expected != actual:
        offset = next((i for i, (a, b) in enumerate(zip(expected, actual)) if a != b), min(len(expected), len(actual)))
        raise SystemExit(f'{target} {name}: first wire difference at byte {offset} ({len(expected)} vs {len(actual)} bytes)')
    if guard != text:
        raise SystemExit(f'{target} {name}: target check text differs')


def main(scratch: Path, compiler: Path):
    target = host_target()
    package = scratch / 'package'
    shutil.copytree(ROOT / 'src/c_table', package / 'src/c_table',
                    ignore=shutil.ignore_patterns('*.test.kova'))
    include = library = cread.verified(ROOT, target)
    (package / 'src/host').mkdir()
    shutil.copyfile(include / 'kova_cread.h', package / 'src/host/kova_cread.h')
    (package / 'c.h').write_text('#include "src/c_table/reader.h"\n')
    # The fixture links only the reader, independently of other compiler modules.
    (package / 'kova.toml').write_text('name = "kova_compiler"\nversion = "0.1.0"\n'
                                      'public = ["c_table"]\n\n[c]\nlibs = ["kova_cread"]\n'
                                      'sources = ["src/c_table/reader.c"]\n')
    command = package / 'cmd/table_parity'
    command.mkdir(parents=True)
    shutil.copyfile(FIXTURE / 'main.kova', command / 'main.kova')
    shutil.copytree(FIXTURE / 'input', scratch / 'input')
    env = dict(os.environ, LC_ALL='C', SOURCE_DATE_EPOCH='1', KOVA_CACHE='0')
    env['CC'] = cread.driver(env, library)

    def run(*argv):
        subprocess.run(argv, cwd=scratch, env=env, check=True)

    run(os.environ.get('CC', 'cc'), '-I', include, FIXTURE / 'profile.c', library / 'libkova_cread.a',
        '-lm', '-o', 'profile')
    profile = subprocess.check_output(['./profile', target], cwd=scratch, env=env)
    run(compiler, 'build', '--release', f'--out-dir={scratch}', package)
    for name in WIRE_SHA256:
        path = f'input/{name}.h'
        expected = vector(scratch, name, profile, target)
        guard = (VECTORS / 'target-check.txt').read_bytes()
        text = scratch / 'kova-target-check'
        text.unlink(missing_ok=True)
        run(scratch / 'table_parity', target, path, f'kova-{name}.wire')
        actual = (scratch / f'kova-{name}.wire').read_bytes()
        compare(target, name, expected, actual, guard, text.read_bytes())
        print(f'{target} {name}: {len(actual)} bytes, SHA256 {hashlib.sha256(actual).hexdigest()}', flush=True)
    print(f'c-table-parity: {target}: {len(WIRE_SHA256)} tables, 0 different; target check matched', flush=True)


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else KOVA)
