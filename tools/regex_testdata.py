#!/usr/bin/env python3
"""Writes the test data of `std::regex`'s matching cases, each a Kova file of constants the
case's tests read:

- tests/cases/regex/regex_conformance/src/data.kova: Go's `regexp/testdata` at the Go release
  `std::regex` is translated from: `re2-search.txt` (RE2's search tests, BSD-3-Clause, The Go
  Authors and RE2's) and Glenn Fowler's POSIX tests `basic.dat`, `nullsubexpr.dat` and
  `repetition.dat` (AT&T's licence, kept in the file). Fetched and SHA-256 checked.
- tests/cases/regex/regex_conformance_go_N/: what Go's own `regexp` answers for a corpus of
  patterns and texts, by `regex_go_diff.go` beside this script, run with the Go of that release,
  in parts that each fit a case's CPU cap when the runtime is sanitized (`go_records.kova`).
  The parts' test file is the first part's, and their `check.test.kova` regex_conformance's,
  copied.
- tests/cases/regex/regex_conformance/src/rust_records.kova: what Rust's `regex` answers for the syntax
  where `std::regex` chose otherwise than Go and Rust has the feature, `\\s` as Unicode's
  White_Space, verbose mode, `\\w` and `\\b` by Unicode's word characters and `(?-u)`, by
  `regex_rust_kept/` beside this script (cargo, offline, its lock file pinning the crate).
- tests/cases/regex/regex_exhaustive_N/: RE2's exhaustive tests, `re2-exhaustive.txt.bz2` of the
  same `regexp/testdata` (64 MB expanded), in parts that each fit a case's CPU cap when the
  runtime is sanitized. RE2 writes each pattern in four forms, as it is and anchored at its start,
  its end and both, and a part keeps the pattern once, with an FNV-1a hash of the results its four
  forms record over the block's texts in the modes a program can ask for (the whole text and the
  leftmost match, leftmost-first, with their groups); `--exhaustive-lines PATTERN` prints what the
  file records for a pattern a part says disagrees. The parts' test file is the first part's,
  copied.

Each file's text is held in a raw literal over lines, `r\"\"\"`, so its bytes need no escapes. Three
changes keep the files' meaning and make them fit one: a control character inside a quoted
string of `re2-search.txt` is written as Go's `\\xNN`, which its reader unquotes; the one line
of `basic.dat` that holds control characters has them written so too, with the flag `$` that
has the reader unquote its fields; and trailing whitespace is dropped, which no reader keeps.

    python3 tools/regex_testdata.py              # fetches Go's files, runs Go and cargo
    python3 tools/regex_testdata.py --go-src DIR # reads Go's regexp/testdata from DIR
    python3 tools/regex_testdata.py --check      # compares with the files in the tree
    python3 tools/regex_testdata.py --exhaustive-lines '^(?:a+)$'
"""

import argparse
import bz2
import hashlib
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import kova_comments  # noqa: E402
import pinned  # noqa: E402
import unicode_tables  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
GO_RELEASE = 'go1.26.10'
URL = f'https://raw.githubusercontent.com/golang/go/{GO_RELEASE}/src/regexp/'
FILES = {
    'testdata/re2-search.txt': 'b6876d87b65a31a3d909f58f7100d9f7b501dfd4c79c3e6a73c50868de434c9d',
    'testdata/basic.dat': '4fafe8de5fc2462cedbb9af53314fb4bb1d5418142970ed0ace69210b18fe4a4',
    'testdata/nullsubexpr.dat': 'b3efa203749c79e51e4e9cb8cfd378bb8139bcdefc49d97f71e80218db2fc39b',
    'testdata/repetition.dat': 'd0cd1f1e7774d01138002ee80262f3cb5fe7ef44d1c7f5c538d3953b409a5eca',
    'testdata/re2-exhaustive.txt.bz2': 'f1253bff45157cd2a71d7729e11a19ad8ae15efdc0af00fe0939289e6e1a4ec8',
    'find_test.go': '73bdf198896f25aaa2300898ace638ae52b8e5658808115068335e5575ac7615',
    'all_test.go': '3448ea6eadf660d367a73fb19df6ed981ff197f3253d17264aad514a24738165',
}
GO_DATA = ROOT / 'tests/cases/regex/regex_conformance/src/data.kova'
CONFORMANCE = ROOT / 'tests/cases/regex/regex_conformance'
RUST_KEPT = CONFORMANCE / 'src/rust_records.kova'
GO_DIFF_PARTS = 2
EXHAUSTIVE = ROOT / 'tests/cases/regex'
EXHAUSTIVE_PARTS = 8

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
            pinned.fetch(URL + name, digest, path)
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


def go_unquote(q):
    """The text of Go's double-quoted string `q`, for the escapes RE2's files hold."""
    out, i = [], 1
    while i < len(q) - 1:
        c = q[i]
        if c != '\\':
            out.append(c)
            i += 1
            continue
        e = q[i + 1]
        i += 2
        if e == 'x':
            out.append(chr(int(q[i:i + 2], 16)))
            i += 2
        else:
            out.append({'a': '\a', 'b': '\b', 'f': '\f', 'n': '\n', 'r': '\r', 't': '\t', 'v': '\v'}.get(e, e))
    return ''.join(out)


