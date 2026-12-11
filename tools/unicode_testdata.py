#!/usr/bin/env python3
"""Writes the data `std::unicode`'s conformance cases check it against, each a Kova file of
constants:

- tests/cases/unicode/unicode_properties/src/data.kova: every code point's General_Category
  (UnicodeData.txt) and whether it is a letter, a decimal digit, White_Space (PropList.txt),
  Uppercase, Lowercase (DerivedCoreProperties.txt) and a word character (Alphabetic, a mark, Nd,
  Pc or Join_Control), as runs of code points alike; and the categories Python's `unicodedata`
  gives a sample of code points.
- tests/cases/unicode/unicode_case/src/data.kova: `lower`, `upper` and `fold` of every code point
  they change (UnicodeData.txt's simple mappings under SpecialCasing.txt's unconditional ones;
  CaseFolding.txt's statuses C and F); of seeded random texts with final sigmas, case-ignorable
  characters and broken UTF-8; whether pairs of them are equal ignoring case; and what Python's
  `str.lower`, `upper` and `casefold` give each code point they change.

The Unicode files are read here by a reader of this script's own, not the generator's
(tools/unicode_tables.py), whose download and SHA-256 pins it shares. Python's answers (its
`unicodedata` is Unicode 16.0.0 in Python 3.14) are kept only for code points whose category and
case mappings 16.0.0 and the tables' version give alike; on the texts that are valid UTF-8 of
such code points, this script's `lower`, `upper` and `fold` must give Python's, final sigma
included, or it writes nothing.

    python3 tools/unicode_testdata.py           # writes the files
    python3 tools/unicode_testdata.py --check   # compares with the files in the tree
"""

import argparse
import random
import sys
import unicodedata
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from unicode_tables import VERSION, fetch  # noqa: E402  (the files and their pins, not their reading)

ROOT = Path(__file__).resolve().parent.parent
CASES = ROOT / 'tests/cases/unicode'
PYTHON_UNICODE = '16.0.0'
LONG = {
    'Lu': 'UppercaseLetter', 'Ll': 'LowercaseLetter', 'Lt': 'TitlecaseLetter', 'Lm': 'ModifierLetter',
    'Lo': 'OtherLetter', 'Mn': 'NonspacingMark', 'Mc': 'SpacingMark', 'Me': 'EnclosingMark',
    'Nd': 'DecimalNumber', 'Nl': 'LetterNumber', 'No': 'OtherNumber', 'Pc': 'ConnectorPunctuation',
    'Pd': 'DashPunctuation', 'Ps': 'OpenPunctuation', 'Pe': 'ClosePunctuation',
    'Pi': 'InitialPunctuation', 'Pf': 'FinalPunctuation', 'Po': 'OtherPunctuation', 'Sm': 'MathSymbol',
    'Sc': 'CurrencySymbol', 'Sk': 'ModifierSymbol', 'So': 'OtherSymbol', 'Zs': 'SpaceSeparator',
    'Zl': 'LineSeparator', 'Zp': 'ParagraphSeparator', 'Cc': 'Control', 'Cf': 'Format',
    'Cs': 'Surrogate', 'Co': 'PrivateUse', 'Cn': 'Unassigned',
}


