#!/usr/bin/env python3
"""Writes the test data of `std::regex`'s matching cases, each a Kova file of constants the
case's tests read:

- tests/cases/regex/regex_conformance/src/data.kova: Go's `regexp/testdata` at the Go release
  `std::regex` is translated from: `re2-search.txt` (RE2's search tests, BSD-3-Clause, The Go
  Authors and RE2's) and Glenn Fowler's POSIX tests `basic.dat`, `nullsubexpr.dat` and
  `repetition.dat` (AT&T's licence, kept in the file). Fetched and SHA-256 checked.
- tests/cases/regex/regex_conformance/src/go_records.kova: what Go's own `regexp` answers for
  a corpus of patterns and texts, by `regex_go_diff.go` beside this script, run with the Go of
  that release.
- tests/cases/regex/regex_conformance/src/rust_records.kova: what Rust's `regex` answers for the syntax
  where `std::regex` chose otherwise than Go and Rust has the feature, `\\s` as Unicode's
  White_Space and verbose mode, by `regex_rust_kept/` beside this script (cargo, offline, its
  lock file pinning the crate).

Each file's text is held in a raw literal over lines, `r\"\"\"`, so its bytes need no escapes. Three
changes keep the files' meaning and make them fit one: a control character inside a quoted
string of `re2-search.txt` is written as Go's `\\xNN`, which its reader unquotes; the one line
of `basic.dat` that holds control characters has them written so too, with the flag `$` that
has the reader unquote its fields; and trailing whitespace is dropped, which no reader keeps.

    python3 tools/regex_testdata.py              # fetches Go's files, runs Go and cargo
    python3 tools/regex_testdata.py --go-src DIR # reads Go's regexp/testdata from DIR
    python3 tools/regex_testdata.py --check      # compares with the files in the tree
"""

import argparse
import hashlib
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GO_RELEASE = 'go1.26.10'
URL = f'https://raw.githubusercontent.com/golang/go/{GO_RELEASE}/src/regexp/'
FILES = {
    'testdata/re2-search.txt': 'b6876d87b65a31a3d909f58f7100d9f7b501dfd4c79c3e6a73c50868de434c9d',
    'testdata/basic.dat': '4fafe8de5fc2462cedbb9af53314fb4bb1d5418142970ed0ace69210b18fe4a4',
    'testdata/nullsubexpr.dat': 'b3efa203749c79e51e4e9cb8cfd378bb8139bcdefc49d97f71e80218db2fc39b',
    'testdata/repetition.dat': 'd0cd1f1e7774d01138002ee80262f3cb5fe7ef44d1c7f5c538d3953b409a5eca',
    'find_test.go': '73bdf198896f25aaa2300898ace638ae52b8e5658808115068335e5575ac7615',
    'all_test.go': '3448ea6eadf660d367a73fb19df6ed981ff197f3253d17264aad514a24738165',
}
GO_DATA = ROOT / 'tests/cases/regex/regex_conformance/src/data.kova'
GO_DIFF = ROOT / 'tests/cases/regex/regex_conformance/src/go_records.kova'
RUST_KEPT = ROOT / 'tests/cases/regex/regex_conformance/src/rust_records.kova'

FOWLER_NOTICE = """\
// Glenn Fowler's regex(3) tests, AT&T Research, as Go keeps them (edited there for RE2's and
// Go's leftmost-first submatches). Their licence, from testregex.c:
//
// The following license covers testregex.c and all associated test data.
//
// Permission is hereby granted, free of charge, to any person obtaining a
// copy of THIS SOFTWARE FILE (the "Software"), to deal in the Software
// without restriction, including without limitation the rights to use,
// copy, modify, merge, publish, distribute, and/or sell copies of the
// Software, and to permit persons to whom the Software is furnished to do
// so, subject to the following disclaimer:
//
// THIS SOFTWARE IS PROVIDED BY AT&T ``AS IS'' AND ANY EXPRESS OR IMPLIED
// WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF
// MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED.
// IN NO EVENT SHALL AT&T BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
"""


