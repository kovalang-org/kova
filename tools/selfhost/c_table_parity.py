#!/usr/bin/env python3
"""Compare the Zig and Kova table consumers using the installed native reader."""
import hashlib
import os
from pathlib import Path
import platform
import shlex
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]


def main(scratch: Path, compiler: Path):
    install = compiler.parent.parent
    system = {'Linux': 'linux', 'Darwin': 'macos'}[platform.system()]
    arch = {'x86_64': 'x86_64', 'aarch64': 'arm64', 'arm64': 'arm64'}[platform.machine()]
    target = f'{system}-{arch}'
    fixture = ROOT / 'compiler/pilots/c_table'
    package = scratch / 'package'
    shutil.copytree(ROOT / 'compiler/src/c_table', package / 'src/c_table',
                    ignore=shutil.ignore_patterns('*.test.kova'))
    shutil.copyfile(install / 'include/kova_cread.h', package / 'c.h')
    shutil.copyfile(ROOT / 'compiler/kova.toml', package / 'kova.toml')
    # Only the table module is needed, not the formatter and its front end.
    manifest = package / 'kova.toml'
    lines = manifest.read_text().splitlines()
    manifest.write_text('\n'.join('public = ["c_table"]' if line.startswith('public = ') else line
                                  for line in lines) + '\n')
    command = package / 'cmd/table_parity'
    command.mkdir(parents=True)
    shutil.copyfile(fixture / 'main.kova', command / 'main.kova')
    shutil.copytree(fixture / 'input', scratch / 'input')
    env = dict(os.environ, LC_ALL='C', SOURCE_DATE_EPOCH='1', KOVA_CACHE='0')
    env['CC'] = env.get('CC', 'cc') + ' ' + shlex.quote(f'-L{install / "lib"}')

    def run(*argv):
        subprocess.run(argv, cwd=scratch, env=env, check=True)

    run(compiler, 'build', '--release', f'--out-dir={scratch}', package)
    for name in ('c', 'missing'):
        run(install / 'bin/c-table-fixture', target, f'input/{name}.h', f'zig-{name}.wire')
        run(scratch / 'table_parity', target, f'input/{name}.h', f'kova-{name}.wire')
        zig = (scratch / f'zig-{name}.wire').read_bytes()
        kova = (scratch / f'kova-{name}.wire').read_bytes()
        if zig != kova:
            offset = next((i for i, (a, b) in enumerate(zip(zig, kova)) if a != b), min(len(zig), len(kova)))
            raise SystemExit(f'{target} {name}: first wire difference at byte {offset} ({len(zig)} vs {len(kova)} bytes)')
        print(f'{target} {name}: {len(zig)} bytes, SHA256 {hashlib.sha256(zig).hexdigest()}', flush=True)
    if (scratch / 'zig-target-check').read_bytes() != (scratch / 'kova-target-check').read_bytes():
        raise SystemExit(f'{target}: target check text differs')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else ROOT / 'zig-out/bin/kova')
