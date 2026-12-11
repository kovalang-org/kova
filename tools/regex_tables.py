#!/usr/bin/env python3
"""Writes lib/std/regex/tables.kova, the Unicode tables of `std::regex`: the general categories,
the scripts, the code points each adds under case folding, the case-folding orbits and the
printable characters, all from the Unicode Character Database of the version below, the one Go's
`unicode` package has at the Go release `std::regex`'s parser is translated from. The file is
never edited by hand (`.gitattributes` marks it generated): change this script and rerun it.

    python3 tools/regex_tables.py              # fetches the UCD files and checks their SHA-256
    python3 tools/regex_tables.py --ucd DIR    # reads them from DIR instead
    python3 tools/regex_tables.py --check      # compares with the file in the tree, writes nothing

What each table holds, as Go's `unicode` package defines it:
- A category is the code points UnicodeData.txt gives it; `Cn` is every code point it doesn't
  list; a one-letter category is the union of its two-letter ones, and `LC` is `Lu`, `Ll`, `Lt`.
- A script is the code points Scripts.txt gives it.
- Case folding is CaseFolding.txt's simple folding (statuses C and S): an orbit is the code points
  that fold to one, and `simple_fold(r)` is the next larger code point of `r`'s orbit, wrapping.
- A table's fold is the code points outside it whose orbit meets it; Go keeps one for every
  category but `LC` and for every script, where it isn't empty, and a table without one isn't
  folded. `std::regex` folds as Go does.
- Printable is the letters, marks, numbers, punctuation and symbols, and U+0020.
Names are kept in the form the parser looks them up in (its `canonical_name`), so a script's name
with `_` in it, `Old_Italic`, is found as Unicode spells it.
"""

import argparse
import hashlib
import sys
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / 'lib/std/regex/tables.kova'
VERSION = '15.0.0'
URL = f'https://www.unicode.org/Public/{VERSION}/ucd/'
FILES = {
    'UnicodeData.txt': '806e9aed65037197f1ec85e12be6e8cd870fc5608b4de0fffd990f689f376a73',
    'Scripts.txt': 'cca85d830f46aece2e7c1459ef1249993dca8f2e46d51e869255be140d7ea4b0',
    'CaseFolding.txt': 'cdd49e55eae3bbf1f0a3f6580c974a0263cb86a6a08daa10fbf705b4808a56f7',
    'PropertyValueAliases.txt': '13a7666843abea5c6b7eb8c057c57ab9bb2ba96cfc936e204224dd67d71cafad',
}
MAX_RUNE = 0x10FFFF


def fetch(directory):
    for name, digest in FILES.items():
        path = directory / name
        if not path.exists():
            with urllib.request.urlopen(URL + name) as response:
                path.write_bytes(response.read())
        got = hashlib.sha256(path.read_bytes()).hexdigest()
        if got != digest:
            sys.exit(f'{path}: SHA-256 {got}, want {digest} (Unicode {VERSION})')


def lines(path):
    for line in path.read_text(encoding='utf-8').splitlines():
        line = line.split('#', 1)[0].strip()
        if line:
            yield [field.strip() for field in line.split(';')]


def to_ranges(points):
    """Sorted code points as merged (lo, hi) ranges."""
    out = []
    for c in sorted(points):
        if out and out[-1][1] + 1 == c:
            out[-1][1] = c
        else:
            out.append([c, c])
    return [tuple(r) for r in out]


def canonical_name(name):
    """The parser's `canonical_name`: no `_`, `-` or space, the first letter upper and the rest lower."""
    out = []
    first = True
    for c in name:
        if c in '_- ':
            continue
        if first:
            out.append(c.upper() if 'a' <= c <= 'z' else c)
            first = False
        else:
            out.append(c.lower() if 'A' <= c <= 'Z' else c)
    return ''.join(out)


