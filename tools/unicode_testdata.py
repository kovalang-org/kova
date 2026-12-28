#!/usr/bin/env python3
"""Writes the data `std::unicode`'s conformance cases check it against, and one of `std::regex`'s,
each a Kova file of constants:

- tests/cases/unicode/unicode_properties/src/data.kova: every code point's General_Category
  (UnicodeData.txt) and whether it is a letter, a decimal digit, White_Space (PropList.txt),
  Uppercase, Lowercase (DerivedCoreProperties.txt) and a word character (Alphabetic, a mark, Nd,
  Pc or Join_Control), as runs of code points alike; and the categories Python's `unicodedata`
  gives a sample of code points.
- tests/cases/unicode/unicode_case/src/data.kova: `lower`, `upper` and `case_fold` of every code point
  they change (UnicodeData.txt's simple mappings under SpecialCasing.txt's unconditional ones;
  CaseFolding.txt's statuses C and F); of seeded random texts with final sigmas, case-ignorable
  characters and broken UTF-8; whether pairs of them are equal ignoring case; and what Python's
  `str.lower`, `upper` and `casefold` give each code point they change.
- tests/cases/regex/regex_class_table/src/data.kova: every script's code points (Scripts.txt), as
  runs, and the orbits of simple case folding (CaseFolding.txt's statuses C and S).

The Unicode files are read here by a reader of this script's own, not the generator's
(tools/unicode_tables.py), whose download and SHA-256 pins it shares. Python's answers (its
`unicodedata` is Unicode 16.0.0 in Python 3.14) are kept only for code points whose category and
case mappings 16.0.0 and the tables' version give alike; on the texts that are valid UTF-8 of
such code points, this script's `lower`, `upper` and `case_fold` must give Python's, final sigma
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
import kova_comments  # noqa: E402
from unicode_tables import VERSION, fetch  # noqa: E402  (the files and their pins, not their reading)

ROOT = Path(__file__).resolve().parent.parent
CASES = ROOT / 'tests/cases/unicode'
REGEX_CASE = ROOT / 'tests/cases/regex/regex_class_table'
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


def script_runs(ucd):
    """The runs of code points of one script, ascending, as Scripts.txt gives them."""
    script = [None] * 0x110000
    for f in ucd.records('Scripts.txt'):
        a, _, b = f[0].partition('..')
        for cp in range(int(a, 16), int(b or a, 16) + 1):
            script[cp] = f[1]
    out = []
    first = 0
    for cp in range(1, 0x110001):
        if cp == 0x110000 or script[cp] != script[first]:
            if script[first]:
                out.append(f'{first:x} {cp - 1:x} {script[first]}')
            first = cp
    return out


def fold_orbits(ucd):
    """The code points that fold to one by simple case folding, itself among them, ascending."""
    orbits = {}
    for f in ucd.records('CaseFolding.txt'):
        if f[1] in ('C', 'S'):
            to = int(f[2], 16)
            orbits.setdefault(to, {to}).add(int(f[0], 16))
    return [' '.join(f'{cp:x}' for cp in o) for o in sorted(map(sorted, orbits.values()))]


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


class Text:
    """Extended grapheme clusters, read rule by rule from UAX #29 rev 49 (Unicode 18.0.0), each
    boundary decided by looking back over the text as the rules are written, and the width rule
    (std::unicode's `width`): a cluster is 2 if it holds an East Asian Wide or Fullwidth or an
    Emoji_Presentation code point, one followed by U+FE0F, or two regional indicators; 0 if every
    code point is Cc, Cf, Mn, Me or a variation selector; else 1. A broken unit of UTF-8 is a
    cluster of its own, 1 wide."""

    def __init__(self, ucd):
        self.ucd = ucd
        self.gcb = self.values('auxiliary/GraphemeBreakProperty.txt')
        self.incb = {cp: f[2] for f in ucd.records('DerivedCoreProperties.txt') if f[1] == 'InCB'
                     for cp in self.points(f[0])}
        self.pictographic = ucd.having('emoji/emoji-data.txt', 'Extended_Pictographic')
        self.presentation = ucd.having('emoji/emoji-data.txt', 'Emoji_Presentation')
        self.wide = {cp for cp, v in self.values('EastAsianWidth.txt').items() if v in ('W', 'F')}
        self.selectors = ucd.having('PropList.txt', 'Variation_Selector')

    @staticmethod
    def points(field):
        a, _, b = field.partition('..')
        return range(int(a, 16), int(b or a, 16) + 1)

    def values(self, name):
        return {cp: f[1] for f in self.ucd.records(name) for cp in self.points(f[0])}

    def cls(self, cp):
        return 'Control' if cp is None else self.gcb.get(cp, 'Other')

    def joined(self, cps, i):
        """Whether there is no boundary between `cps[i - 1]` and `cps[i]` (None: a broken unit)."""
        a, b = self.cls(cps[i - 1]), self.cls(cps[i])
        if a == 'CR' and b == 'LF':
            return True                                                        # GB3
        if a in ('Control', 'CR', 'LF') or b in ('Control', 'CR', 'LF'):
            return False                                                       # GB4, GB5
        if a == 'L' and b in ('L', 'V', 'LV', 'LVT'):
            return True                                                        # GB6
        if a in ('LV', 'V') and b in ('V', 'T'):
            return True                                                        # GB7
        if a in ('LVT', 'T') and b == 'T':
            return True                                                        # GB8
        if b in ('Extend', 'ZWJ', 'SpacingMark') or a == 'Prepend':
            return True                                                        # GB9, GB9a, GB9b
        if self.incb.get(cps[i]) == 'Consonant':                               # GB9c
            j = i - 1
            while j >= 0 and self.incb.get(cps[j]) == 'Extend':
                j -= 1
            if j >= 0 and self.incb.get(cps[j]) == 'Linker':
                return True
        if cps[i] in self.pictographic and a == 'ZWJ':                         # GB11
            j = i - 2
            while j >= 0 and self.cls(cps[j]) == 'Extend':
                j -= 1
            if j >= 0 and cps[j] in self.pictographic:
                return True
        if a == b == 'Regional_Indicator':                                     # GB12, GB13
            j = i - 1
            while j >= 0 and self.cls(cps[j]) == 'Regional_Indicator':
                j -= 1
            return (i - 1 - j) % 2 == 1
        return False                                                           # GB999

    def clusters(self, b):
        """The clusters of the bytes `b`, as their ends."""
        us = list(units(b))
        ends, at = [], 0
        for k, (_, raw) in enumerate(us):
            if k > 0 and not self.joined([u[0] for u in us], k):
                ends.append(at)
            at += len(raw)
        return ends + [at] if us else []

    def columns(self, cluster):
        cps = [cp for cp, _ in units(cluster)]
        if None in cps:
            return 1
        if any(c in self.wide or c in self.presentation for c in cps) or 0xFE0F in cps[1:] \
                or sum(0x1F1E6 <= c <= 0x1F1FF for c in cps) >= 2:
            return 2
        zero = all(self.ucd.gc(c) in ('Cc', 'Cf', 'Mn', 'Me') or c in self.selectors for c in cps)
        return 0 if zero else 1

    def widths(self, b):
        start, out = 0, []
        for end in self.clusters(b):
            out.append(self.columns(b[start:end]))
            start = end
        return out

    def cuts(self, b):
        """The length of `truncate(b, n)` for each `n` from 0 to its width and one more."""
        ends, widths = self.clusters(b), self.widths(b)
        out = []
        for n in range(sum(widths) + 2):
            used, cut = 0, 0
            for end, w in zip(ends, widths):
                if used + w > n:
                    break
                used, cut = used + w, end
            out.append(cut)
        return out


def break_tests(ucd):
    """GraphemeBreakTest.txt's texts and the ends of their clusters."""
    out = []
    for f in ucd.records('auxiliary/GraphemeBreakTest.txt'):
        text, ends, at = b'', [], 0
        for token in f[0].split()[1:]:
            if token in ('÷', '×'):
                if token == '÷':
                    ends.append(at)
                continue
            raw = chr(int(token, 16)).encode()
            text += raw
            at += len(raw)
        out.append((text, ends))
    return out


# Texts for width and truncate: what each kind of character takes.
SAMPLES = ['', 'abc', 'Zoë', 'e\u0301tude', '山田太郎', '東京都', 'ｶﾀｶﾅ', 'ＡＢＣ', '한국어', '\u1100\u1161\u11a8',
           '\u1100\u1161', '\u1161\u11a8', '👩\u200d💻', '👨\u200d👩\u200d👧\u200d👦', '🇯🇵🇫🇷', '🇯🇵🇫', '🇯',
           '❤\ufe0f', '❤\ufe0e', '❤', '😀\ufe0e', '#\ufe0f\u20e3', '#\u20e3', '1\ufe0f\u20e3', '👍🏽', '🏽',
           'a\u0300\u0301\u0302', '\u0301', '\u0915\u094d\u0937\u093f', '\u0915\u094d\u200d\u0937',
           '\u0915\u093c\u094d\u0924', 'नमस्ते', 'ก\u0e33', '\t\n\r\n', 'a\x1b[31mb', '\x00\x7f\u0085',
           'soft\u00adhyphen', 'zero\u200bwidth', '\u200d', '\ufe0f', '\u2028', '\u3000', '…', '½',
           '\u0600\u0661', 'a\u200cb', '\U000e0001\U000e0067', '🏴\U000e0067\U000e0062\U000e0065\U000e006e\U000e0067\U000e007f',
           '\U0001fa70', '\U00030000', '\U0003fffd', '\U000f0000', 'abcdefgh', 'abcdefgh\u0301', 'abcdefg\u0301h',
           'abcdefghijklmnop\u0301q', 'abcdefgh\x7fijklmno', 'abcdefghijklmno\t', 'abcdefghijklmnopqrstuvwxyz 0123456789',
           'abcdefghijklmnopqrst\U0001f469\u200d\U0001f4bb']
BROKEN_TEXTS = [b'\xff', b'\x80', b'a\xe5\xb1', b'\xe5\xb1\xb1\xe5', b'e\xcc', b'\xf0\x9f\x98a', b'\xed\xa0\x80',
                b'\xc0\x80\xc3', '👩\u200d'.encode() + b'\xff' + '💻'.encode(), b'a' + '\u0301'.encode() + b'\x80']
TEXT_POOL = (list('ab Z1\t\n\r\x1b') + ['山', '田', 'ｶ', 'Ａ', '한', '\u1100', '\u1161', '\u11a8', '\u0301', '\u0308',
             '\u200d', '\ufe0f', '\ufe0e', '\u20e3', '\U0001f1ef', '\U0001f1f5', '\U0001f469', '\U0001f4bb', '\u2764',
             '\U0001f44d', '\U0001f3fd', '\u0915', '\u094d', '\u0937', '\u093f', '\u00ad', '\u200b', '\u0e01',
             '\u0e33', '\u0600', '…', 'é', '\U000e0067', '\U0001f3f4', '\u3000', '\u0085', '\u2028', '\u1cf5'])


def sample_texts():
    rng = random.Random(2993)
    out = [t.encode() for t in SAMPLES] + BROKEN_TEXTS
    for _ in range(1500):
        b = bytearray()
        for _ in range(rng.randint(1, 10)):
            b += rng.choice(BROKEN) if rng.random() < 0.05 else rng.choice(TEXT_POOL).encode()
        out.append(bytes(b))
    for _ in range(1000):
        out.append(''.join(chr(rng.choice([rng.randint(0, 0x2FFFF), rng.randint(0x1F000, 0x1FAFF), rng.randint(0, 0x3000)]))
                           for _ in range(rng.randint(1, 6))).encode('utf-8', 'surrogatepass'))
    for _ in range(300):
        out.append(bytes(rng.randint(0, 255) for _ in range(rng.randint(1, 8))))
    return out


def text_rows(text):
    """GraphemeBreakTest's texts, whose clusters the reference must give, then the samples: the
    text in hex, its clusters' ends, its width, and `truncate`'s length for each width from 0."""
    rows = []
    tests = break_tests(text.ucd)
    for b, ends in tests:
        if text.clusters(b) != ends:
            sys.exit(f'the reference splits {b!r} at {text.clusters(b)}, GraphemeBreakTest at {ends}')
    for b, ends in tests + [(t, text.clusters(t)) for t in sample_texts()]:
        rows.append(f'{b.hex() or "-"} {",".join(map(str, ends)) or "-"} {sum(text.widths(b))} '
                    f'{",".join(map(str, text.cuts(b)))}')
    return len(tests), rows


HEAD = ('// Written by tools/unicode_testdata.py from the Unicode Character Database {v} and Python\'s\n'
        '// `unicodedata` ({p}): never edit it by hand. The data is Unicode\'s, under the Unicode\n'
        '// License v3 (Copyright © 1991-2026 Unicode, Inc.), lib/std/unicode/LICENSE-UNICODE.\n\n')


HEAD_UCD = ('// Written by tools/unicode_testdata.py from the Unicode Character Database {v}: never edit it\n'
            '// by hand. The data is Unicode\'s, under the Unicode License v3 (Copyright © 1991-2026\n'
            '// Unicode, Inc.), lib/std/unicode/LICENSE-UNICODE.\n\n')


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
    tests, texts_ = text_rows(Text(new))
    return {
        CASES / 'unicode_properties/src/data.kova': head
        + '// A run of code points alike: first, last, category, and `ldsulw` for a letter, a decimal\n'
        '// digit, White_Space, Uppercase, Lowercase and a word character (`.` where not).\n'
        + raw('PROPERTIES', properties(new)) + '\n'
        + f'// Code points and the category Python\'s `unicodedata` gives them, of those {PYTHON_UNICODE} and\n'
        f'// {VERSION} give alike.\n'
        + raw('PYTHON_CATEGORIES', python_categories(same)),
        CASES / 'unicode_case/src/data.kova': head
        + '// A code point that `lower`, `upper` or `case_fold` changes, and what each gives: code points, or\n'
        '// `=` for itself.\n'
        + raw('CODE_POINTS', case_lines(case)) + '\n'
        + '// Texts, in hex (`-` empty), and their `lower`, `upper` and `case_fold`.\n'
        + raw('TEXTS', rows) + '\n'
        + '// Two texts, in hex, and whether they are equal ignoring case.\n'
        + raw('PAIRS', pairs) + '\n'
        + f'// What Python\'s `str.lower`, `upper` and `casefold` give a code point, as `CODE_POINTS` does,\n'
        f'// of those {PYTHON_UNICODE} and {VERSION} map alike.\n'
        + raw('PYTHON_CASE', python_case(same)),
        CASES / 'unicode_text/src/data.kova': HEAD_UCD.format(v=VERSION)
        + f'// A text in hex (`-` empty), the ends of its extended grapheme clusters (`-` none), its width,\n'
        f'// and the length of `truncate` of it to each width from 0 to one past its own. The first\n'
        f'// {tests} are GraphemeBreakTest-{VERSION}.txt\'s, their clusters as it gives them; the rest\n'
        '// samples, their clusters as UAX #29\'s rules give them, read one by one.\n'
        + raw('TEXTS', texts_),
        REGEX_CASE / 'src/data.kova': HEAD_UCD.format(v=VERSION)
        + '// A run of code points of one script: first, last, script.\n'
        + raw('SCRIPTS', script_runs(new)) + '\n'
        + '// The code points simple case folding makes equivalent, ascending.\n'
        + raw('ORBITS', fold_orbits(new)),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--check', action='store_true', help='compare with the files in the tree, write nothing')
    args = parser.parse_args()
    stale = []
    for path, text in files().items():
        text = kova_comments.fill(text)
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