class Ucd:
    """One version's files, as this script reads them."""

    def __init__(self, directory):
        self.dir = directory
        self.rows = {}
        first = None
        for f in self.records('UnicodeData.txt'):
            cp = int(f[0], 16)
            if f[1].endswith('First>'):
                first = cp
            elif f[1].endswith('Last>'):
                self.rows.update({c: f for c in range(first, cp + 1)})
            else:
                self.rows[cp] = f

    def records(self, name):
        for line in (self.dir / name).read_text(encoding='utf-8').split('\n'):
            body = line.partition('#')[0]
            if body.strip():
                yield [x.strip() for x in body.split(';')]

    def gc(self, cp):
        return self.rows[cp][2] if cp in self.rows else 'Cn'

    def having(self, name, prop):
        out = set()
        for f in self.records(name):
            if f[1] == prop:
                a, _, b = f[0].partition('..')
                out.update(range(int(a, 16), int(b or a, 16) + 1))
        return out

    def special(self):
        """SpecialCasing.txt's unconditional lines: {cp: (lower, upper)}."""
        out = {}
        for f in self.records('SpecialCasing.txt'):
            if len(f) < 5 or not f[4]:
                out[int(f[0], 16)] = ([int(x, 16) for x in f[1].split()], [int(x, 16) for x in f[3].split()])
        return out

    def folding(self):
        return {int(f[0], 16): [int(x, 16) for x in f[2].split()]
                for f in self.records('CaseFolding.txt') if f[1] in ('C', 'F')}

    def case_maps(self):
        """{cp: [code points]} for lower, upper and fold, every code point mapped, itself included."""
        special = self.special()
        lower, upper = {}, {}
        for cp, f in self.rows.items():
            lower[cp] = [int(f[13], 16)] if f[13] else [cp]
            upper[cp] = [int(f[12], 16)] if f[12] else [cp]
        for cp, (lo, up) in special.items():
            lower[cp], upper[cp] = lo, up
        return lower, upper, self.folding()


def units(b):
    """The UTF-8 units of `b`: (code point, bytes), or (None, bytes) for each maximal broken part."""
    i = 0
    while i < len(b):
        c = b[i]
        if c < 0x80:
            yield c, b[i:i + 1]
            i += 1
            continue
        if 0xC2 <= c <= 0xDF:
            need, lo, hi = 1, 0x80, 0xBF
        elif c == 0xE0:
            need, lo, hi = 2, 0xA0, 0xBF
        elif 0xE1 <= c <= 0xEC or c in (0xEE, 0xEF):
            need, lo, hi = 2, 0x80, 0xBF
        elif c == 0xED:
            need, lo, hi = 2, 0x80, 0x9F
        elif c == 0xF0:
            need, lo, hi = 3, 0x90, 0xBF
        elif 0xF1 <= c <= 0xF3:
            need, lo, hi = 3, 0x80, 0xBF
        elif c == 0xF4:
            need, lo, hi = 3, 0x80, 0x8F
        else:
            yield None, b[i:i + 1]
            i += 1
            continue
        j, k = i + 1, 0
        while k < need and j < len(b) and (lo if k == 0 else 0x80) <= b[j] <= (hi if k == 0 else 0xBF):
            j += 1
            k += 1
        yield (b[i:j].decode('utf-8') and ord(b[i:j].decode('utf-8'))) if k == need else None, b[i:j]
        i = j


class Case:
    """Full case mapping of text, Final_Sigma included, from one `Ucd`."""

    def __init__(self, ucd):
        self.lower, self.upper, self.fold_map = ucd.case_maps()
        derived = 'DerivedCoreProperties.txt'
        self.cased = ucd.having(derived, 'Cased')
        self.ignorable = ucd.having(derived, 'Case_Ignorable')

    def map(self, b, mapping, sigma=False):
        us = list(units(b))
        out = bytearray()
        for k, (cp, raw) in enumerate(us):
            if cp is None:
                out += raw
            elif sigma and cp == 0x3A3 and self.final(us, k):
                out += 'ς'.encode()
            else:
                out += ''.join(map(chr, mapping.get(cp, [cp]))).encode()
        return bytes(out)

    def final(self, us, k):
        before = False
        for cp, _ in reversed(us[:k]):
            if cp is None or cp not in self.ignorable:
                before = cp is not None and cp in self.cased
                break
        if not before:
            return False
        for cp, _ in us[k + 1:]:
            if cp is None or cp not in self.ignorable:
                return cp is None or cp not in self.cased
        return True

    def lower_text(self, b):
        return self.map(b, self.lower, sigma=True)

    def upper_text(self, b):
        return self.map(b, self.upper)

    def fold_text(self, b):
        return self.map(b, self.fold_map)


def raw(name, lines):
    """A constant holding `lines`, a raw literal over lines, as the formatter writes it."""
    body = '\n'.join('    ' + line for line in lines)
    return f'const {name}: String = r"""\n{body}\n    """\n'


def cps(points):
    return ','.join(f'{c:x}' for c in points)


