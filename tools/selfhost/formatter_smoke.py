"""Check a standalone formatter against the formatting rules in design/tooling.md."""

import argparse
from pathlib import Path
import subprocess
import tempfile

from compare import Report, Skip
import frontend

# Input and canonical spelling. Layout ignores leading whitespace. Empty blocks
# close inline; every statement in a nonempty block gets its own line. Formatting
# precedes name resolution and package checks, including the check on import c.
VECTORS = (
    (b'fn main() {}\n', b'fn main() {}\n'),
    (b'  fn  main() { }\n', b'fn main() {}\n'),
    (b'fn main( {\n', None),
    (b'fn main() {', None),
    (b'fn main() { missing() }\n', b'fn main() {\n    missing()\n}\n'),
    (b'import c\n\nfn main() { c::foo() }\n', b'import c\n\nfn main() {\n    c::foo()\n}\n'),
)
SMOKE = tuple(source for source, _ in VECTORS)
# Reject a malformed parameter list and a truncated body before printing.
SYNTAX = {
    b'fn main( {\n': b'''input.kova:1:10: error[syntax]: expected a name after `(` or `,`, found `{`
    fn main( {
             ^

1 error
''',
    b'fn main() {': b'''input.kova:1:1: error[syntax]: this function has no closing `}`
    fn main() {
    ^
  fix: add `}` after its last statement

1 error
''',
}


def expected():
    rows = {}
    for i, (source, canonical) in enumerate(VECTORS):
        if canonical is None:
            rows[i, 'original'] = {'exit': 1, 'source': source, 'diagnostics': SYNTAX[source]}
            rows[i, 'untidy'] = Skip('original rejected by parser/formatter')
            rows[i, 'second pass'] = Skip('no successful untidy formatting')
        else:
            for variant in ('original', 'untidy', 'second pass'):
                rows[i, variant] = {'exit': 0, 'source': canonical, 'diagnostics': b''}
    return rows


def check(actual):
    report = Report('front-end')
    wanted = expected()
    for key in sorted(wanted.keys() | actual.keys()):
        i, variant = key
        report.compare(f'{i + 1} ({variant})', wanted.get(key), actual.get(key))
    return report.finish() and (report.compared, report.skipped) == (14, 4)


def run(source, *, cwd, program):
    return subprocess.run([program, source], cwd=cwd, input=b'', capture_output=True, timeout=300)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--formatter', required=True, type=Path)
    parser.add_argument('--scratch', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(dir=args.scratch) as workspace:
        actual = frontend.observe(run, Path(workspace), SMOKE, args.formatter.resolve(strict=True))
        return int(not check(actual))


if __name__ == '__main__':
    raise SystemExit(main())
