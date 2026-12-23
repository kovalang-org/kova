#!/usr/bin/env python3
"""Writes every Unicode table of `std`, all from the Unicode Character Database of one version,
`VERSION`: lib/std/unicode/tables.kova, what `std::unicode` reads a code point's properties and
case mappings from, and lib/std/regex/tables.kova, the categories, scripts, case-folding orbits
and printable characters `std::regex`'s classes are made of; and lib/runtime/core/unicode_tables.h,
each code point's record for grapheme clusters and terminal columns, which the C runtime reads for
interpolation's widths and `std::unicode` reads through it for `graphemes`, `width` and
`truncate`, so the two count alike. Each module keeps its own, so a build that imports one reads
none of the other's. The files are never edited by hand
(`.gitattributes` marks them generated): change this script and rerun it.

    python3 tools/unicode_tables.py              # fetches the UCD files and checks their SHA-256
    python3 tools/unicode_tables.py --ucd DIR    # reads them from DIR instead
    python3 tools/unicode_tables.py --check      # compares with the file in the tree, writes nothing
    python3 tools/unicode_tables.py --changed-since 15.0.0   # what std::regex reads otherwise there

Fetched files are kept in `$XDG_CACHE_HOME/kova/ucd/VERSION/` (else `~/.cache/kova/ucd/…`), and
each is checked against the SHA-256 pinned below, taken from the final release: the files' headers
name the version with no draft suffix, and the release's ReadMe.txt says its files are final.

To update Unicode, pin the same files from the new final release under its version in `PINS`,
then set `VERSION` here and in `lib/std/unicode/unicode.kova`. Keep the older pins used by the
reference oracles. If UAX #29 changes, update both `lib/runtime/core/graphemes.h` and the
reference segmenter in `tools/unicode_testdata.py`, which checks the published break tests.
Run both generators, then run them again with `--check` and run the Unicode and regex
conformance cases. Run `--changed-since 15.0.0` to check
which code points the Go regex reference reads differently. Review the previous version's
mentions in tests, design and notices; refresh the public API and documentation snapshots.

For `std::unicode`:
- A code point's record: its General_Category, and whether it is White_Space (PropList.txt),
  Uppercase, Lowercase, Cased, Case_Ignorable (DerivedCoreProperties.txt), and a word character:
  Alphabetic, a mark, Nd, Pc or Join_Control (UTS #18's `\\w`). Records are read through a table of
  three levels, the code point's high bits choosing a block of the middle level, its middle bits a
  block of the low level, its low bits the record's number; the levels' sizes are the smallest of
  every split this script tries.
- `lower` and `upper` are UnicodeData.txt's simple mappings, replaced by SpecialCasing.txt's
  unconditional ones; `case_fold` is CaseFolding.txt's statuses C and F. Each is a list of runs: code
  points in a run map by one offset, every one of them or every second. An index limits each
  search to the runs intersecting a block of code points, or skips it if the block has none.

For grapheme clusters and widths (the runtime's): Grapheme_Cluster_Break
(auxiliary/GraphemeBreakProperty.txt), Indic_Conjunct_Break (DerivedCoreProperties.txt),
Extended_Pictographic (emoji/emoji-data.txt), and a code point's columns: 2 for East Asian Wide or
Fullwidth (EastAsianWidth.txt) or Emoji_Presentation, 0 for Cc, Cf, Mn, Me or Variation_Selector,
else 1; in a table of three levels as a code point's record above.

For `std::regex`, as Go's `unicode` package defines them:
- A category is the code points UnicodeData.txt gives it; `Cn` is every code point it doesn't
  list; a one-letter category is the union of its two-letter ones, and `LC` is `Lu`, `Ll`, `Lt`.
- A script is the code points Scripts.txt gives it.
- Simple case folding is CaseFolding.txt's statuses C and S: an orbit is the code points that fold
  to one, and `simple_fold(r)` is the next larger code point of `r`'s orbit, wrapping: each
  code point's step to its next in a table of three levels, as a code point's record above. A
  range's folding passes over the table's blocks where folding changes nothing.
- A table's fold is the code points outside it whose orbit meets it; Go keeps one for every
  category but `LC` and for every script, where it isn't empty, and a table without one isn't
  folded.
- A table's bounds are steps from one to the next, in as few bytes of seven bits as each takes.
  The word characters, which most patterns that read a table read, are also kept as words of four
  bytes to copy whole, and those below U+10000 as a bit each, in blocks of 64 kept once.
- Printable is the letters, marks, numbers, punctuation and symbols, and U+0020.
Names are kept in the form the parser looks them up in (its `canonical_name`), so a script's name
with `_` in it, `Old_Italic`, is found as Unicode spells it.
"""

