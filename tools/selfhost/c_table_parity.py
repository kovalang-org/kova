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
from target_cases import host_target  # noqa: E402

FIXTURE = ROOT / 'compiler/pilots/c_table'
VECTORS = FIXTURE / 'linux-x86_64'
WIRE_SHA256 = {
    'c': 'd8586966da710ef96c95ef38eba17bc373ccdbd2d74c1a0ffb011057079713a2',
    'missing': '1821216dd43d23d491c74e4cd38940587e00b45ebd8296f0c6e5d0dfce140a96',
}


def vector(scratch, name, profile):
    """Bind only host-dependent fields in the archived receipt, never in the pilot output."""
    table = bytes.fromhex((VECTORS / f'{name}.table.hex').read_text())
    receipt = bytearray.fromhex((VECTORS / f'{name}.receipt.hex').read_text())
    if hashlib.sha256(table + receipt).hexdigest() != WIRE_SHA256[name]:
        raise SystemExit(f'{name}: archived wire changed')
    if name == 'c':
        for offset, path in ((127, 'c.h'), (270, 'includes/included.h'), (359, 'local.h')):
            st = (scratch / 'input' / path).stat()
            receipt[offset:offset + 8] = st.st_ino.to_bytes(8, 'little')
            receipt[offset + 16:offset + 28] = st.st_mtime_ns.to_bytes(12, 'little', signed=True)
            receipt[offset + 28:offset + 40] = st.st_ctime_ns.to_bytes(12, 'little', signed=True)
    # PROFILE has the same target prefix, two native strings, zero includes and no trace.
    if not profile.startswith(receipt[:25]) or not profile.endswith(bytes(5)):
        raise SystemExit('wrong native C reader profile')
    receipt[25:71] = profile[25:-5]
    return table + receipt


def compare(target, name, expected, actual, guard, text):
    if expected != actual:
        offset = next((i for i, (a, b) in enumerate(zip(expected, actual)) if a != b), min(len(expected), len(actual)))
        raise SystemExit(f'{target} {name}: first wire difference at byte {offset} ({len(expected)} vs {len(actual)} bytes)')
    if guard != text:
        raise SystemExit(f'{target} {name}: target check text differs')


def main(scratch: Path, compiler: Path):
    install = compiler.parent.parent
    target = host_target()
    package = scratch / 'package'
    shutil.copytree(ROOT / 'compiler/src/c_table', package / 'src/c_table',
                    ignore=shutil.ignore_patterns('*.test.kova'))
    include, library = cread.reader_dirs(ROOT, target, install)
    shutil.copyfile(include / 'kova_cread.h', package / 'c.h')
    # The fixture links only the reader, independently of other compiler modules.
    (package / 'kova.toml').write_text('name = "kova_selfhost"\nversion = "0.1.0"\n'
                                      'public = ["c_table"]\n\n[c]\nlibs = ["kova_cread"]\n')
    command = package / 'cmd/table_parity'
    command.mkdir(parents=True)
    shutil.copyfile(FIXTURE / 'main.kova', command / 'main.kova')
    shutil.copytree(FIXTURE / 'input', scratch / 'input')
    env = dict(os.environ, LC_ALL='C', SOURCE_DATE_EPOCH='1', KOVA_CACHE='0')
    env['CC'] = cread.driver(target, env, library)

    def run(*argv):
        subprocess.run(argv, cwd=scratch, env=env, check=True)

    if target == 'linux-x86_64':
        run(os.environ.get('CC', 'cc'), '-I', include, FIXTURE / 'profile.c', library / 'libkova_cread.a', '-o', 'profile')
        profile = subprocess.check_output(['./profile'], cwd=scratch, env=env)
    run(compiler, 'build', '--release', f'--out-dir={scratch}', package)
    for name in WIRE_SHA256:
        path = f'input/{name}.h'
        if target == 'linux-x86_64':
            expected = vector(scratch, name, profile)
            guard = (VECTORS / 'target-check.txt').read_bytes()
        else:
            run(install / 'bin/c-table-fixture', target, path, f'zig-{name}.wire')
            expected = (scratch / f'zig-{name}.wire').read_bytes()
            guard = (scratch / 'zig-target-check').read_bytes()
        text = scratch / 'kova-target-check'
        text.unlink(missing_ok=True)
        run(scratch / 'table_parity', target, path, f'kova-{name}.wire')
        actual = (scratch / f'kova-{name}.wire').read_bytes()
        compare(target, name, expected, actual, guard, text.read_bytes())
        print(f'{target} {name}: {len(actual)} bytes, SHA256 {hashlib.sha256(actual).hexdigest()}', flush=True)
    print(f'c-table-parity: {target}: {len(WIRE_SHA256)} tables, 0 different; target check matched', flush=True)


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else ROOT / 'zig-out/bin/kova')
