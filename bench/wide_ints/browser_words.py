"""Run the native wide-word fixtures in Node, Chrome and Firefox without a command line."""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CASES = ROOT / 'tests/cases/native'
sys.path.insert(0, str(ROOT / 'tools'))
import browser
import runtime_browser


def programs():
    for case in ('wide_bounds', 'wide_shifts', 'wide_faults'):
        folder = CASES / case
        for section in (folder / 'expected.txt').read_text().split('\nrun: ')[1:]:
            command, stream, output, status = section.strip().splitlines()
            name, *args = command.split()
            # Keep the operator's line and column; only the entry point changes.
            source = (folder / name).read_text().replace('fn main(', 'fn exercise(')
            source += f'\nfn main(io: std::Io) !std::IoError {{\n    try exercise({json.dumps([name, *args])}, io)\n}}\n'
            assert (stream, status) in [('stdout:', 'exit: 0'), ('stderr:', 'exit: 134')]
            yield name, source, output.removeprefix('| '), status == 'exit: 0'
    for folder in sorted(CASES.glob('wide_words_*')):
        source = (folder / 'words.test.kova').read_text().replace('import std::testing', '')
        source = re.sub(r'test ".*" \{', 'fn main() {', source)
        source = re.sub(r'testing::expect\((.*)\)', r'if !(\1) { panic("wrong word digest") }', source)
        yield 'words.kova', source, '', True


def check(kova, work):
    expected = {}
    for i, (name, source, output, ok) in enumerate(programs()):
        path = work / name
        path.write_text(source)
        for mode, flags in [('dev', []), ('release', ['--release'])]:
            out = work / f'{i}-{mode}'
            subprocess.run([kova, 'build', '--target=browser-wasm', *flags, f'--out-dir={out}', path],
                           check=True, stdout=subprocess.DEVNULL)
            file = (out / 'app.wasm').rename(out.with_suffix('.wasm'))
            expected[file] = output, ok
    for engine in ('node', *browser.BROWSERS):
        if engine == 'node':
            results = [runtime_browser.in_node('node', file, 120) for file in expected]
        else:
            results = runtime_browser.in_browser(engine, browser.find(engine), list(expected), 600)
        for file, (said, passed) in zip(expected, results, strict=True):
            output, ok = expected[file]
            if passed != ok or (said.strip() != output if ok else output not in said.splitlines()):
                raise SystemExit(f'{engine} {file.name}: expected {output!r}, got {said!r}')
        print(f'{engine}: {len(results)} programs passed', flush=True)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as root:
        check(sys.argv[1], Path(root))