import argparse
import hashlib
import os
import sys
import urllib.request
from bisect import bisect_left
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UNICODE_OUT = ROOT / 'lib/std/unicode/tables.kova'
REGEX_OUT = ROOT / 'lib/std/regex/tables.kova'
RUNTIME_OUT = ROOT / 'lib/runtime/core/unicode_tables.h'
VERSION = '18.0.0'
# Each version's files by name and SHA-256. `VERSION`'s are what the tables are made of; 15.0.0's
# (Go 1.26's, which std::regex's differential runs) are read only by `--changed-since`, 16.0.0's
# (Python 3.14's `unicodedata`) only by tools/unicode_testdata.py.
PINS = {
    '18.0.0': {
        'ReadMe.txt': 'b0ea442f29dee90584aacd3665a6e1ce87ffc917a4d31f34e1916d2d6f7f9205',
        'UnicodeData.txt': '0736451de439ae7baf1425136617da495e09ee5afbe6e394374db7009ea08950',
        'Scripts.txt': '0071fd81b6aeae25f6e8bce8efec3066a6476a91b49bdb2f52dc76e817862a6a',
        'CaseFolding.txt': 'a004797658a457bec4dc11683e39f69249ea3b595b752dbea6721c4c9f587b0d',
        'SpecialCasing.txt': '8538dea57c184f1ef3783885ea79677b10f6efa06423717157e63712f14d1ad2',
        'PropList.txt': 'f438f532e8737bb8a2702126cdf9c4af5e357c58c7acf9d9eb2fc7c1a1d955d6',
        'DerivedCoreProperties.txt': '09c928886a178fcafd93c29e4bd59073a058e5a100b716d425cb563ab50f68c9',
        'PropertyValueAliases.txt': '06c4c8eaf7b0bf34abe73b113da1215bd784ac254d4c223600b90267caa4bbbd',
        'EastAsianWidth.txt': 'a0cf29eacd00cfcaec4381c6b7c281685f18dbb4e7ff82b4076ccb342ca839aa',
        'auxiliary/GraphemeBreakProperty.txt': '0839dcb79e4ac639ecd538b1abf7c9d22e3f9dd265b7e182d33627aa4d75b45a',
        'auxiliary/GraphemeBreakTest.txt': 'b0cf047ee94485bbdc846de2b902f5f8a815f6b674f9d04223cddadd91c9df31',
        'emoji/emoji-data.txt': '80d00f8e616a0ef27fd6b8de3b758c06383b5d917e2977709578e68baf733bf1',
    },
    '15.0.0': {
        'UnicodeData.txt': '806e9aed65037197f1ec85e12be6e8cd870fc5608b4de0fffd990f689f376a73',
        'Scripts.txt': 'cca85d830f46aece2e7c1459ef1249993dca8f2e46d51e869255be140d7ea4b0',
        'CaseFolding.txt': 'cdd49e55eae3bbf1f0a3f6580c974a0263cb86a6a08daa10fbf705b4808a56f7',
    },
    '16.0.0': {
        'UnicodeData.txt': 'ff58e5823bd095166564a006e47d111130813dcf8bf234ef79fa51a870edb48f',
        'SpecialCasing.txt': '8d5de354eef79f2395a54c9c7dcebbaf3d30fc962d0f85611ea97aa973a0c451',
        'CaseFolding.txt': '6f1f9c588eb4a5c718d9e8f93b782685e5c7fec872cf05e8e6878053599e09bb',
    },
}
MAX_RUNE = 0x10FFFF
# The General_Category values in the order of `unicode::Category`'s variants.
CATEGORIES = ['Lu', 'Ll', 'Lt', 'Lm', 'Lo', 'Mn', 'Mc', 'Me', 'Nd', 'Nl', 'No', 'Pc', 'Pd', 'Ps',
              'Pe', 'Pi', 'Pf', 'Po', 'Sm', 'Sc', 'Sk', 'So', 'Zs', 'Zl', 'Zp', 'Cc', 'Cf', 'Cs',
              'Co', 'Cn']
# A record's bits past its category's five, as the constants the file declares.
FLAGS = ['SPACE', 'UPPER', 'LOWER', 'WORD', 'CASED', 'CASE_IGNORABLE']


def cache_dir(version):
    base = os.environ.get('XDG_CACHE_HOME') or str(Path.home() / '.cache')
    return Path(base) / 'kova' / 'ucd' / version


def fetch(version, directory=None):
    """The directory holding `version`'s pinned files, each fetched into it if missing, checked."""
    directory = directory or cache_dir(version)
    directory.mkdir(parents=True, exist_ok=True)
    for name, digest in PINS[version].items():
        path = directory / name
        if not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            with urllib.request.urlopen(f'https://www.unicode.org/Public/{version}/ucd/{name}') as response:
                path.write_bytes(response.read())
        got = hashlib.sha256(path.read_bytes()).hexdigest()
        if got != digest:
            sys.exit(f'{path}: SHA-256 {got}, want {digest} (Unicode {version})')
        text = path.read_text(encoding='utf-8')
        first = text.split('\n', 1)[0]
        stem = Path(name).stem
        if name == 'ReadMe.txt':
            readme = ' '.join(text.split())
            if (f'final data files for version {version} ' not in readme
                    and f'final data files for the Unicode Character Database, for Version {version} ' not in readme):
                sys.exit(f'{path}: not the final release of Unicode {version}')
        elif name.startswith('emoji/'):
            # The emoji header can omit a zero patch version.
            headers = {f'# Version: {v}' for v in (version, version.removesuffix('.0'))}
            if headers.isdisjoint(text.splitlines()):
                sys.exit(f'{path}: not the emoji data of Unicode {version}')
        elif first.startswith('# ') and first != f'# {stem}-{version}.txt':
            sys.exit(f'{path}: header {first!r}, want the final {stem}-{version}.txt')
    return directory


def lines(path):
    for line in path.read_text(encoding='utf-8').splitlines():
        line = line.split('#', 1)[0].strip()
        if line:
            yield [field.strip() for field in line.split(';')]


def code_points(field):
    lo, _, hi = field.partition('..')
    return range(int(lo, 16), int(hi or lo, 16) + 1)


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


def unicode_data(ucd):
    """UnicodeData.txt's rows by code point, a range's First and Last filling the range."""
    rows = {}
    start = None
    for fields in lines(ucd / 'UnicodeData.txt'):
        code, name = int(fields[0], 16), fields[1]
        if name.endswith(', First>'):
            start = code
            continue
        if name.endswith(', Last>'):
            for c in range(start, code + 1):
                rows[c] = fields
            continue
        rows[code] = fields
    return rows


def property_set(path, name):
    return {c for fields in lines(path) if fields[1] == name for c in code_points(fields[0])}


def category_of(rows):
    return [rows[c][2] if c in rows else 'Cn' for c in range(MAX_RUNE + 1)]