def load(ucd):
    category = {}
    start = None
    for fields in lines(ucd / 'UnicodeData.txt'):
        code, name, gc = int(fields[0], 16), fields[1], fields[2]
        if name.endswith(', First>'):
            start = code
            continue
        if name.endswith(', Last>'):
            for c in range(start, code + 1):
                category[c] = gc
            continue
        category[code] = gc
    categories = {}
    for c in range(MAX_RUNE + 1):
        categories.setdefault(category.get(c, 'Cn'), set()).add(c)
    for major in 'CLMNPSZ':
        categories[major] = set().union(*(v for k, v in categories.items() if len(k) == 2 and k[0] == major))
    categories['LC'] = categories['Lu'] | categories['Ll'] | categories['Lt']

    scripts = {}
    for fields in lines(ucd / 'Scripts.txt'):
        lo, _, hi = fields[0].partition('..')
        scripts.setdefault(fields[1], set()).update(range(int(lo, 16), int(hi or lo, 16) + 1))

    folds_to = {}
    for fields in lines(ucd / 'CaseFolding.txt'):
        if fields[1] in ('C', 'S'):
            folds_to[int(fields[0], 16)] = int(fields[2], 16)
    orbits = {}
    for c, target in folds_to.items():
        orbits.setdefault(target, {target}).add(c)
    orbit_of = {}
    for members in orbits.values():
        for c in members:
            orbit_of[c] = sorted(members)
    simple_fold = []
    for c in sorted(orbit_of):
        members = orbit_of[c]
        larger = [m for m in members if m > c]
        simple_fold.append((c, larger[0] if larger else members[0]))

    def fold(points):
        return {m for c in points if c in orbit_of for m in orbit_of[c]} - points

    fold_categories = {k: fold(v) for k, v in categories.items() if k != 'LC'}
    fold_scripts = {k: fold(v) for k, v in scripts.items()}

    aliases = {}
    for fields in lines(ucd / 'PropertyValueAliases.txt'):
        if fields[0] == 'gc':
            for alias in fields[2:]:
                aliases[alias] = fields[1]

    printable = set().union(*(categories[k] for k in 'LMNPS')) | {0x20}
    return {
        'categories': {k: to_ranges(v) for k, v in categories.items()},
        'scripts': {k: to_ranges(v) for k, v in scripts.items()},
        'fold_categories': {k: to_ranges(v) for k, v in fold_categories.items() if v},
        'fold_scripts': {k: to_ranges(v) for k, v in fold_scripts.items() if v},
        'aliases': aliases,
        'simple_fold': simple_fold,
        'print': to_ranges(printable),
    }


HEAD = f"""\
// Unicode {VERSION} tables for `std::regex`, generated from the Unicode Character Database.
// Don't edit: change the generator and rerun it. The tables are strings of words of three
// bytes, least significant first, read by `table_word`: a string literal costs a build next to
// nothing, where an array literal of the same words is a value for it to check and lower. Each
// table is a run of `RANGES`' words, pairs of the first and last code point of a range,
// ascending and apart.
//
// The data is Unicode's, under the Unicode License v3:
//
// Copyright © 1991-2026 Unicode, Inc.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of data files
// and any associated documentation (the "Data Files") or software and any associated
// documentation (the "Software") to deal in the Data Files or Software without restriction,
// including without limitation the rights to use, copy, modify, merge, publish, distribute,
// and/or sell copies of the Data Files or Software, and to permit persons to whom the Data
// Files or Software are furnished to do so, provided that either (a) this copyright and
// permission notice appear with all copies of the Data Files or Software, or (b) this
// copyright and permission notice appear in associated Documentation.
//
// THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
// PARTICULAR PURPOSE AND NONINFRINGEMENT OF THIRD PARTY RIGHTS.
//
// IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE BE LIABLE FOR ANY
// CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES, OR ANY DAMAGES WHATSOEVER
// RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE
// OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE
// DATA FILES OR SOFTWARE.
//
// Except as contained in this notice, the name of a copyright holder shall not be used in
// advertising or otherwise to promote the sale, use or other dealings in these Data Files or
// Software without prior written authorization of the copyright holder.
"""