def fnv(text):
    h = 0xCBF29CE484222325
    for b in text.encode('utf-8', 'surrogateescape'):
        h = ((h ^ b) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


# The escapes std::regex reads by Unicode's word characters and RE2 by ASCII's: a pattern with one
# isn't compared on a text with a character past ASCII. (RE2's `\B` also sees every byte position,
# inside a UTF-8 sequence too, where Go and std::regex see only those between characters.)
WORD_ESCAPES = ('\\b', '\\B', '\\w', '\\W')

# The anchors RE2's tester puts around each pattern of a block; and around each of the four forms
# it writes a pattern in, the anchors of a form.
ANCHORS = [('', ''), ('^(?:', ')$'), ('^(?:', ')'), ('(?:', ')$')]


def exhaustive_blocks(text):
    """The blocks of re2-exhaustive.txt: for each, its texts (quoted lines), and each pattern with
    the results of its texts, one line each."""
    blocks, mode = [], None
    for line in text.split('\n'):
        if line == 'strings':
            blocks.append({'texts': [], 'patterns': []})
            mode = 's'
        elif line == 'regexps':
            mode = 'r'
        elif line.startswith('"'):
            if mode == 's':
                blocks[-1]['texts'].append(line)
            else:
                blocks[-1]['patterns'].append([line, []])
        elif mode == 'r' and line and line[0] in '-0123456789':
            blocks[-1]['patterns'][-1][1].append(line)
    return blocks


def exhaustive_core(pattern, block_anchors):
    """The pattern inside the block's anchors, or None."""
    pre, suf = block_anchors
    inner = pattern[1:-1]
    if not (inner.startswith(pre) and inner.endswith(suf)) or len(inner) < len(pre) + len(suf):
        return None
    return inner[len(pre):len(inner) - len(suf)]


def exhaustive_block(block):
    """A block as a part keeps it: its anchors, its texts and each pattern's core with the hash of
    its four forms' results over the texts, as the case's test writes them."""
    pats = block['patterns']
    assert len(pats) % 4 == 0
    for anchors in ANCHORS:
        cores = []
        for k in range(0, len(pats), 4):
            core = exhaustive_core(pats[k][0], anchors)
            if core is None or [p[0] for p in pats[k:k + 4]] != [
                    '"' + anchors[0] + a + core + b + anchors[1] + '"' for a, b in ANCHORS]:
                break
            cores.append(core)
        else:
            break
    else:
        sys.exit('re2-exhaustive.txt: a block whose patterns are not RE2\'s four forms')
    texts = [go_unquote(t) for t in block['texts']]
    lines = [f'b "{anchors[0]}" "{anchors[1]}"'] + ['s ' + control_escaped(t) for t in block['texts']]
    for k, core in enumerate(cores):
        have = []
        for pattern, results in pats[4 * k:4 * k + 4]:
            plain = go_unquote(pattern)
            if '\\C' in plain:
                have.append('refused\n')
                continue
            if '\\s' in plain or '\\S' in plain:
                # std::regex's `\s` is Unicode's White_Space, RE2's five ASCII characters.
                have.append('kept\n')
                continue
            assert len(results) == len(texts), pattern
            for t, result in zip(texts, results):
                if any(ord(c) >= 0x80 for c in t) and any(e in plain for e in WORD_ESCAPES):
                    have.append('skip\n')
                else:
                    have.append(';'.join(result.split(';')[:2]) + '\n')
        lines.append(f'c "{core}" {fnv("".join(have)):016x}')
    return lines, len(cores) * 4, sum(len(texts) + 20 for _ in cores)


def split(items, cost, n):
    """`items` in order, in `n` parts of about the same `cost`."""
    total = sum(cost(item) for item in items)
    parts, so_far = [[]], 0
    for item in items:
        if so_far >= total * len(parts) / n and len(parts) < n:
            parts.append([])
        parts[-1].append(item)
        so_far += cost(item)
    return parts


def exhaustive(go):
    """The parts of re2-exhaustive.txt, each case's `data.kova` by its path, split by blocks so
    each part's cost (texts searched, and patterns made) is about the same."""
    text = bz2.decompress((go / 'testdata/re2-exhaustive.txt.bz2').read_bytes()).decode('utf-8')
    blocks = [exhaustive_block(b) for b in exhaustive_blocks(text)]
    parts = split(blocks, lambda block: block[2], EXHAUSTIVE_PARTS)
    test = (EXHAUSTIVE / 'regex_exhaustive_1/src/exhaustive.test.kova').read_text()
    out = {}
    for n, part in enumerate(parts, 1):
        case = EXHAUSTIVE / f'regex_exhaustive_{n}'
        body = '\n'.join(line for lines, _, _ in part for line in lines)
        out[case / 'src/data.kova'] = (
            f'// Part {n} of {len(parts)} of re2-exhaustive.txt, Go\'s `regexp/testdata` at {GO_RELEASE}: written by\n'
            '// tools/regex_testdata.py, never edited by hand. Copyright 2009 The Go Authors and The RE2\n'
            '// Authors, BSD-3-Clause.\n\n'
            f'const PATTERNS: usize = {sum(n for _, n, _ in part)}\n\n' + raw('EXHAUSTIVE', body))
        out[case / 'src/exhaustive.test.kova'] = test
        out[case / 'kova.toml'] = f'name = "regex_exhaustive_{n}"\nversion = "0.1.0"\n'
        out[case / 'internals.txt'] = 'std::regex\n'
    return out


def exhaustive_lines(go, wanted):
    """Prints what RE2 recorded for the pattern `wanted`, as a part's failure names it."""
    text = bz2.decompress((go / 'testdata/re2-exhaustive.txt.bz2').read_bytes()).decode('utf-8')
    for block in exhaustive_blocks(text):
        for pattern, results in block['patterns']:
            if wanted in (pattern, pattern[1:-1], go_unquote(pattern)):
                print(pattern)
                for t, r in zip(block['texts'], results):
                    print(f'  {t}\t{r}')


def go_diff(go, scratch):
    version = subprocess.run(['go', 'env', 'GOVERSION'], capture_output=True, text=True, check=True).stdout
    if version.split('-')[0].strip() != GO_RELEASE:
        sys.exit(f'needs {GO_RELEASE}, has {version.strip()}')
    records = subprocess.run(
        ['go', 'run', str(ROOT / 'tools/regex_go_diff.go'), str(go)],
        capture_output=True, text=True, check=True, cwd=scratch).stdout
    return go_parts(records)


def ascii_quoted_code_points(q):
    """The code points past ASCII of Go's `strconv.QuoteToASCII` string `q`, which writes each
    as `\\uXXXX` or `\\UXXXXXXXX`."""
    out, i = set(), 1
    while i < len(q) - 1:
        if q[i] != '\\':
            i += 1
            continue
        n = {'u': 4, 'U': 8, 'x': 2}.get(q[i + 1], 0)
        if q[i + 1] in 'uU':
            out.add(int(q[i + 2:i + 2 + n], 16))
        i += 2 + n
    return out


def go_parts(records):
    """Go's records in parts, each case's files by their paths, split at patterns so each part
    checks about as many texts; a part's `TEXTS` is how many it checks (a pattern Go refuses has
    none). A text is left out where it holds a code point whose category, script or simple case
    folding Go's Unicode (15.0.0) and std's give otherwise: the two engines are right to differ
    there."""
    changed = set(unicode_tables.changed_since('15.0.0'))
    patterns = []
    dropped = 0
    for line in records.rstrip('\n').split('\n'):
        if line.startswith('p'):
            patterns.append([])
        elif ascii_quoted_code_points(line.split('\t', 1)[0][2:]) & changed:
            dropped += 1
            continue
        patterns[-1].append(line)
    print(f'{dropped} texts left out: their code points read otherwise in Unicode 15.0.0 and {unicode_tables.VERSION}',
          file=sys.stderr)
    parts = split(patterns, len, GO_DIFF_PARTS)
    test = (CONFORMANCE.parent / 'regex_conformance_go_1/src/go.test.kova').read_text()
    check = (CONFORMANCE / 'src/check.test.kova').read_text()
    out = {}
    for n, part in enumerate(parts, 1):
        case = CONFORMANCE.parent / f'regex_conformance_go_{n}'
        texts = sum(len(lines) - 1 for lines in part)
        out[case / 'src/go_records.kova'] = (
            f"// Part {n} of {len(parts)} of what Go {GO_RELEASE}'s `regexp` answers: written by\n"
            '// tools/regex_testdata.py with tools/regex_go_diff.go, never edited by hand.\n\n'
            f'const TEXTS: usize = {texts}\n\n'
            + raw('GO_RECORDS', '\n'.join(line for lines in part for line in lines)))
        out[case / 'src/go.test.kova'] = test
        out[case / 'src/check.test.kova'] = check
        out[case / 'kova.toml'] = f'name = "regex_conformance_go_{n}"\nversion = "0.1.0"\n'
        out[case / 'internals.txt'] = 'std::regex\n'
    return out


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
    parser.add_argument('--exhaustive-lines', metavar='PATTERN',
                        help="print what re2-exhaustive.txt records for PATTERN, write nothing")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='regex-testdata-', dir='/var/tmp') as tmp:
        scratch = Path(tmp)
        go = args.go_src or scratch / 'go'
        fetch(go)
        if args.exhaustive_lines is not None:
            exhaustive_lines(go, args.exhaustive_lines)
            return
        want = {GO_DATA: go_data(go), RUST_KEPT: rust_kept(scratch), **go_diff(go, scratch),
                **exhaustive(go)}
    stale = []
    for path, text in want.items():
        if path.suffix == ".kova" and not path.name.endswith(".test.kova"):
            text = kova_comments.fill(text)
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