def scripts_of(ucd):
    scripts = {}
    for fields in lines(ucd / 'Scripts.txt'):
        scripts.setdefault(fields[1], set()).update(code_points(fields[0]))
    return scripts


def simple_orbits(ucd):
    """Each code point simple case folding changes or reaches, with its orbit, sorted."""
    folds_to = {}
    for fields in lines(ucd / 'CaseFolding.txt'):
        if fields[1] in ('C', 'S'):
            folds_to[int(fields[0], 16)] = int(fields[2], 16)
    orbits = {}
    for c, target in folds_to.items():
        orbits.setdefault(target, {target}).add(c)
    return {c: sorted(members) for members in orbits.values() for c in members}


def records(ucd, category):
    """Each code point's record: its category's index, then the bits of `FLAGS`."""
    derived = ucd / 'DerivedCoreProperties.txt'
    flags = {
        'SPACE': property_set(ucd / 'PropList.txt', 'White_Space'),
        'UPPER': property_set(derived, 'Uppercase'),
        'LOWER': property_set(derived, 'Lowercase'),
        'WORD': word_points(ucd, category),
        'CASED': property_set(derived, 'Cased'),
        'CASE_IGNORABLE': property_set(derived, 'Case_Ignorable'),
    }
    out = []
    for c in range(MAX_RUNE + 1):
        r = CATEGORIES.index(category[c])
        for k, name in enumerate(FLAGS):
            if c in flags[name]:
                r |= 1 << (5 + k)
        out.append(r)
    return out


def three_levels(values, first=CATEGORIES.index('Cn')):
    """`values`, one per code point, as a table of three levels, the smallest of the splits tried:
    (high shift, low shift, the levels' items, each level's item width in bytes, the values).
    `first` is the value numbered 0."""
    distinct = {first: 0}  # value 0 is what a code point past U+10FFFF reads
    ids = [distinct.setdefault(v, len(distinct)) for v in values]
    assert len(distinct) <= 256
    best = None
    for low_shift in range(3, 8):
        low_blocks, low_index = {}, []
        size = 1 << low_shift
        for i in range(0, len(ids), size):
            low_index.append(low_blocks.setdefault(tuple(ids[i:i + size]), len(low_blocks)))
        for high_shift in range(low_shift + 1, low_shift + 9):
            per = 1 << (high_shift - low_shift)
            mid_blocks, top = {}, []
            for i in range(0, len(low_index), per):
                top.append(mid_blocks.setdefault(tuple(low_index[i:i + per]), len(mid_blocks)))
            top_width = 1 if len(mid_blocks) <= 256 else 2
            mid_width = 1 if len(low_blocks) <= 256 else 2
            total = len(top) * top_width + len(mid_blocks) * per * mid_width + len(low_blocks) * size
            if best is None or total < best[0]:
                best = (total, high_shift, low_shift, top, [x for b in mid_blocks for x in b],
                        [x for b in low_blocks for x in b], top_width, mid_width)
    _, high_shift, low_shift, top, mid, low, top_width, mid_width = best
    return high_shift, low_shift, top, mid, low, top_width, mid_width, list(distinct)


def fold_steps(simple_fold):
    """`simple_fold` as each code point's step to its next, modulo 2^24, up to the largest that
    folding changes, in a table of three levels (`three_levels`), step 0 numbered 0."""
    step = [0] * (simple_fold[-1][0] + 1)
    for c, f in simple_fold:
        step[c] = (f - c) % (1 << 24)
    return three_levels(step, first=0)


def full_case(ucd, rows):
    """The full mappings `lower`, `upper` and `case_fold` use: {code point: [code points]}, only
    those that change it."""
    lower = {c: [int(f[13], 16)] for c, f in rows.items() if f[13]}
    upper = {c: [int(f[12], 16)] for c, f in rows.items() if f[12]}
    for fields in lines(ucd / 'SpecialCasing.txt'):
        if len(fields) > 4 and fields[4]:
            continue  # a condition: Final_Sigma is `lower`'s own code; the rest are a locale's
        c = int(fields[0], 16)
        for mapping, field in ((lower, fields[1]), (upper, fields[3])):
            to = [int(x, 16) for x in field.split()]
            if to == [c]:
                mapping.pop(c, None)
            else:
                mapping[c] = to
    fold = {}
    for fields in lines(ucd / 'CaseFolding.txt'):
        if fields[1] in ('C', 'F'):
            fold[int(fields[0], 16)] = [int(x, 16) for x in fields[2].split()]
    return {'LOWER': lower, 'UPPER': upper, 'FOLD': fold}


LOW_BIAS = 0x28

# A case run's third word: bit 23 set, an expansion (bits 0-19 its first word in
# `CASE_EXPANSIONS`, bits 20-21 how many code points); else bit 22 set where only every second
# code point of the run maps, and bits 0-21 the offset plus `DELTA_BIAS`.
EXPANSION = 1 << 23
EVERY_SECOND = 1 << 22
DELTA_BIAS = 1 << 21
CASE_BLOCK_SHIFT = 9
CASE_RUN_BITS = 9


def case_runs(mapping, expansions):
    """`mapping` as runs (first, last, word), adding to `expansions` what maps to several."""
    runs = []
    for c in sorted(mapping):
        to = mapping[c]
        if len(to) > 1:
            assert len(to) <= 3 and len(expansions) < 1 << 20
            runs.append([c, c, EXPANSION | (len(to) << 20) | len(expansions), None])
            expansions.extend(to)
            continue
        delta = to[0] - c
        if runs and runs[-1][3] == delta:
            run = runs[-1]
            step = c - run[1]
            if (run[0] == run[1] and step in (1, 2)) or (run[0] != run[1] and step == run[2]):
                run[1], run[2] = c, step
                continue
        runs.append([c, c, 1, delta])
    out = []
    for first, last, step, delta in runs:
        if delta is None:
            out.append((first, last, step))
        else:
            out.append((first, last, (EVERY_SECOND if step == 2 and first != last else 0) | (delta + DELTA_BIAS)))
    return out