def render(t):
    ranges = []
    spans = {}

    def place(key, rs):
        start = len(ranges) * 2
        ranges.extend(rs)
        spans[key] = (start, len(ranges) * 2)

    for name in sorted(t['categories']):
        place(('category', name), t['categories'][name])
    for name in sorted(t['scripts']):
        place(('script', name), t['scripts'][name])
    for name in sorted(t['fold_categories']):
        place(('fold_category', name), t['fold_categories'][name])
    for name in sorted(t['fold_scripts']):
        place(('fold_script', name), t['fold_scripts'][name])
    place(('print',), t['print'])
    # The parser's own: `\p{Any}`, and `\p{ASCII}` and what it adds under case folding.
    place(('any',), [(0, MAX_RUNE)])
    place(('ascii',), [(0, 0x7F)])
    place(('ascii_fold',), [(0x17F, 0x17F), (0x212A, 0x212A)])

    # The names the parser looks up, canonical: categories, then scripts, then the categories'
    # long names and aliases, the order Go looks them up in.
    named = {}

    def name(canonical, kind, table):
        if canonical in named:
            return
        fold_kind = 'fold_category' if kind == 'category' else 'fold_script'
        fold = spans.get((fold_kind, table)) if not (kind == 'category' and table == 'LC') else None
        named[canonical] = (spans[(kind, table)], fold or (0, 0))

    for table in sorted(t['categories']):
        name(canonical_name(table), 'category', table)
    for table in sorted(t['scripts']):
        name(canonical_name(table), 'script', table)
    for alias in sorted(t['aliases']):
        name(canonical_name(alias), 'category', t['aliases'][alias])

    fold = t['simple_fold']
    out = [HEAD, '\n']
    out.append('// The smallest and largest code points that case folding changes.\n')
    out.append(f'const MIN_FOLD: u32 = 0x{fold[0][0]:X}\n')
    out.append(f'const MAX_FOLD: u32 = 0x{fold[-1][0]:X}\n\n')
    s, e = spans[('print',)]
    out.append('// The printable characters: letters, marks, numbers, punctuation, symbols and U+0020.\n')
    out.append(f'const PRINT: Table = Table{{ start: {s}, end: {e} }}\n\n')
    for key, doc in (('any', 'Every code point.'), ('ascii', 'ASCII.'),
                     ('ascii_fold', 'What ASCII adds under case folding: U+017F (ſ) and the Kelvin sign.')):
        s, e = spans[(key,)]
        out.append(f'// {doc}\nconst {key.upper()}: Table = Table{{ start: {s}, end: {e} }}\n\n')
    keys = sorted(named)
    out.append('// A category or a script by its canonical name, and the code points it adds under case\n')
    out.append('// folding (an empty fold: none, and it isn\'t folded).\n')
    out.append('fn unicode_table_named(canonical: String) ?NamedTable {\n')
    out.append('    let i: usize\n')
    out.append('    match canonical {\n')
    for i, key in enumerate(keys):
        out.append(f'        "{key}" => i = {i}\n')
    out.append('        _ => return null\n')
    out.append('    }\n')
    out.append('    return NamedTable{\n')
    out.append('        table: Table{ start: table_word(NAMED, 4 * i), end: table_word(NAMED, 4 * i + 1) },\n')
    out.append('        fold: Table{ start: table_word(NAMED, 4 * i + 2), end: table_word(NAMED, 4 * i + 3) },\n')
    out.append('    }\n')
    out.append('}\n\n')
    out.append('// The word `i` of the table `blob`.\n')
    out.append('fn table_word(blob: []u8, i: usize) u32 {\n')
    out.append('    let at: usize = 3 *% i\n')
    out.append('    return u32(blob[at]) | (u32(blob[at +% 1]) << 8) | (u32(blob[at +% 2]) << 16)\n')
    out.append('}\n\n')
    out.append('// The tables `unicode_table_named` gives, four bounds in `RANGES` each: the table\'s start\n')
    out.append('// and end, then its fold\'s.\n')
    out.append(f'const NAMED: String = {blob(w for key in keys for pair in named[key] for w in pair)}\n\n')
    out.append('// Every code point case folding changes, each followed by the next larger one of its\n')
    out.append('// orbit, or the smallest where it is the largest: `simple_fold`\'s answers, ascending.\n')
    out.append(f'const SIMPLE_FOLD: String = {blob(w for pair in fold for w in pair)}\n\n')
    out.append(f'const RANGES: String = {blob(w for r in ranges for w in r)}\n')
    return ''.join(out)


def blob(words):
    """A string literal of `words`, three bytes each (a code point takes 21 bits), least
    significant first: printable ASCII as itself but for `"`, `\\` and `$`, zero as `\\0`, any
    other byte as `\\xNN`, a quarter less text for a build to read than `\\xNN` for every byte."""
    out = ['"']
    for b in b''.join(w.to_bytes(3, 'little') for w in words):
        if b == 0:
            out.append('\\0')
        elif 0x20 <= b < 0x7F and b not in b'"\\$':
            out.append(chr(b))
        else:
            out.append(f'\\x{b:02X}')
    out.append('"')
    return ''.join(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--ucd', type=Path, help='a directory holding the UCD files (else they are fetched)')
    parser.add_argument('--check', action='store_true', help='compare with the file in the tree, write nothing')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as scratch:
        ucd = args.ucd or Path(scratch)
        fetch(ucd)
        text = render(load(ucd))
    if args.check:
        if OUT.read_text(encoding='utf-8') != text:
            sys.exit(f'{OUT.relative_to(ROOT)} is stale: run python3 tools/regex_tables.py')
        return
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(text, encoding='utf-8')


if __name__ == '__main__':
    main()