def fetch(directory):
    for name, digest in FILES.items():
        path = directory / name
        if not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            with urllib.request.urlopen(URL + name) as response:
                path.write_bytes(response.read())
        got = hashlib.sha256(path.read_bytes()).hexdigest()
        if got != digest:
            sys.exit(f'{path}: SHA-256 {got}, want {digest}')


def control_escaped(text):
    return ''.join(f'\\x{ord(c):02x}' if ord(c) < 0x20 and c not in '\t\n' else c for c in text)


def re2_search(text):
    lines = []
    for line in text.split('\n'):
        if line.startswith('"'):
            line = control_escaped(line)
        lines.append(line)
    return '\n'.join(lines)


def fowler(text):
    lines = []
    for line in text.split('\n'):
        line = line.rstrip()
        if any(ord(c) < 0x20 and c != '\t' for c in line):
            flag, rest = line.split('\t', 1)
            line = flag + '$\t' + control_escaped(rest)
        lines.append(line)
    return '\n'.join(lines)


def raw(name, text):
    """A constant holding `text`, a raw literal over lines, as the formatter writes it."""
    assert '"""' not in text and '\r' not in text
    assert all(ord(c) >= 0x20 or c in '\t\n' for c in text), name
    lines = [('    ' + line if line else '') for line in text.rstrip('\n').split('\n')]
    body = '\n'.join(lines)
    return f'const {name}: String = r"""\n{body}\n    """\n'


def go_data(go):
    out = [
        '// Go\'s `regexp/testdata` at ' + GO_RELEASE + ', written by tools/regex_testdata.py: never edit',
        '// it by hand.',
        '//',
        '// re2-search.txt: Copyright 2009 The Go Authors and The RE2 Authors, BSD-3-Clause.',
        FOWLER_NOTICE.rstrip('\n'),
        '',
        raw('RE2_SEARCH', re2_search((go / 'testdata/re2-search.txt').read_text())),
    ]
    for name in ('basic', 'nullsubexpr', 'repetition'):
        out.append(raw(name.upper(), fowler((go / f'testdata/{name}.dat').read_text())))
    return '\n'.join(out)


def go_diff(go, scratch):
    version = subprocess.run(['go', 'env', 'GOVERSION'], capture_output=True, text=True, check=True).stdout
    if version.split('-')[0].strip() != GO_RELEASE:
        sys.exit(f'needs {GO_RELEASE}, has {version.strip()}')
    records = subprocess.run(
        ['go', 'run', str(ROOT / 'tools/regex_go_diff.go'), str(go)],
        capture_output=True, text=True, check=True, cwd=scratch).stdout
    return ("// What Go " + GO_RELEASE + "'s `regexp` answers: written by tools/regex_testdata.py with\n"
            '// tools/regex_go_diff.go, never edited by hand.\n\n' + raw('GO_RECORDS', records))


def rust_kept(scratch):
    out = subprocess.run(
        ['cargo', 'run', '--offline', '--quiet', '--release', '--manifest-path',
         str(ROOT / 'tools/regex_rust_kept/Cargo.toml'), '--target-dir', str(scratch / 'target')],
        capture_output=True, text=True, check=True).stdout
    return ('// What Rust\'s `regex` answers for the syntax `std::regex` reads otherwise than Go: written\n'
            '// by tools/regex_testdata.py from tools/regex_rust_kept/, never edited by hand.\n\n'
            + raw('RUST_RECORDS', out))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--go-src', type=Path, help="Go's src/regexp directory at the release")
    parser.add_argument('--check', action='store_true', help='compare, write nothing')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='regex-testdata-', dir='/var/tmp') as tmp:
        scratch = Path(tmp)
        go = args.go_src or scratch / 'go'
        fetch(go)
        want = {GO_DATA: go_data(go), GO_DIFF: go_diff(go, scratch), RUST_KEPT: rust_kept(scratch)}
    stale = []
    for path, text in want.items():
        if args.check:
            if not path.exists() or path.read_text() != text:
                stale.append(str(path.relative_to(ROOT)))
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
    if stale:
        sys.exit('stale: ' + ', '.join(stale) + '; rerun python3 tools/regex_testdata.py')


if __name__ == '__main__':
    main()