def case_blocks(runs):
    """Each block's first intersecting run and count, packed into two bytes, or 0 if empty."""
    starts, ends, _ = zip(*runs)
    size = 1 << CASE_BLOCK_SHIFT
    blocks = []
    for cp in range(0, ends[-1] + 1, size):
        first = bisect_left(ends, cp)
        stop = bisect_left(starts, cp + size)
        count = stop - first
        if count and (first >= 1 << CASE_RUN_BITS or count >= 1 << (16 - CASE_RUN_BITS)):
            sys.exit(f'Case block U+{cp:04X}: run index {first}, count {count} do not fit in two bytes; '
                     'adjust CASE_BLOCK_SHIFT or CASE_RUN_BITS')
        blocks.append((count << CASE_RUN_BITS) | first if count else 0)
    return width_bytes(blocks, 2)


def word_points(ucd, category):
    """UTS #18's word character (`unicode::is_word`; `\\w` and `\\b` of std::regex): Alphabetic,
    Join_Control, a mark, Nd or Pc. Simple case folding maps it to itself, so a table of it needs no fold."""
    return (property_set(ucd / 'DerivedCoreProperties.txt', 'Alphabetic')
            | property_set(ucd / 'PropList.txt', 'Join_Control')
            | {c for c in range(MAX_RUNE + 1) if category[c][0] == 'M' or category[c] in ('Nd', 'Pc')})


def load(ucd):
    rows = unicode_data(ucd)
    category = category_of(rows)
    categories = {}
    for c in range(MAX_RUNE + 1):
        categories.setdefault(category[c], set()).add(c)
    for major in 'CLMNPSZ':
        categories[major] = set().union(*(v for k, v in categories.items() if len(k) == 2 and k[0] == major))
    categories['LC'] = categories['Lu'] | categories['Ll'] | categories['Lt']
    scripts = scripts_of(ucd)

    orbit_of = simple_orbits(ucd)
    simple_fold = []
    for c in sorted(orbit_of):
        members = orbit_of[c]
        larger = [m for m in members if m > c]
        simple_fold.append((c, larger[0] if larger else members[0]))

    def fold(points):
        return {m for c in points if c in orbit_of for m in orbit_of[c]} - points

    aliases = {}
    for fields in lines(ucd / 'PropertyValueAliases.txt'):
        if fields[0] == 'gc':
            for alias in fields[2:]:
                aliases[alias] = fields[1]

    expansions = []
    case = {name: case_runs(m, expansions) for name, m in full_case(ucd, rows).items()}
    printable = set().union(*(categories[k] for k in 'LMNPS')) | {0x20}
    return {
        'props': three_levels(records(ucd, category)),
        'case': case,
        'expansions': expansions,
        'categories': {k: to_ranges(v) for k, v in categories.items()},
        'scripts': {k: to_ranges(v) for k, v in scripts.items()},
        'fold_categories': {k: to_ranges(f) for k, v in categories.items() if k != 'LC' if (f := fold(v))},
        'fold_scripts': {k: to_ranges(f) for k, v in scripts.items() if (f := fold(v))},
        'aliases': aliases,
        'simple_fold': simple_fold,
        'fold_steps': fold_steps(simple_fold),
        'print': to_ranges(printable),
        'word': to_ranges(word_points(ucd, category)),
        'graphemes': grapheme_table(ucd, category),
    }


def head(intro):
    """A generated file's header: `intro`, then how its tables are read, then the licence."""
    return intro + """\
// Generated from the Unicode Character Database by the one generator of std's Unicode tables,
// at one version for all. Don't edit: change the generator and rerun it. The tables are string
// literals, read a byte or a word of three bytes (least significant first, `table_word`) at a
// time: a string literal costs a build next to nothing, where an array literal of the same words
// is a value for it to check and lower. A program links only the tables the functions it calls
// read.
//
""" + LICENCE


TABLE_WORD = """\
// The word `i` of the table `blob`.
fn table_word(blob: []u8, i: usize) u32 {
    let at: usize = 3 *% i
    return u32(blob[at]) | (u32(blob[at +% 1]) << 8) | (u32(blob[at +% 2]) << 16)
}
"""