def properties(ucd):
    derived = 'DerivedCoreProperties.txt'
    space = ucd.having('PropList.txt', 'White_Space')
    upper = ucd.having(derived, 'Uppercase')
    lower = ucd.having(derived, 'Lowercase')
    word = ucd.having(derived, 'Alphabetic') | ucd.having('PropList.txt', 'Join_Control')

    def row(cp):
        gc = ucd.gc(cp)
        flags = [gc[0] == 'L', gc == 'Nd', cp in space, cp in upper, cp in lower,
                 cp in word or gc[0] == 'M' or gc in ('Nd', 'Pc')]
        return LONG[gc], ''.join(ch if on else '.' for ch, on in zip('ldsulw', flags))

    runs = []
    for cp in range(0x110000):
        r = row(cp)
        if runs and runs[-1][2] == r:
            runs[-1][1] = cp
        else:
            runs.append([cp, cp, r])
    return [f'{lo:x} {hi:x} {name} {flags}' for lo, hi, (name, flags) in runs]


def unchanged_since_python(old, new):
    """Code points whose category and case mappings Python's version and the tables' give alike."""
    o_lower, o_upper, o_fold = old.case_maps()
    n_lower, n_upper, n_fold = new.case_maps()
    return [cp for cp in range(0x110000)
            if old.gc(cp) == new.gc(cp) and o_lower.get(cp) == n_lower.get(cp)
            and o_upper.get(cp) == n_upper.get(cp) and o_fold.get(cp) == n_fold.get(cp)]