LICENCE = """\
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


def read(blob, index, width):
    """Kova that reads the item `index` of `blob`, `width` bytes, least significant first."""
    if width == 1:
        return f'usize({blob}[{index}])'
    return f'usize({blob}[2 * {index}]) | (usize({blob}[2 * {index} + 1]) << 8)'


def render_unicode(t):
    high, low_shift, top, mid, low, top_width, mid_width, values = t['props']
    per = high - low_shift
    out = ['\n// A code point\'s properties: its record holds its General_Category\'s index in the bits\n',
           '// `CATEGORY` covers, in `Category`\'s order, and each bit below where the property holds.\n',
           'const CATEGORY: u32 = 0x1F\n']
    docs = {
        'SPACE': 'White_Space.',
        'UPPER': 'The derived Uppercase property.',
        'LOWER': 'The derived Lowercase property.',
        'WORD': 'A word character: Alphabetic, a mark, Nd, Pc or Join_Control.',
        'CASED': 'Cased, which final sigma reads.',
        'CASE_IGNORABLE': 'Case_Ignorable, which final sigma reads.',
    }
    for k, name in enumerate(FLAGS):
        out.append(f'// {docs[name]}\nconst {name}: u32 = 0x{1 << (5 + k):X}\n')

    # A record's number in `PROPS_LOW` is written plus `LOW_BIAS`, so each is a printable byte
    # and the literal a third of the text a build reads that `\\xNN` would be.
    assert max(low) + LOW_BIAS < ord('\\') and LOW_BIAS > ord('$')
    out.append('\n// The record of `cp`, from a table of three levels: its bits from '
               f'{high} up choose a block of\n// `PROPS_MID`, the next {per} a block of `PROPS_LOW`, '
               f'the last {low_shift} the record\'s number in\n// `PROPS_RECORDS`, plus 0x{LOW_BIAS:X} '
               'to be printable text. Past U+10FFFF, the record of an\n// unassigned code point.\n')
    out.append('fn props_record(cp: u32) u32 {\n')
    out.append('    if cp > 0x10FFFF {\n        return u32(PROPS_RECORDS[0]) | (u32(PROPS_RECORDS[1]) << 8)\n    }\n')
    out.append(f'    let top: usize = {read("PROPS_TOP", f"usize(cp >> {high})", top_width)}\n')
    out.append(f'    let at: usize = (top << {per}) | usize((cp >> {low_shift}) & 0x{(1 << per) - 1:X})\n')
    out.append(f'    let mid: usize = {read("PROPS_MID", "at", mid_width)}\n')
    out.append(f'    let r: usize = usize(PROPS_LOW[(mid << {low_shift}) | usize(cp & 0x{(1 << low_shift) - 1:X})]) - 0x{LOW_BIAS:X}\n')
    out.append('    return u32(PROPS_RECORDS[2 * r]) | (u32(PROPS_RECORDS[2 * r + 1]) << 8)\n}\n\n')
    out.append(f'const PROPS_TOP: String = {literal(width_bytes(top, top_width))}\n\n')
    out.append(f'const PROPS_MID: String = {literal(width_bytes(mid, mid_width))}\n\n')
    out.append(f'const PROPS_LOW: String = {literal(bytes(v + LOW_BIAS for v in low))}\n\n')
    out.append(f'const PROPS_RECORDS: String = {literal(width_bytes(values, 2))}\n\n')

    out.append('// Full case mappings, each a list of runs of three words, ascending: the first and last code\n')
    out.append('// point of the run, then how they map. Bit 23 set (`EXPANSION`): to several code points,\n')
    out.append('// bits 20 and 21 how many, bits 0 to 19 where the first is in `CASE_EXPANSIONS`. Else\n')
    out.append('// every code point of the run maps to itself plus bits 0 to 21 less `DELTA_BIAS`, or only\n')
    out.append('// every second one from the first where bit 22 (`EVERY_SECOND`) is set.\n')
    out.append(f'const EXPANSION: u32 = 0x{EXPANSION:X}\n')
    out.append(f'const EVERY_SECOND: u32 = 0x{EVERY_SECOND:X}\n')
    out.append(f'const DELTA_BIAS: u32 = 0x{DELTA_BIAS:X}\n\n')
    out.append(f'// Each block of {1 << CASE_BLOCK_SHIFT} code points holds a two-byte word: the first run it\n'
               f'// intersects in the low {CASE_RUN_BITS} bits and the count in the high bits. Empty blocks read 0;\n'
               '// the index ends with the last populated block.\n'
               f'const CASE_BLOCK_SHIFT: u32 = {CASE_BLOCK_SHIFT}\n'
               f'const CASE_RUN_BITS: usize = {CASE_RUN_BITS}\n\n')
    docs = {
        'LOWER': "`lower`'s: UnicodeData.txt's simple lowercase, SpecialCasing.txt's unconditional ones over them.",
        'UPPER': "`upper`'s: UnicodeData.txt's simple uppercase, SpecialCasing.txt's unconditional ones over them.",
        'FOLD': "`case_fold`'s: CaseFolding.txt's statuses C and F.",
    }
    for name in ('LOWER', 'UPPER', 'FOLD'):
        runs = t['case'][name]
        out.append(f'// {docs[name]}\nconst {name}_RUNS: String = {blob(w for run in runs for w in run)}\n'
                   f'const {name}_BLOCKS: String = {literal(case_blocks(runs))}\n\n')
    out.append(f'const CASE_EXPANSIONS: String = {blob(t["expansions"])}\n\n')
    out.append(TABLE_WORD)
    return ''.join(out)


# Grapheme_Cluster_Break's values, in the order of the C runtime's `KOVA_GB_` names, and
# Indic_Conjunct_Break's.
GRAPHEME_BREAKS = ['Other', 'CR', 'LF', 'Control', 'Extend', 'ZWJ', 'Regional_Indicator', 'Prepend',
                   'SpacingMark', 'L', 'V', 'T', 'LV', 'LVT']
CONJUNCT_BREAKS = ['None', 'Consonant', 'Extend', 'Linker']
# A cluster record's fields, by their bits: the break class, the conjunct break, whether it is
# Extended_Pictographic, its columns.
GB_CLASS, GB_INCB, GB_PICTOGRAPHIC, GB_COLUMNS = 0xF, 0x30, 0x40, 0x180
GB_INCB_SHIFT, GB_COLUMNS_SHIFT = 4, 7


def grapheme_table(ucd, category):
    """Each code point's record for grapheme clusters and widths, as a table of three levels.
    Columns: 0 for a control (Cc), a format character (Cf), a nonspacing or enclosing mark (Mn,
    Me) or a variation selector; 2 for East Asian Wide or Fullwidth, or Emoji_Presentation; else 1."""
    def values(path, prop=None):
        out = {}
        for fields in lines(path):
            if prop is None or fields[1] == prop:
                for c in code_points(fields[0]):
                    out[c] = fields[-1] if prop is None or len(fields) > 2 else True
        return out

    breaks = values(ucd / 'auxiliary/GraphemeBreakProperty.txt')
    conjunct = values(ucd / 'DerivedCoreProperties.txt', 'InCB')
    pictographic = values(ucd / 'emoji/emoji-data.txt', 'Extended_Pictographic')
    presentation = values(ucd / 'emoji/emoji-data.txt', 'Emoji_Presentation')
    east_asian = values(ucd / 'EastAsianWidth.txt')
    selectors = property_set(ucd / 'PropList.txt', 'Variation_Selector')
    out = []
    for c in range(MAX_RUNE + 1):
        if east_asian.get(c) in ('W', 'F') or c in presentation:
            columns = 2
        elif category[c] in ('Cc', 'Cf', 'Mn', 'Me') or c in selectors:
            columns = 0
        else:
            columns = 1
        out.append(GRAPHEME_BREAKS.index(breaks.get(c, 'Other'))
                   | CONJUNCT_BREAKS.index(conjunct.get(c, 'None')) << GB_INCB_SHIFT
                   | (GB_PICTOGRAPHIC if c in pictographic else 0) | columns << GB_COLUMNS_SHIFT)
    # Width's rule counts a pair of regional indicators 2; each is Emoji_Presentation, so the
    # record says it and the runtime has no rule of its own for it.
    assert all(c in presentation for c in range(0x1F1E6, 0x1F200))
    # The runtime reads GB9c's `Linker Extend*` within a cluster: every InCB=Extend joins the one
    # before it (GB9).
    assert all(breaks.get(c) in ('Extend', 'ZWJ') for c, v in conjunct.items() if v == 'Extend')
    return three_levels(out, first=1 << GB_COLUMNS_SHIFT)


def c_array(kind, name, values):
    body = []
    for i in range(0, len(values), 24):
        body.append('    ' + ', '.join(str(v) for v in values[i:i + 24]) + ',')
    return (f'static const {kind} {name}[{len(values)}] __attribute__((unused)) = {{\n'
            + '\n'.join(body) + '\n};\n')


def render_runtime(t):
    """The C runtime's header of grapheme cluster records (`graphemes.h` reads them)."""
    high, low_shift, top, mid, low, top_width, mid_width, values = t['graphemes']
    per = high - low_shift
    # The C reader indexes with no check, for any code point to U+10FFFF: each level's numbers
    # stay inside the next level.
    assert len(top) == (MAX_RUNE >> high) + 1 and max(top) < len(mid) >> per
    assert max(mid) < len(low) >> low_shift and max(low) < len(values)
    kind = {1: 'uint8_t', 2: 'uint16_t'}
    out = [f'// Unicode {VERSION} records of each code point for grapheme clusters (UAX #29) and the columns\n'
           '// text takes, which `graphemes.h` reads: interpolation\'s widths and `std::unicode`\'s\n'
           '// `graphemes`, `width` and `truncate`. Generated from the Unicode Character Database by\n'
           '// the one generator of std\'s Unicode tables, at one version for all, with `std::unicode`\'s\n'
           '// own tables. Don\'t edit: change the generator and rerun it.\n//\n'
           + LICENCE + '\n',
           '// Grapheme_Cluster_Break, a record\'s bits `KOVA_GB_CLASS`.\n',
           'enum {\n']
    for i, name in enumerate(GRAPHEME_BREAKS):
        spelled = {'Regional_Indicator': 'RI', 'SpacingMark': 'SPACING_MARK'}.get(name, name.upper())
        out.append(f'    KOVA_GB_{spelled} = {i},\n')
    out.append('};\n\n// Indic_Conjunct_Break, a record\'s bits `KOVA_GB_INCB`.\nenum {\n')
    for i, name in enumerate(CONJUNCT_BREAKS):
        out.append(f'    KOVA_INCB_{name.upper()} = 0x{i << GB_INCB_SHIFT:X},\n')
    out.append('};\n\n')
    out.append('// A record: its break class, conjunct break, whether it is Extended_Pictographic, and its\n'
               '// columns (0, 1 or 2) from bit `KOVA_GB_COLUMNS_SHIFT`.\n')
    out.append(f'#define KOVA_GB_CLASS 0x{GB_CLASS:X}u\n#define KOVA_GB_INCB 0x{GB_INCB:X}u\n'
               f'#define KOVA_GB_PICTOGRAPHIC 0x{GB_PICTOGRAPHIC:X}u\n#define KOVA_GB_COLUMNS_SHIFT {GB_COLUMNS_SHIFT}\n\n')
    out.append(c_array(kind[top_width], 'kova_gb_top', top))
    out.append(c_array(kind[mid_width], 'kova_gb_mid', mid))
    out.append(c_array('uint8_t', 'kova_gb_low', low))
    out.append(c_array('uint16_t', 'kova_gb_records', values))
    out.append(f'\n// The record of `cp`, at most U+10FFFF: its bits from {high} up choose a block of `kova_gb_mid`, the\n'
               f'// next {per} a block of `kova_gb_low`, the last {low_shift} its number in `kova_gb_records`.\n')
    out.append('KOVA_FN unsigned kova_grapheme_record(uint32_t cp) {\n')
    out.append(f'    const unsigned at = ((unsigned)kova_gb_top[cp >> {high}] << {per}) | ((cp >> {low_shift}) & 0x{(1 << per) - 1:X});\n')
    out.append(f'    return kova_gb_records[kova_gb_low[((unsigned)kova_gb_mid[at] << {low_shift}) | (cp & 0x{(1 << low_shift) - 1:X})]];\n')
    out.append('}\n')
    return ''.join(out)


def blocks_of(items, shift):
    """A level's `items` as its blocks, 2^`shift` items each."""
    return [list(items[i:i + (1 << shift)]) for i in range(0, len(items), 1 << shift)]


def render_regex(t):
    ranges = bytearray()
    spans = {}

    def place(key, rs):
        """Adds the table `rs` to `RANGES`: each bound as its step from the one before."""
        start = len(ranges)
        before = 0
        for bound in (w for r in rs for w in r):
            step = bound - before
            before = bound
            while step >= 0x80:
                ranges.append(step & 0x7F | 0x80)
                step >>= 7
            ranges.append(step)
        spans[key] = (start, len(ranges))

    for name in sorted(t['categories']):
        place(('category', name), t['categories'][name])
    for name in sorted(t['scripts']):
        place(('script', name), t['scripts'][name])
    for name in sorted(t['fold_categories']):
        place(('fold_category', name), t['fold_categories'][name])
    for name in sorted(t['fold_scripts']):
        place(('fold_script', name), t['fold_scripts'][name])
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
    out = [head(f'// Unicode {VERSION} tables of `std::regex`: general categories, scripts, what each adds\n'
                '// under case folding, the word characters, the simple case-folding orbits and the printable\n'
                '// characters. A `Table` is a run of `RANGES`: the first and last code point of each of its\n'
                '// ranges, ascending and apart, each bound as its step from the one before, seven bits a byte\n'
                '// (`step_at`).\n'), '\n']
    out.append('// The smallest and largest code points that case folding changes.\n')
    out.append(f'const MIN_FOLD: u32 = 0x{fold[0][0]:X}\n')
    out.append(f'const MAX_FOLD: u32 = 0x{fold[-1][0]:X}\n\n')
    out.append('// The printable characters: letters, marks, numbers, punctuation, symbols and U+0020, as\n'
               '// `WORD_RANGES` holds its ranges. Only a pattern\'s printer reads it.\n')
    out.append(f'const PRINT_RANGES: String = {literal(width_bytes([w for r in t["print"] for w in r], 4))}\n\n')
    for key, doc in (('any', 'Every code point.'), ('ascii', 'ASCII.'),
                     ('ascii_fold', 'What ASCII adds under case folding: U+017F (ſ) and the Kelvin sign.')):
        s, e = spans[(key,)]
        out.append(f'// {doc}\nconst {key.upper()}: Table = Table{{ start: {s}, end: {e} }}\n\n')
    out.append(render_word_blocks(t['word']))
    keys = sorted(named)
    out.append('// A category or a script by its canonical name, and the code points it adds under case\n')
    out.append('// folding (an empty fold: none, and it isn\'t folded).\n')
    out.append("""\
fn unicode_table_named(canonical: String) ?NamedTable {
    let named: []u8 = NAMED
    var at: usize = 0
    for at < named.len() {
        let name: usize = at + 1
        let bounds: usize = name + usize(named[at])
        if canonical == NAMED[name..<bounds] {
            let words: []u8 = named[bounds..]
            return NamedTable{
                table: Table{ start: table_word(words, 0), end: table_word(words, 1) },
                fold: Table{ start: table_word(words, 2), end: table_word(words, 3) },
            }
        }
        at = bounds + 12
    }
    return null
}

""")
    out.append(TABLE_WORD + '\n')
    out.append('// What `unicode_table_named` scans, for each name: its length, the name, and four words of three\n'
               '// bytes, where in `RANGES` its table starts and ends, then its fold.\n')
    entries = b''.join(bytes([len(key)]) + key.encode() + width_bytes((w for pair in named[key] for w in pair), 3)
                       for key in keys)
    out.append(f'const NAMED: String = {literal(entries)}\n\n')
    high, low_shift, top, mid, low, top_width, mid_width, steps = t['fold_steps']
    per = high - low_shift
    out.append('// `simple_fold`\'s step from `r`, at most `MAX_FOLD`: what takes it to the next code point of its\n'
               '// orbit, added modulo 2^24; 0 where folding changes nothing. From a table of three levels: the\n'
               f'// bits of `r` from {high} up choose a block of `FOLD_MID`, the next {per} a block of `FOLD_LOW`,\n'
               f'// the last {low_shift} the step\'s number in `FOLD_STEPS`.\n')
    out.append('fn fold_step(r: u32) u32 {\n')
    out.append(f'    let top: usize = {read("FOLD_TOP", f"usize(r >> {high})", top_width)}\n')
    out.append(f'    let at: usize = (top << {per}) | usize((r >> {low_shift}) & 0x{(1 << per) - 1:X})\n')
    out.append(f'    let mid: usize = {read("FOLD_MID", "at", mid_width)}\n')
    out.append(f'    return table_word(FOLD_STEPS, usize(FOLD_LOW[(mid << {low_shift}) | usize(r & 0x{(1 << low_shift) - 1:X})]))\n')
    out.append('}\n\n')
    # A range's folding passes over the blocks where folding changes nothing.
    none_low = blocks_of(low, low_shift).index([0] * (1 << low_shift))
    none_mid = blocks_of(mid, per).index([none_low] * (1 << per))
    out.append('// How many code points from `r` on, at most `MAX_FOLD`, folding leaves alone as a whole block\n'
               f'// of the table: {1 << high} or {1 << low_shift} where such a block starts at `r`, else 0.\n')
    out.append('fn unfolded_block(r: u32) u32 {\n')
    out.append(f'    if (r & 0x{(1 << low_shift) - 1:X}) != 0 {{\n        return 0\n    }}\n')
    out.append(f'    let top: usize = {read("FOLD_TOP", f"usize(r >> {high})", top_width)}\n')
    out.append(f'    if top == {none_mid} && (r & 0x{(1 << high) - 1:X}) == 0 {{\n        return {1 << high}\n    }}\n')
    out.append(f'    let at: usize = (top << {per}) | usize((r >> {low_shift}) & 0x{(1 << per) - 1:X})\n')
    out.append(f'    let mid: usize = {read("FOLD_MID", "at", mid_width)}\n')
    out.append(f'    if mid == {none_low} {{\n        return {1 << low_shift}\n    }}\n    return 0\n')
    out.append('}\n\n')
    out.append(f'const FOLD_TOP: String = {literal(width_bytes(top, top_width))}\n\n')
    out.append(f'const FOLD_MID: String = {literal(width_bytes(mid, mid_width))}\n\n')
    out.append(f'const FOLD_LOW: String = {literal(bytes(low))}\n\n')
    out.append(f'const FOLD_STEPS: String = {blob(steps)}\n\n')
    out.append(f'const RANGES: String = {literal(bytes(ranges))}\n')
    return ''.join(out)