def case_lines(case):
    out = []
    for cp in range(0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            continue
        maps = [case.lower.get(cp, [cp]), case.upper.get(cp, [cp]), case.fold_map.get(cp, [cp])]
        if any(m != [cp] for m in maps):
            out.append(f'{cp:x} ' + ' '.join('=' if m == [cp] else cps(m) for m in maps))
    return out


POOL = (list('aAzZ09 .\'_-') + ['ß', 'ẞ', 'ſ', 'K', '\u212A', 'İ', 'ı', 'I', 'i', 'Σ', 'σ', 'ς', 'Ο', 'Δ', 'ο',
        'δ', 'Α', 'ά', 'ΐ', 'ŉ', 'ǰ', 'ﬁ', 'ﬀ', 'ǅ', 'ǆ', 'É', 'é', '\u0345', '\u0307', '\u0301', '\u00AD',
        '\u00B7', 'ᵃ', 'ª', 'Ⓐ', 'ⓐ', 'Ꭰ', 'ꭰ', 'Ა', 'ა', '𐐀', '𐐨', '山', '😀', '\uFFFD'])
BROKEN = [b'\xff', b'\x80', b'\xc3', b'\xe2\x82', b'\xf0\x9f\x98', b'\xed\xa0\x80', b'\xc0\x80', b'\xce']


def texts():
    rng = random.Random(2992)
    out = [b'', 'ΟΔΟΣ'.encode(), 'Σ'.encode(), 'ΑΣ'.encode(), 'ΑΣ.'.encode(), 'ΑΣΑ'.encode(), 'ΑΣ\'Α'.encode(),
           'Α\'Σ'.encode(), 'ΑΣ\u0345'.encode(), 'ΑΣ\u0345Α'.encode(), ' Σ '.encode(), 'Α\xadΣ\xad'.encode(),
           'ΑΣ'.encode() + b'\xff', b'\xff' + 'Σ'.encode(), 'Straße'.encode(), 'STRASSE'.encode()]
    for _ in range(1000):
        b = bytearray()
        for _ in range(rng.randint(1, 8)):
            b += rng.choice(BROKEN) if rng.random() < 0.08 else rng.choice(POOL).encode()
        out.append(bytes(b))
    return out


def case_data(case):
    ts = texts()
    rows = [f'{t.hex() or "-"} {case.lower_text(t).hex() or "-"} {case.upper_text(t).hex() or "-"} '
            f'{case.fold_text(t).hex() or "-"}' for t in ts]
    rng = random.Random(2993)
    pairs = []
    for t in ts:
        other = rng.choice([rng.choice(ts), case.upper_text(t), case.lower_text(t), case.fold_text(t)])
        pairs.append(f'{t.hex() or "-"} {other.hex() or "-"} {str(case.fold_text(t) == case.fold_text(other)).lower()}')
    return rows, pairs


def check_python_texts(case, same):
    """Exits unless Python's `str` methods map each valid text of `same`'s code points as `case` does."""
    same = set(same)
    for t in texts():
        try:
            s = t.decode('utf-8')
        except UnicodeDecodeError:
            continue
        if all(ord(c) in same for c in s):
            for what, got, want in (('lower', case.lower_text(t), s.lower()), ('upper', case.upper_text(t), s.upper()),
                                    ('fold', case.fold_text(t), s.casefold())):
                if got != want.encode():
                    sys.exit(f'{what} of {s!r}: {got.decode()!r}, Python\'s {want!r}')


def python_case(same):
    out = []
    for cp in same:
        if 0xD800 <= cp <= 0xDFFF:
            continue
        c = chr(cp)
        maps = [c.lower(), c.upper(), c.casefold()]
        if any(m != c for m in maps):
            out.append(f'{cp:x} ' + ' '.join('=' if m == c else cps(map(ord, m)) for m in maps))
    return out


def python_categories(same):
    return [f'{cp:x} {LONG[unicodedata.category(chr(cp))]}' for cp in same[::389]]


HEAD = ('// Written by tools/unicode_testdata.py from the Unicode Character Database {v} and Python\'s\n'
        '// `unicodedata` ({p}): never edit it by hand. The data is Unicode\'s, under the Unicode\n'
        '// License v3 (Copyright © 1991-2026 Unicode, Inc.), lib/std/unicode/LICENSE-UNICODE.\n\n')


def files():
    if unicodedata.unidata_version != PYTHON_UNICODE:
        sys.exit(f'needs Python\'s unicodedata at {PYTHON_UNICODE}, has {unicodedata.unidata_version}')
    new = Ucd(fetch(VERSION))
    old = Ucd(fetch(PYTHON_UNICODE))
    same = unchanged_since_python(old, new)
    case = Case(new)
    check_python_texts(case, same)
    rows, pairs = case_data(case)
    head = HEAD.format(v=VERSION, p=PYTHON_UNICODE)
    return {
        CASES / 'unicode_properties/src/data.kova': head
        + '// A run of code points alike: first, last, category, and `ldsulw` for a letter, a decimal\n'
        '// digit, White_Space, Uppercase, Lowercase and a word character (`.` where not).\n'
        + raw('PROPERTIES', properties(new)) + '\n'
        + f'// Code points and the category Python\'s `unicodedata` gives them, of those {PYTHON_UNICODE} and\n'
        f'// {VERSION} give alike.\n'
        + raw('PYTHON_CATEGORIES', python_categories(same)),
        CASES / 'unicode_case/src/data.kova': head
        + '// A code point that `lower`, `upper` or `fold` changes, and what each gives: code points, or\n'
        '// `=` for itself.\n'
        + raw('CODE_POINTS', case_lines(case)) + '\n'
        + '// Texts, in hex (`-` empty), and their `lower`, `upper` and `fold`.\n'
        + raw('TEXTS', rows) + '\n'
        + '// Two texts, in hex, and whether they are equal ignoring case.\n'
        + raw('PAIRS', pairs) + '\n'
        + f'// What Python\'s `str.lower`, `upper` and `casefold` give a code point, as `CODE_POINTS` does,\n'
        f'// of those {PYTHON_UNICODE} and {VERSION} map alike.\n'
        + raw('PYTHON_CASE', python_case(same)),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--check', action='store_true', help='compare with the files in the tree, write nothing')
    args = parser.parse_args()
    stale = []
    for path, text in files().items():
        if args.check:
            if not path.exists() or path.read_text(encoding='utf-8') != text:
                stale.append(str(path.relative_to(ROOT)))
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding='utf-8')
    if stale:
        sys.exit('stale: ' + ', '.join(stale) + '; rerun python3 tools/unicode_testdata.py')


if __name__ == '__main__':
    main()