def render_word_blocks(word):
    """The word characters' ranges `word`, and those from 0x80 to 0xFFFF as a regex alphabet's table
    of blocks (`build_alphabet`), a word character in class 1 and the rest in class 0."""
    inside = bytearray(0x10000)
    for lo, hi in word:
        for c in range(lo, min(hi, 0xFFFF) + 1):
            inside[c] = 1
    first_high = next(c for c in range(0x80, 0x10000) if inside[c])
    # Blocks 0 and 1 all one class, then each other block of 64 code points once.
    blocks = [bytes(64), bytes([1] * 64)]
    block_at = []
    for k in range(0x10000 // 64):
        block = bytes(inside[k * 64:k * 64 + 64]) if k >= 2 else bytes(64)
        if block not in blocks:
            blocks.append(block)
        block_at.append(blocks.index(block) * 64)
    flat = [w for r in word for w in r]
    bits = b''.join(sum(x << i for i, x in enumerate(b)).to_bytes(8, 'little') for b in blocks)
    return ('// The word characters, `\\w`: Alphabetic, Join_Control, a mark, Nd or Pc. Case folding adds nothing\n'
            '// to them. The bounds of their ranges, four bytes each, least significant first, for a set of `\\w`\n'
            '// and an alphabet that sets the word characters apart to copy whole.\n'
            f'const WORD_RANGES: String = {literal(width_bytes(flat, 4))}\n\n'
            '// The classes from 0x80 to 0xFFFF of an alphabet that sets only the word characters apart\n'
            '// there, a word character in class 1 and the rest in class 0: `Alphabet`\'s `block_at` in words of\n'
            '// two bytes, least significant first, and its `blocks` in a bit each, lowest first, which\n'
            '// `word_blocks` spreads. Blocks 0 and 1 are all class 0 and all class 1.\n'
            f'const WORD_BLOCK_AT: String = {literal(width_bytes(block_at, 2))}\n'
            f'const WORD_BLOCKS: String = {literal(bits)}\n\n'
            '// The first word character from 0x80 up.\n'
            f'const WORD_FIRST_HIGH: u32 = 0x{first_high:X}\n\n')


def render(t):
    """Each generated file's text, by its path."""
    return {
        UNICODE_OUT: head(f'// Unicode {VERSION} tables of `std::unicode`: each code point\'s category and properties,\n'
                          '// and the full case mappings.\n') + render_unicode(t),
        REGEX_OUT: render_regex(t),
        RUNTIME_OUT: render_runtime(t),
    }


def width_bytes(values, width):
    return b''.join(v.to_bytes(width, 'little') for v in values)


def blob(words):
    """A string literal of `words`, three bytes each (a code point takes 21 bits), least
    significant first."""
    return literal(b''.join(w.to_bytes(3, 'little') for w in words))


def literal(data):
    """A string literal of `data`: printable ASCII as itself but for `"`, `\\` and `$`, zero as
    `\\0`, any other byte as `\\xNN`, a quarter less text for a build to read than `\\xNN` for
    every byte. Zero before an octal digit is `\\x00`, as `\\0` and the digit would be C's octal escape."""
    out = ['"']
    for b, after in zip(data, data[1:] + b' '):
        if b == 0 and after not in b'01234567':
            out.append('\\0')
        elif 0x20 <= b < 0x7F and b not in b'"\\$':
            out.append(chr(b))
        else:
            out.append(f'\\x{b:02X}')
    out.append('"')
    return ''.join(out)


def regex_view(ucd):
    """What `std::regex` reads of a code point: its category, its script, its simple-folding orbit."""
    category = category_of(unicode_data(ucd))
    script = {}
    for name, points in scripts_of(ucd).items():
        for c in points:
            script[c] = name
    orbit = simple_orbits(ucd)
    return lambda c: (category[c], script.get(c, 'Unknown'), tuple(orbit.get(c, (c,))))


def changed_since(old, new_dir=None):
    """The code points `std::regex` reads otherwise at `old` than at `VERSION`: a category, a
    script or a simple-folding orbit that differs."""
    before = regex_view(fetch(old))
    after = regex_view(new_dir or fetch(VERSION))
    return [c for c in range(MAX_RUNE + 1) if before(c) != after(c)]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--ucd', type=Path, help=f'a directory holding the UCD {VERSION} files (else the cache)')
    parser.add_argument('--check', action='store_true', help='compare with the files in the tree, write nothing')
    parser.add_argument('--changed-since', metavar='OLD', choices=['15.0.0'],
                        help='print how many code points std::regex reads otherwise at OLD, and their ranges')
    args = parser.parse_args()
    ucd = fetch(VERSION, args.ucd)
    if args.changed_since:
        changed = changed_since(args.changed_since, ucd)
        print(f'{len(changed)} code points differ between {args.changed_since} and {VERSION}')
        for lo, hi in to_ranges(changed):
            print(f'{lo:04X}..{hi:04X}' if lo != hi else f'{lo:04X}')
        return
    stale = []
    for out, text in render(load(ucd)).items():
        if args.check:
            if not out.exists() or out.read_text(encoding='utf-8') != text:
                stale.append(str(out.relative_to(ROOT)))
        else:
            out.write_text(text, encoding='utf-8')
    if stale:
        sys.exit(f'stale: {", ".join(stale)}; run python3 tools/unicode_tables.py')


if __name__ == '__main__':
    main()
