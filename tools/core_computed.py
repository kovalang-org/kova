"""Programs whose output Python computes from the language's rules, for core_check.py.

Each program reads its operands at run time, so no stage can fold them away, and prints what it computed. The
expected text comes from the rules in design/ and docs/ (cited beside each model) evaluated here, never from a
compiler. So a wrong checker, Core lowering or optimiser shows even where both of a compiler's back ends agree.
"""
import copy
import ctypes
from dataclasses import dataclass, replace
from fractions import Fraction
import hashlib
import itertools
import math
import random
import re
import signal
import struct

from kova_output import comparable_test_output


@dataclass(frozen=True)
class Launch:
    stdin: bytes
    stdout: bytes = b''
    panic: str = ''  # The first line of stderr, without `panic: `. A panic ends the program with SIGABRT.
    labels: tuple[str, ...] = ()  # What each line of stdout computes, to name a wrong one.
    args: tuple[str, ...] = ()
    status: int = 0
    stderr: bytes = b''
    trace: bytes | None = None  # What a development build adds to stderr: a panic's frames or an error's route.
    fault: str = ''  # The error the address sanitizer must stop at, and its access: `CLASS READ of size 8`.


@dataclass(frozen=True)
class Program:
    name: str
    source: str
    launches: tuple[Launch, ...]
    edit: tuple[str, str]  # An edit after which the program computes something else: what the check must reject.
    files: tuple[tuple[str, str], ...] = ()  # The rest of a package whose src/main.kova, or library, is `source`.
    host: str = ''  # The C program that a library is linked into and run from.
    flags: tuple[str, ...] = ('--internal-checked-heap', '')  # The native products; the last one's LLVM twin runs too.
    reached: frozenset[str] | None = None  # The functions, among those named `node…`, that the entries reach.
    tests: bool = False  # A test file: one launch, whose stdout is the runner's report.

    def faulty(self):
        old, new = self.edit
        if old not in self.source:
            raise ValueError(f'{self.name}: no {old!r} to change')
        return self.source.replace(old, new, 1)

    def digest(self):
        """Pins the source, the operands and the expected results together."""
        rest = (self.files, self.host, self.flags, self.tests, sorted(self.reached or ()),
                [(x.args, x.status, x.stderr, x.trace, x.fault) for x in self.launches])
        plain = (((), '', ('--internal-checked-heap', ''), False, [], [((), 0, b'', None, '')] * len(self.launches)))
        text = repr((self.source, self.edit, [(x.stdin, x.stdout, x.panic) for x in self.launches], *([rest] if rest != plain else [])))
        return hashlib.sha256(text.encode()).hexdigest()


class Fault(Exception):
    """A run-time check that fails: its message and the part of the operation it is reported at."""
    def __init__(self, message, at):
        super().__init__(message)
        self.message, self.at = message, at


@dataclass(frozen=True)
class Int:
    bits: int
    signed: bool

    @property
    def name(self):
        return f'{"i" if self.signed else "u"}{self.bits}'

    @property
    def low(self):
        return -(1 << self.bits - 1) if self.signed else 0

    @property
    def high(self):
        return (1 << self.bits - self.signed) - 1

    def holds(self, n):
        return self.low <= n <= self.high

    def wrap(self, n):
        n &= (1 << self.bits) - 1
        return n - (1 << self.bits) if self.signed and n >> self.bits - 1 else n


INTS = [Int(bits, signed) for signed in (True, False) for bits in (8, 16, 32, 64)]
WORD = Int(64, False)


# docs/types.md "Numbers": `/` truncates toward zero and `%` takes the sign of the left side.
def quotient(a, b):
    q = abs(a) // abs(b)
    return q if (a < 0) == (b < 0) else -q


def integer(t, op, a, b):
    """`a op b` in `t`: its value, or the check that fails."""
    if op in ('+', '-', '*'):
        n = {'+': a + b, '-': a - b, '*': a * b}[op]
        if not t.holds(n):
            raise Fault('integer overflow', op)
        return n
    if op in ('+%', '-%', '*%'):
        return t.wrap({'+%': a + b, '-%': a - b, '*%': a * b}[op])
    if op in ('/', '%'):
        if b == 0:
            raise Fault('division by zero', op)
        q = quotient(a, b)
        if op == '%':
            return a - q * b
        if not t.holds(q):
            raise Fault('integer overflow', op)
        return q
    if op in ('<<', '>>'):
        if not 0 <= b < t.bits:
            raise Fault('shift amount out of range', op)
        return t.wrap(a << b) if op == '<<' else a >> b
    if op in ('&', '|', '^'):
        return {'&': a & b, '|': a | b, '^': a ^ b}[op]
    return {'==': a == b, '!=': a != b, '<': a < b, '<=': a <= b, '>': a > b, '>=': a >= b}[op]


COMPARE = ('==', '!=', '<', '<=', '>', '>=')
CHECKED = {'checked_add': '+', 'checked_sub': '-', 'checked_mul': '*', 'checked_div': '/'}


def checked(t, op, a, b):
    try:
        return integer(t, op, a, b)
    except Fault:
        return None


def rotated(t, a, n):
    n %= t.bits
    a &= (1 << t.bits) - 1
    return t.wrap(a << n | a >> t.bits - n)


def negated(t, a):
    if not t.holds(-a):
        raise Fault('integer overflow', '-')
    return -a


def edges(t, rng):
    middle = 1 << t.bits // 2
    near = {t.low, t.low + 1, t.high - 1, t.high, 0, 1, 2, 7, middle, middle - 1, -1, -7}
    near |= {rng.randint(t.low, t.high) for _ in range(2)} | {t.bits - 1, t.bits}
    return sorted(n for n in near if t.holds(n))


def immediates(t):
    """Constant operands that code generation treats specially: powers of two, their neighbours and small divisors."""
    ks = {1, 2, 3, 5, 7, 10, 16, 100, 127, t.high, t.high - 1, 1 << t.bits - 2}
    if t.signed:
        ks |= {-1, -2, -3, -7, -8, -10, -128, t.low, t.low + 1}
    else:
        ks |= {128, 255, 1 << t.bits - 1, (1 << t.bits - 1) + 1}
    return sorted(k for k in ks if t.holds(k))


def word(value):
    return 'null' if value is None else value if isinstance(value, str) else str(WORD.wrap(int(value)))


@dataclass(frozen=True)
class Operation:
    body: tuple[str, ...]  # The arm's statements.
    value: object
    operands: tuple[tuple[int, int], ...]
    label: str


def integer_operations(t, rng):
    whole = edges(t, rng)
    pairs = tuple((a, b) for a in whole for b in whole)
    singles = tuple((a, 0) for a in whole)

    def result(text):
        return (f'return {text}' if t == WORD else f'return u64.wrap({text})',)

    for op in ('+', '-', '*', '+%', '-%', '*%', '/', '%', '<<', '>>', '&', '|', '^'):
        yield Operation(result(f'a {op} b'), lambda a, b, op=op: integer(t, op, a, b), pairs, f'a {op} b')
        # Assignment forms write back through a variable.
        yield Operation(('var x: ' + t.name + ' = a', f'x {op}= b', *result('x')),
                        lambda a, b, op=op: integer(t, op, a, b), pairs, f'x {op}= b')
    for op in COMPARE:
        yield Operation((f'return u64(a {op} b)',), lambda a, b, op=op: integer(t, op, a, b), pairs, f'a {op} b')
        yield Operation((f'if a {op} b {{', '    return 3', '}', 'return 5'),
                        lambda a, b, op=op: 3 if integer(t, op, a, b) else 5, pairs, f'if a {op} b')
    for name, op in CHECKED.items():
        yield Operation((f'let r: ?{t.name} = math::{name}(a, b)', 'if r == null {', '    return null', '}', *result('r')),
                        lambda a, b, op=op: checked(t, op, a, b), pairs, name)
    yield Operation(result('math::rotate_left(a, b)'), lambda a, b: rotated(t, a, b), pairs, 'rotate_left')
    yield Operation(result('math::rotate_right(a, b)'), lambda a, b: rotated(t, a, -b), pairs, 'rotate_right')
    yield Operation(result('~a'), lambda a, b: t.wrap(~a), singles, '~a')
    if t.signed:
        yield Operation(result('-a'), lambda a, b: negated(t, a), singles, '-a')
    for k in immediates(t):
        near = tuple((n, 0) for n in sorted({*whole, *(n for m in (k, 2 * k, -k, 100 * k) for n in (m - 1, m, m + 1)
                                                     if t.holds(n))}))
        for op in ('+', '-', '*', '*%', '/', '%', '&', '<', '>=', '=='):
            if op in ('<', '>=') and k == t.low:
                continue  # Always one answer, which the checker refuses.
            yield Operation(result(f'a {op} {k}') if op not in COMPARE else (f'return u64(a {op} {k})',),
                            lambda a, b, op=op, k=k: integer(t, op, a, k), near, f'a {op} {k}')
        yield Operation(result(f'{k} -% a'), lambda a, b, k=k: integer(t, '-%', k, a), near, f'{k} -% a')
    for k in sorted({0, 1, 3, t.bits // 2, t.bits - 1}):
        for op in ('<<', '>>'):
            yield Operation(result(f'a {op} {k}'), lambda a, b, op=op, k=k: integer(t, op, a, k), singles, f'a {op} {k}')
    # Both operands known, for the constant folder. The checker refuses one whose check would fail.
    for op in ('+', '-', '*', '+%', '-%', '*%', '/', '%', '<<', '>>', '&', '|', '^'):
        sound = [pair for pair in pairs if checked(t, op, *pair) is not None]
        for a, b in rng.sample(sound, 6):
            yield Operation((f'let p: {t.name} = {a}', f'let q: {t.name} = {b}', *result(f'p {op} q')),
                            lambda _, __, op=op, a=a, b=b: integer(t, op, a, b), ((0, 0),), f'{a} {op} {b}')


HEADER = '''import std
import std::fs
import std::math
import std::stdout

'''
MAIN = '''
fn read(field: ?String) u64 {
    if field == null {
        panic("missing field")
    }
    let n: ?u64 = u64.parse(field)
    if n == null {
        panic("bad number")
    }
    return n
}

// Each input line is a type, an operation and two operands' bits, in decimal.
fn main(io: std::Io) !std::IoError {
    var input = fs::FileReader.stdin(io)
    let text: String = try input->read_all(67108864, io)
    var out: String = ""
    for line in text.lines() {
        var words: [4]u64 = [0, 0, 0, 0]
        var n: usize = 0
        for field in line.split(" ") {
            words[n] = read(field)
            n += 1
        }
        let value: ?u64 = compute(words[0], words[1], words[2], words[3])
        if value == null {
            out->append("null\\n")
        } else {
            out->append("${value}\\n")
        }
    }
    try stdout::print(out, io)
}
'''


def table(name, families, conversion, edit, result='u64'):
    """One `match` per type over its operations, driven by lines of operands."""
    lines = HEADER.splitlines()
    if not any('math::' in text for _, ops in families for op in ops for text in op.body):
        lines.remove('import std::math')
    launches, stdin, stdout, labels = [], [], [], []
    for family, (t, operations) in enumerate(families):
        faulted = set()
        lines += [f'fn {t}_compute(op: u64, a: {t}, b: {t}) ?{result} {{', '    match op {']
        for index, op in enumerate(operations):
            first = len(lines) + 1
            # Written as the formatter would, so that a development build leaves the file and its columns alone.
            lines += ([f'        {index} => {op.body[0]}'] if len(op.body) == 1 else
                      [f'        {index} => {{', *('            ' + text for text in op.body), '        }'])
            last = len(lines)
            for a, b in op.operands:
                case = f'{family} {index} {conversion(t, a)} {conversion(t, b)}\n'
                try:
                    value = op.value(a, b)
                except Fault as fault:
                    # A panic ends the program, so each takes its own launch: one for each form of an operation, where
                    # a constant operand is one form whatever its value.
                    if (form := re.sub(r'-?\b\d+\b', 'k', op.label)) not in faulted:
                        launches.append((case, fault, first, last))
                    faulted.add(form)
                    continue
                stdin.append(case)
                stdout.append(word(value) + '\n')
                labels.append(f'{t} {op.label}: a={a} b={b}')
        lines += ['        _ => panic("unknown operation")', '    }', '}', '']
    lines += ['fn compute(kind: u64, op: u64, a: u64, b: u64) ?' + result + ' {', '    match kind {']
    for family, (t, _) in enumerate(families):
        a, b = (n if t == 'u64' else f'{t}.from_bits(u32.wrap({n}))' if t == 'f32' else
                f'f64.from_bits({n})' if t == 'f64' else f'{t}.wrap({n})' for n in 'ab')
        lines.append(f'        {family} => return {t}_compute(op, {a}, {b})')
    lines += ['        _ => panic("unknown type")', '    }', '}']
    source = '\n'.join(lines) + '\n' + MAIN.replace('value: ?u64', f'value: ?{result}')
    return Program(name, source, (Launch(''.join(stdin).encode(), ''.join(stdout).encode(), labels=tuple(labels)),
                                  *(panicking(source, *row) for row in launches)), edit)


def panicking(source, case, fault, first, last):
    """A failed check names its operation's line and column: a binary operator's, or the start of a prefix or call."""
    lines = source.splitlines()
    places = [(number, at) for number in range(first, last + 1)
              for spelled in ((f'{fault.at}(a',) if fault.at.isalnum() else (f' {fault.at} ', f' {fault.at}= ', f'{fault.at}a'))
              if (at := lines[number - 1].find(spelled)) >= 0]
    (number, at), = places
    column = at + 1 + (lines[number - 1][at] == ' ')
    return Launch(case.encode(), panic=f'{fault.message} at main.kova:{number}:{column}')


def integers(seed=1764):
    rng = random.Random(seed)
    return table('integers', [(t.name, list(integer_operations(t, rng))) for t in INTS],
                 lambda t, n: WORD.wrap(n), ('a >> b', 'a << b'))


@dataclass(frozen=True)
class Float:
    """IEEE 754 binary interchange formats. Values are Python floats, which hold every binary32 value."""
    bits: int

    @property
    def name(self):
        return f'f{self.bits}'

    @property
    def digits(self):
        return 24 if self.bits == 32 else 53

    @property
    def least(self):
        return -149 if self.bits == 32 else -1074  # The exponent of the smallest subnormal.

    @property
    def high(self):
        return math.ldexp(2 - 2.0 ** (1 - self.digits), 127 if self.bits == 32 else 1023)

    def pack(self, x):
        return int.from_bytes(struct.pack('<f' if self.bits == 32 else '<d', x), 'little')

    def unpack(self, n):
        return struct.unpack('<f' if self.bits == 32 else '<d', n.to_bytes(self.bits // 8, 'little'))[0]

    def round(self, exact):
        """The nearest value to a nonzero rational, a tie to even (IEEE 754 section 4.3.1)."""
        size = abs(exact)
        exponent = size.numerator.bit_length() - size.denominator.bit_length()
        if size < Fraction(2) ** exponent:
            exponent -= 1
        step = max(exponent - self.digits + 1, self.least)
        whole = round(size / Fraction(2) ** step)  # Fraction rounds halves to even.
        value = math.inf if whole * Fraction(2) ** step > self.high else math.ldexp(whole, step)
        return -value if exact < 0 else value


F32, F64 = Float(32), Float(64)


def negative(x):
    return math.copysign(1, x) < 0


def real(t, op, a, b):
    """`a op b`, rounded once. Only the special cases need IEEE's rules for zeros, infinities and NaN."""
    if math.isnan(a) or math.isnan(b):
        return math.nan
    if op == '-':
        return real(t, '+', a, -b)
    if op == '+':
        if math.isinf(a) or math.isinf(b):
            return math.nan if math.isinf(a) and math.isinf(b) and a != b else a if math.isinf(a) else b
        total = Fraction(a) + Fraction(b)
        if total:
            return t.round(total)
        return -0.0 if negative(a) and negative(b) else 0.0
    sign = -1.0 if negative(a) != negative(b) else 1.0
    if op == '*':
        if math.isinf(a) or math.isinf(b):
            return math.nan if a == 0 or b == 0 else sign * math.inf
        return t.round(Fraction(a) * Fraction(b)) if a and b else sign * 0.0
    if op == '/':
        if math.isinf(a) or b == 0:
            return math.nan if math.isinf(a) and math.isinf(b) or a == b == 0 else sign * math.inf
        return t.round(Fraction(a) / Fraction(b)) if a and not math.isinf(b) else sign * 0.0
    # `%` is C's fmod: exact, with the sign of its left side.
    if math.isinf(a) or b == 0:
        return math.nan
    if math.isinf(b):
        return a
    rest = abs(Fraction(a)) % abs(Fraction(b))
    return math.copysign(float(rest), a)


def fused(t, a, b, c):
    if any(map(math.isnan, (a, b, c))) or math.isinf(a) and b == 0 or math.isinf(b) and a == 0:
        return math.nan
    if any(map(math.isinf, (a, b, c))):
        return real(t, '+', real(F64, '*', a, b), c)
    exact = Fraction(a) * Fraction(b) + Fraction(c)
    if exact:
        return t.round(exact)
    minus = negative(a) != negative(b)
    return -0.0 if minus and negative(c) and (a == 0 or b == 0 or c == 0) else 0.0


def root(t, x):
    if math.isnan(x) or x < 0:
        return math.nan
    if x == 0 or math.isinf(x):
        return x
    # Enough bits that the inexact tail only marks which side of a midpoint the root is on.
    exact = Fraction(x)
    scale = 4 ** (t.digits + 2 + max(0, exact.denominator.bit_length() - exact.numerator.bit_length()) // 2 + 1)
    n = exact.numerator * scale // exact.denominator
    whole = math.isqrt(n)
    sticky = whole * whole != n or exact.numerator * scale % exact.denominator != 0
    return t.round(Fraction(2 * whole + sticky, 2 * math.isqrt(scale)))


def whole(x, how):
    """The rounding functions keep an infinity, a NaN, a zero and the sign (lib/std/math)."""
    if not math.isfinite(x) or x == 0:
        return x
    exact = Fraction(x)
    n = {'floor': math.floor, 'ceil': math.ceil, 'trunc': math.trunc, 'round_even': round,
         'round': lambda v: math.trunc(v + (Fraction(1, 2) if v > 0 else Fraction(-1, 2)))}[how](exact)
    return math.copysign(float(n), x)


def to_integer(u, x):
    """`U(x)` drops the fraction; a value `U` can't hold fails (docs/types.md "Conversions")."""
    if not math.isfinite(x) or not u.holds(math.trunc(x)):
        raise Fault('conversion out of range', u.name)
    return math.trunc(x)


def smallest(a, b):
    """lib/std/math: a NaN wins, and `a` on a tie."""
    return a if math.isnan(a) or not math.isnan(b) and not b < a else b


def largest(a, b):
    return a if math.isnan(a) or not math.isnan(b) and a > b else b


def reals(t, rng):
    tiny, one = 2.0 ** t.least, 1.0
    near = [0.0, -0.0, one, -one, 0.5, -0.5, 1.5, 2.5, -2.5, 0.1 if t is F64 else t.round(Fraction(0.1)), 3.0, -7.25,
            tiny, -tiny, 2.0 ** (t.least + t.digits - 1), t.high, -t.high, math.inf, -math.inf, math.nan,
            2.0 ** (t.digits - 1) - 0.5, 2.0 ** t.digits + 2, math.nextafter(0.5, 0) if t is F64 else 0.5 - 2.0 ** -25]
    while len(near) < 30:
        x = t.unpack(rng.getrandbits(t.bits))
        if math.isfinite(x):
            near.append(x)
    return near


def borders(u, t):
    """Values of `t` on either side of the integer type's limits, and with a fraction to drop."""
    found = set()
    for limit in (u.low, u.high, 0):
        for step in (-2, -1, 0, 1, 2):
            x = t.round(Fraction(limit + step)) if limit + step else 0.0
            found |= {x, t.unpack(t.pack(x) + 1), *([t.unpack(t.pack(x) - 1)] if x else [])}
            if (half := Fraction(limit + step) + Fraction(1, 2)) == Fraction(t.round(half)):
                found.add(t.round(half))
    return sorted(found)


def float_operations(t, rng):
    values = reals(t, rng)
    pairs = tuple((a, b) for a in values for b in values)
    singles = tuple((a, 0.0) for a in values)

    def bits(text):
        # A NaN's payload is unspecified, so each prints as one word.
        return (f'let r: {t.name} = {text}', 'if math::is_nan(r) {', '    return null', '}',
                f'return u64({t.name}.to_bits(r))' if t is F32 else 'return f64.to_bits(r)')

    def shown(x):
        return None if math.isnan(x) else t.pack(x)

    for op in ('+', '-', '*', '/', '%'):
        yield Operation(bits(f'a {op} b'), lambda a, b, op=op: shown(real(t, op, a, b)), pairs, f'a {op} b')
        for k in (2.0, -0.5, 3.0, 10.0):
            yield Operation(bits(f'a {op} {k}'), lambda a, b, op=op, k=k: shown(real(t, op, a, k)), singles, f'a {op} {k}')
    for op in COMPARE:
        ordered = lambda a, b, op=op: {'==': a == b, '!=': a != b, '<': a < b, '<=': a <= b, '>': a > b, '>=': a >= b}[op]
        yield Operation((f'return u64(a {op} b)',), ordered, pairs, f'a {op} b')
        yield Operation((f'if a {op} b {{', '    return 3', '}', 'return 5'),
                        lambda a, b, f=ordered: 3 if f(a, b) else 5, pairs, f'if a {op} b')
        yield Operation((f'if !(a {op} b) {{', '    return 3', '}', 'return 5'),
                        lambda a, b, f=ordered: 5 if f(a, b) else 3, pairs, f'if !(a {op} b)')
    for name, model in (('min', smallest), ('max', largest)):
        yield Operation(bits(f'math::{name}(a, b)'), lambda a, b, f=model: shown(f(a, b)), pairs, name)
    yield Operation(bits('math::copysign(a, b)'),
                    lambda a, b: shown(math.copysign(a, b)), tuple(p for p in pairs if not math.isnan(p[1])), 'copysign')
    for c in ('b', '-a', '1.0'):
        yield Operation(bits(f'math::fma(a, b, {c})'),
                        lambda a, b, c=c: shown(fused(t, a, b, {'b': b, '-a': -a, '1.0': 1.0}[c])), pairs, f'fma(a, b, {c})')
    yield Operation(bits('-a'), lambda a, b: shown(-a), singles, '-a')
    yield Operation(bits('math::abs(a)'), lambda a, b: shown(abs(a)), singles, 'abs')
    yield Operation(bits('math::sqrt(a)'), lambda a, b: shown(root(t, a)), singles, 'sqrt')
    for how in ('floor', 'ceil', 'trunc', 'round', 'round_even'):
        yield Operation(bits(f'math::{how}(a)'), lambda a, b, how=how: shown(whole(a, how)), singles, how)
    for u in INTS:
        near = tuple((x, 0.0) for x in [*borders(u, t), math.inf, math.nan, -0.0])
        direct = f'{u.name}(a)' if u == WORD else f'u64.wrap({u.name}(a))'
        yield Operation((f'return {direct}',), lambda a, b, u=u: to_integer(u, a), near, f'{u.name}(a)')

        def lenient(a, b, u=u):
            try:
                return to_integer(u, a)
            except Fault:
                return None
        yield Operation((f'let r: ?{u.name} = {u.name}.checked(a)', 'if r == null {', '    return null', '}',
                         'return r' if u == WORD else 'return u64.wrap(r)'), lenient, near, f'{u.name}.checked(a)')


def floats(seed=1985):
    rng = random.Random(seed)
    return table('floats', [(t.name, list(float_operations(t, rng))) for t in (F32, F64)],
                 encoded_bits, ('a <= b', 'a < b'))


def encoded_bits(name, x):
    """An operand as its bits, in the word that carries it."""
    return (F32 if name == 'f32' else F64).pack(x) if name[0] == 'f' else WORD.wrap(x)


def conversions(seed=754):
    rng = random.Random(seed)
    families = []
    for t in (*INTS, F32, F64):
        ops = []
        if isinstance(t, Float):
            values = [*reals(t, rng), *(x for u in INTS for x in borders(u, t))]
            if t is F64:
                # Around the midpoint past the largest binary32 value, and between two of its neighbours.
                values += [t.unpack(n) for n in (0x47efffffefffffff, 0x47efffffeffffffe, 0x3ff0000010000000,
                                                 0x3ff0000010000001, 0x3ff0000030000000, 0x3690000000000000,
                                                 0x3690000000000001, 0x47effffff0000000)]
        else:
            values = sorted({*edges(t, rng), *(n for u in INTS for m in (u.low, u.high) for n in (m - 1, m, m + 1) if t.holds(n)),
                             *(n for m in (1 << 24, 1 << 25, 1 << 53, 1 << 54) for n in range(m - 3, m + 4) if t.holds(n))})
        singles = tuple((v, 0) for v in values)
        both = tuple((v, v) for v in values if v == v)
        ops.append(Operation(('return u64(a <= b)',), lambda a, b: a <= b, both, 'a <= b'))
        for u in INTS if isinstance(t, Int) else ():
            if u != t:
                out = (lambda text, u=u: text if u == WORD else f'u64.wrap({text})')

                def strict(a, b, u=u):
                    if not u.holds(a):
                        raise Fault('conversion out of range', u.name)
                    return a
                ops += [Operation((f'return {out(f"{u.name}(a)")}',), strict, singles, f'{u.name}(a)'),
                        Operation((f'return {out(f"{u.name}.wrap(a)")}',), lambda a, b, u=u: u.wrap(a), singles, f'{u.name}.wrap(a)'),
                        Operation((f'let r: ?{u.name} = {u.name}.checked(a)', 'if r == null {', '    return null', '}',
                                   f'return {out("r")}'), lambda a, b, u=u: a if u.holds(a) else None, singles, f'{u.name}.checked(a)')]

        def nearest(f, a):
            if a == 0 or isinstance(a, float) and not math.isfinite(a):
                return float(a)
            return f.round(Fraction(a))

        def narrow(a, b):
            x = nearest(F32, a)
            if math.isinf(x) and not math.isinf(a):
                raise Fault('conversion out of range', 'f32')
            return None if math.isnan(x) else F32.pack(x)
        if t != F32:
            ops.append(Operation(('let r: f32 = f32(a)', 'if math::is_nan(r) {', '    return null', '}',
                                  'return u64(f32.to_bits(r))'), narrow, singles, 'f32(a)'))
        if t != F64:
            ops.append(Operation(('let r: f64 = f64(a)', 'if math::is_nan(r) {', '    return null', '}', 'return f64.to_bits(r)'),
                                 lambda a, b: None if a != a else F64.pack(nearest(F64, a)), singles, 'f64(a)'))
        families.append((t.name, ops))
    return table('conversions', families, encoded_bits, ('u64.wrap(i8(a))', 'u64.wrap(i8.wrap(a))'))


def shortest(t, x):
    """The fewest digits that read back as `x`, the nearest to it among those: (digits, exponent of the first)."""
    exact = Fraction(x)
    top = len(str(exact.numerator)) - len(str(exact.denominator))
    top -= exact < Fraction(10) ** top
    top += exact >= Fraction(10) ** (top + 1)
    for count in itertools.count(1):
        unit = Fraction(10) ** (top - count + 1)
        low = math.floor(exact / unit)
        near = [n for n in (low, low + 1) if n and t.round(n * unit) == x]
        if near:
            n = min(near, key=lambda n: (abs(n * unit - exact), n % 2))
            text = str(n)
            return text.rstrip('0') or '0', top + len(text) - count


def float_text(t, x):
    """design/strings.md: the shortest decimal, digits written out from 1e-4 up to 1e16."""
    if math.isnan(x):
        return 'nan'
    sign = '-' if negative(x) else ''
    if math.isinf(x):
        return sign + 'inf'
    if x == 0:
        return sign + '0.0'
    digits, exponent = shortest(t, abs(x))
    if not -4 <= exponent < 16:  # As Python decides, on the digits written.
        return f'{sign}{digits[0]}{"." + digits[1:] if digits[1:] else ""}e{exponent}'
    if exponent < 0:
        return f'{sign}0.{"0" * (-exponent - 1)}{digits}'
    return f'{sign}{digits[:exponent + 1].ljust(exponent + 1, "0")}.{digits[exponent + 1:] or "0"}'


def fixed_places(x, n):
    """`.n`: to the nearest, a tie to even, from the exact value."""
    if not math.isfinite(x):
        return float_text(F64, x)
    units = str(round(abs(Fraction(x)) * 10 ** n)).rjust(n + 1, '0')
    return ('-' if negative(x) else '') + (units[:-n] + '.' + units[-n:] if n else units)


def display(seed=1996):
    """Numbers as text, and back."""
    rng = random.Random(seed)
    families = []
    for t in (*INTS, F32, F64):
        real_type = isinstance(t, Float)
        if real_type:
            values = [*reals(t, rng), *(x for n in range(-6, 19) for m in (1, 1.5) if math.isfinite(x := t.round(Fraction(m) * Fraction(10) ** n))),
                      *(t.unpack(t.pack(2.0 ** n)) for n in range(-24, 60, 7)), 0.125, 2.675 if t is F64 else 2.5, 1e-4 if t is F64 else 0.25,
                      9999999999999998.0 if t is F64 else 16777216.0]
        else:
            values = edges(t, rng)
        singles = tuple((v, 0) for v in values)
        ops = [Operation(('return "${a} ${b}"',), lambda a, b, t=t: f'{float_text(t, a)} {float_text(t, b)}' if isinstance(t, Float) else f'{a} {b}',
                         tuple(zip(values, reversed(values))), 'a and b')]
        if real_type:
            for n in (0, 1, 2, 5):
                ops.append(Operation((f'return "${{a:.{n}}}"',), lambda a, b, n=n: fixed_places(a, n), singles, f'a:.{n}'))
            ops.append(Operation((f'let r: ?{t.name} = {t.name}.parse("${{a}}")', 'if r == null {', '    return null', '}',
                                  f'return "${{{t.name}.to_bits(r)}}"'),
                                 lambda a, b, t=t: str(t.pack(a)) if math.isfinite(a) else None, singles, 'parse'))
        else:
            for spec, form in ((':>6', '>6'), (':<6', '<6'), (':06', '06')):
                ops.append(Operation((f'return "${{a{spec}}}|"',), lambda a, b, form=form: format(a, form) + '|', singles, f'a{spec}'))
            for spec in ('x', 'X', 'o', 'b') if not t.signed else ():
                ops.append(Operation((f'return "${{a:{spec}}}"',), lambda a, b, spec=spec: format(a, spec), singles, f'a:{spec}'))
            ops.append(Operation((f'let r: ?{t.name} = {t.name}.parse("${{a}}")', 'if r == null {', '    return null', '}',
                                  'return "${r}"'), lambda a, b: str(a), singles, 'parse'))
        families.append((t.name, ops))
    return table('display', families, encoded_bits, (':>6', ':<6'), 'String')


# Programs below run from one seed: splitmix64, written once in Kova and once here.
STREAM = '''struct Stream {
    state: u64,
}

fn (s: mut Stream)->next() u64 {
    s.state +%= 0x9e3779b97f4a7c15
    var z: u64 = s.state
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb
    return z ^ (z >> 31)
}
'''
MIX = '''
fn mix(h: u64, n: u64) u64 {
    return (h ^ n) *% 0x100000001b3
}
'''
SEEDED = '''
fn main(io: std::Io) !std::IoError {
    var input = fs::FileReader.stdin(io)
    let text: String = try input->read_all(4096, io)
    var out: String = ""
    for line in text.lines() {
        let seed: ?u64 = u64.parse(line)
        if seed == null {
            panic("bad seed")
        }
        run(seed, mut out)
    }
    try stdout::print(out, io)
}
'''


class Stream:
    def __init__(self, seed):
        self.state = seed

    def next(self):
        self.state = WORD.wrap(self.state + 0x9e3779b97f4a7c15)
        z = self.state
        z = WORD.wrap((z ^ z >> 30) * 0xbf58476d1ce4e5b9)
        z = WORD.wrap((z ^ z >> 27) * 0x94d049bb133111eb)
        return z ^ z >> 31


def mix(h, n):
    return WORD.wrap((h ^ WORD.wrap(n)) * 0x100000001b3)


@dataclass(frozen=True)
class Array:
    item: object
    length: int

    @property
    def name(self):
        return f'[{self.length}]{self.item.name}'


@dataclass(frozen=True)
class Record:
    name: str
    fields: tuple[tuple[str, object], ...]

    def declare(self, word='struct'):
        return [f'{word} {self.name} {{', *(f'    {name}: {t.name},' for name, t in self.fields), '}', '']


class Bool:
    name = 'bool'


BOOL = Bool()


def scalar(t, n):
    """A value of `t` made from 64 bits, as `made` spells it. Floats hold small whole numbers, so all are exact."""
    if t is BOOL:
        return n & 1 == 1
    return float(n & 0xffff) if isinstance(t, Float) else t.wrap(n)


def made(t, text):
    if t is BOOL:
        return f'({text} & 1) == 1'
    if isinstance(t, Float):
        return f'{t.name}({text} & 0xffff)'
    return text if t == WORD else f'{t.name}.wrap({text})'


def laid(head, items, tail, width=100):
    """On one line if it fits, otherwise an item a line, as the formatter does."""
    pad = ' ' if head.endswith('{') else ''
    line = head + pad + ', '.join(items) + pad + tail
    if len(line) <= width:
        return [line]
    indent = ' ' * (len(head) - len(head.lstrip()))
    return [head, *(f'{indent}    {item},' for item in items), indent + tail]


def leaves(t, place, value):
    """Each scalar in a value: its type, its spelling and the value."""
    if isinstance(t, Record):
        for name, field in t.fields:
            yield from leaves(field, f'{place}.{name}', value[name])
    elif isinstance(t, Array):
        for i in range(t.length):
            yield from leaves(t.item, f'{place}[{i}]', value[i])
    else:
        yield t, place, value


def bits_of(t, text):
    return text if t == WORD else f'{t.name}.to_bits({text})' if t == F64 else f'u64({t.name}.to_bits({text}))' if t == F32 else \
        f'u64({text})' if t is BOOL or not t.signed else f'u64.wrap({text})'


def model_bits(t, value):
    return t.pack(value) if isinstance(t, Float) else WORD.wrap(int(value))


def filled(t, stream):
    if isinstance(t, Record):
        return {name: filled(field, stream) for name, field in t.fields}
    if isinstance(t, Array):
        return [filled(t.item, stream) for _ in range(t.length)]
    return scalar(t, stream.next())


def fill(t):
    """The expression that `filled` models. Operands run left to right (docs/syntax.md "Operators")."""
    if isinstance(t, Record):
        return f's->{t.name.lower()}()'
    if isinstance(t, Array):
        return '[' + ', '.join(fill(t.item) for _ in range(t.length)) + ']'
    return made(t, 's->next()')


def binding(name, t):
    head = f'{name}: {t.name} = '
    return laid(head + '[', [fill(t.item)] * t.length, ']') if isinstance(t, Array) else [head + fill(t)]


def record_functions(t, digested=True):
    """Its declaration, a constructor and a digest of every scalar in it."""
    out = t.declare()
    out += [f'fn (s: mut Stream)->{t.name.lower()}() {t.name} {{', *(line for n, f in t.fields for line in binding(f'    let {n}', f)),
            *laid(f'    return {t.name}{{', [f'{n}: {n}' for n, _ in t.fields], '}'), '}', '']
    if not digested:
        return out
    out += [f'fn (r: {t.name}).digest() u64 {{', '    var h: u64 = 0']
    for name, f in t.fields:
        if isinstance(f, Record):
            out.append(f'    h = mix(h, r.{name}.digest())')
        elif isinstance(f, Array):
            inner = 'x.digest()' if isinstance(f.item, Record) else bits_of(f.item, 'x')
            out += [f'    for x in r.{name} {{', f'        h = mix(h, {inner})', '    }']
        else:
            out.append(f'    h = mix(h, {bits_of(f, f"r.{name}")})')
    return [*out, '    return h', '}', '']


def digest(t, value):
    if not isinstance(t, Record):
        return model_bits(t, value)
    h = 0
    for name, f in t.fields:
        for item, v in ((f.item, v) for v in value[name]) if isinstance(f, Array) else ((f, value[name]),):
            h = mix(h, digest(item, v))
    return h


SCALARS = (*INTS, F32, F64, BOOL)


def seeded(name, body, model, seeds, edit, imports=HEADER):
    source = imports.replace('import std::math\n', '') + STREAM + (MIX if any('mix(' in line for line in body) else '') + '\n' + '\n'.join(body) + '\n' + SEEDED
    expected, labels = [], []
    for seed in seeds:
        rows = model(seed)
        expected += [text + '\n' for text, _ in rows]
        labels += [f'seed {seed}: {label}' for _, label in rows]
    return Program(name, source, (Launch(''.join(f'{seed}\n' for seed in seeds).encode(), ''.join(expected).encode(),
                                         labels=tuple(labels)),), edit)


def carried(seed=1989):
    """Records and calls of many shapes: every value must arrive where its declaration says, and copies stay apart."""
    rng = random.Random(seed)
    records = []
    for i in range(10):
        fields = []
        for j in range(rng.choice((1, 2, 3, 5, 9, 17, 40))):
            t = rng.choice(SCALARS) if rng.random() < 0.75 or not records else rng.choice(records[-3:])
            if rng.random() < 0.25:
                t = Array(t, rng.choice((1, 2, 3, 7)))
            fields.append((f'm{j}', t))
        records.append(Record(f'R{i}', tuple(fields)))
    body = [line for t in records for line in record_functions(t)]
    steps = []  # Each appends its rows to the model's output.
    run = ['fn run(seed: u64, out: mut String) {', '    var stream = Stream{ state: seed }', '    let s: mut Stream = mut stream']
    for i in range(24):
        # A record can't come first: the checker asks for a method then.
        params = (rng.choice(SCALARS), *(rng.choice(records) if rng.random() < 0.2 else rng.choice(SCALARS)
                                         for _ in range(rng.choice((0, 3, 5, 6, 8, 13, 22, 32)))))
        order = rng.sample(range(len(params)), len(params))
        t = rng.choice(records)
        body += [*laid(f'fn call{i}(', [*(f'p{n}: {p.name}' for n, p in enumerate(params)), f'r: {t.name}'], f') {t.name} {{'),
                 '    var h: u64 = 1']
        for n in order:
            text = f'p{n}.digest()' if isinstance(params[n], Record) else bits_of(params[n], f'p{n}')
            body.append(f'    h = mix(h, {text})')
        # The result is the last argument with one scalar replaced by the digest of the others.
        spots = list(leaves(t, 'q', filled(t, Stream(0))))
        spot, place, _ = rng.choice(spots)
        body += [f'    var q: {t.name} = r', f'    {place} = {made(spot, "h")}', '    return q', '}', '']
        run += [f'    let r{i}: {t.name} = s->{t.name.lower()}()',
                *laid(f'    let q{i}: {t.name} = call{i}(', [*map(fill, params), f'r{i}'], ')'),
                f'    out->append("${{q{i}.digest()}} ${{r{i}.digest()}}\\n")']
        steps.append((i, params, order, t, place, spot))
    body += [*run, '}']

    def model(seed):
        s, rows = Stream(seed), []
        for i, params, order, t, place, spot in steps:
            r = filled(t, s)
            args = [filled(p, s) for p in params]
            h = 1
            for n in order:
                h = mix(h, digest(params[n], args[n]))
            q = replaced(r, place, scalar(spot, h))
            rows.append((f'{digest(t, q)} {digest(t, r)}', f'call{i} with {len(params) + 1} arguments: result and argument'))
        return rows
    return seeded('carried', body, model, (0, 1, 2026, WORD.high),
                  ('${q3.digest()} ${r3.digest()}', '${r3.digest()} ${q3.digest()}'))


def replaced(value, place, new):
    """A copy of `value` with the scalar at `q.a[1].b` replaced."""
    value = copy.deepcopy(value)
    keys = [int(k) if k.isdigit() else k for k in re.findall(r'\w+', place)[1:]]
    holder = value
    for key in keys[:-1]:
        holder = holder[key]
    holder[keys[-1]] = new
    return value


def c_layouts(seed=1978):
    """`export struct` has C's layout (docs/c-abi.md). Python's ctypes says where the host's C compiler puts each field."""
    rng = random.Random(seed)
    native = {t: getattr(ctypes, f'c_{"" if t.signed else "u"}int{t.bits}') for t in INTS}
    native |= {F32: ctypes.c_float, F64: ctypes.c_double, BOOL: ctypes.c_bool}
    records, body, run = [], [], []
    for i in range(10):
        fields = [(f'm{j}', rng.choice(records) if records and rng.random() < 0.25 else rng.choice(SCALARS))
                  for j in range(rng.choice((1, 2, 3, 5, 8, 13)))]
        t = Record(f'C{i}', tuple(fields))
        native[t] = type(t.name, (ctypes.Structure,), {'_fields_': [(name, native[f]) for name, f in fields]})
        records.append(t)

    def offsets(t, base=0):
        if not isinstance(t, Record):
            yield from range(base, base + ctypes.sizeof(native[t]))
            return
        for name, f in t.fields:
            yield from offsets(f, base + getattr(native[t], name).offset)

    def encoded(t, value):
        """The value's bytes, leaving out the padding, whose contents nothing fixes."""
        if isinstance(t, Record):
            return b''.join(encoded(f, value[name]) for name, f in t.fields)
        return model_bits(t, value).to_bytes(8, 'little')[:ctypes.sizeof(native[t])]

    for i, t in enumerate(records):
        size = ctypes.sizeof(native[t])
        places = [str(at + size * k) for k in range(3) for at in offsets(t)]
        lines = record_functions(t, digested=False)
        lines[0] = 'export ' + lines[0]
        body += [*laid(f'const OFFSETS_{i}: [_]usize = [', places, ']'), '', *lines,
                 f'fn (s: mut Stream)->bytes{i}() u64 {{', f'    var xs: [3]{t.name} = [{", ".join([fill(t)] * 3)}]',
                 f'    let raw: Ptr<u8> = ptr::cast(ptr::of(mut xs[0]))',
                 f'    let bytes: List<u8> = ptr::read_bytes(raw, {3 * size})', '    var h: u64 = 0',
                 f'    for at in OFFSETS_{i} {{', '        h = mix(h, u64(bytes[at]))', '    }', '    return h', '}', '']
        run.append(f'    out->append("${{s->bytes{i}()}}\\n")')
    body += ['fn run(seed: u64, out: mut String) {', '    var stream = Stream{ state: seed }',
             '    let s: mut Stream = mut stream', *run, '}']

    def model(seed):
        s, rows = Stream(seed), []
        for t in records:
            h = 0
            for value in [filled(t, s) for _ in range(3)]:
                for byte in encoded(t, value):
                    h = mix(h, byte)
            rows.append((str(h), f'bytes of [3]{t.name}: {", ".join(f.name for _, f in t.fields)}'))
        return rows
    return seeded('c_layouts', body, model, (0, 3, WORD.high), ('bytes[at]', 'bytes[at / 2]'),
                  HEADER.replace('import std::stdout', 'import std::ptr\nimport std::stdout'))


CELL = Record('Cell', (('a', Int(32, False)), ('b', Array(Int(16, False), 3)), ('c', Int(8, True))))
BOARD = Record('Board', (('x', WORD), ('one', CELL), ('row', Array(CELL, 4)), ('two', CELL)))
PLACES = """fn (c: mut Cell)->stir(n: u32) u32 {
    c.a = (c.a ^ n) *% 31
    c.b[usize(n % 3)] +%= 7
    return c.a
}

fn (b: mut Board)->pick(n: u64) mut Cell in b {
    if n % 5 == 4 {
        return b.two
    }
    return b.row[usize(n % 4)]
}

fn (b: mut Board)->find(n: u64) ?mut u16 in b {
    if n % 3 == 0 {
        return null
    }
    return b.row[usize(n % 4)].b[usize(n % 3)]
}

fn add_to(xs: mut []u16, n: u16) {
    for x in mut xs {
        x.* +%= n
    }
}

fn double(n: mut u32) {
    n.* *%= 2
}
"""


def places(seed=1812):
    """Writes through every kind of place, against plain Python objects. A place names storage; a value copies it."""
    rng = random.Random(seed)
    u16, u32 = Int(16, False), Int(32, False)
    body = [*record_functions(CELL), *record_functions(BOARD), *PLACES.splitlines(), '']
    blocks = []

    def cell(n):
        """A path to a Cell, and the object it names."""
        kind = rng.randrange(4)
        if kind == 0:
            return 'b.one', lambda b, v: b['one']
        if kind == 1:
            return 'b.two', lambda b, v: b['two']
        k = rng.randrange(4)
        if kind == 2:
            return f'b.row[{k}]', lambda b, v: b['row'][k]
        return f'b.row[usize({n} % 4)]', lambda b, v: b['row'][v[n] % 4]

    def statement():
        """Lines that use the operands `n` and `m`, and the same step on the model's board."""
        place, at = cell('n')
        other, there = cell('m')
        k, kind = rng.randrange(3), rng.randrange(13)
        if kind == 0:
            def step(b, v):
                at(b, v)['b'][v['m'] % 3] = v['n'] & 0xffff
            return [f'{place}.b[usize(m % 3)] = u16.wrap(n)'], step
        if kind == 1:
            def step(b, v):
                c = at(b, v)
                c['a'] = u32.wrap(c['a'] + v['m'])
                c['c'] = Int(8, True).wrap(c['c'] - v['n'])
            return [f'let c: mut Cell = mut {place}', 'c.a +%= u32.wrap(m)', 'c.c -%= i8.wrap(n)'], step
        if kind == 2:  # A copy of plain data keeps its value when the original changes.
            def step(b, v):
                kept = copy.deepcopy(at(b, v))
                at(b, v)['a'] = u32.wrap(v['m'])
                at(b, v)['b'][k] = 9
                b['x'] = mix(b['x'], digest(CELL, kept))
            return [f'let kept: Cell = {place}', f'{place}.a = u32.wrap(m)', f'{place}.b[{k}] = 9', 'b.x = mix(b.x, kept.digest())'], step
        if kind == 3:  # Assignment copies the whole value, also onto itself.
            def step(b, v):
                new = copy.deepcopy(there(b, v))
                at(b, v).clear()
                at(b, v).update(new)
            return [f'let from: Cell = {other}', f'{place} = from'], step
        if kind == 4:
            def step(b, v):
                b['x'] ^= stirred(at(b, v), v['m'] & 0xffffffff)
            return [f'let got: u32 = {place}->stir(u32.wrap(m))', 'b.x ^= u64(got)'], step
        if kind == 5:
            def step(b, v):
                c = picked(b, v['n'])
                c['b'][k] ^= 0x55
                stirred(c, v['m'] & 0xffffffff)
            return ['let c: mut Cell = mut b->pick(n)', f'c.b[{k}] ^= 0x55', 'c->stir(u32.wrap(m))'], step
        if kind == 6:
            def step(b, v):
                n = v['n']
                if n % 3:
                    row = b['row'][n % 4]['b']
                    row[n % 3] = u16.wrap(row[n % 3] + 3) ^ v['m'] & 0xffff
                else:
                    b['x'] = WORD.wrap(b['x'] + 1)
            return ['let found: ?mut u16 = mut b->find(n)', 'if found != null {', '    found.* +%= 3', '    found.* ^= u16.wrap(m)',
                    '} else {', '    b.x +%= 1', '}'], step
        if kind == 7:
            def step(b, v):
                c = at(b, v)
                c['b'][k:] = [u16.wrap(x + v['m']) for x in c['b'][k:]]
            return [f'add_to(mut {place}.b[{k}..], u16.wrap(m))'], step
        if kind == 8:
            def step(b, v):
                at(b, v)['a'] = u32.wrap(2 * at(b, v)['a'])
            return [f'double(mut {place}.a)'], step
        if kind == 9:
            def step(b, v):
                for i, c in enumerate(b['row']):
                    c['a'] = u32.wrap(c['a'] ^ v['n'])
                    if c['a'] % 2 == 1:
                        continue
                    c['b'][k] = i
            return ['for i, c in mut b.row {', '    c.a ^= u32.wrap(n)', '    if c.a % 2 == 1 {', '        continue', '    }',
                    f'    c.b[{k}] = u16(i)', '}'], step
        if kind == 10:  # Two fields are two places.
            def step(b, v):
                b['one'], b['two'] = b['two'], b['one']
                b['one']['a'] = 1
            return ['mem::swap(mut b.one, mut b.two)', 'b.one.a = 1'], step
        if kind == 11:
            def step(b, v):
                old = copy.deepcopy(at(b, v))
                at(b, v).update(a=u32.wrap(v['n']), b=[1, u16.wrap(v['m']), 3], c=-1)
                b['x'] = mix(b['x'], digest(CELL, old))
            return [*laid('let old: Cell = mem::replace(',
                          [f'mut {place}', 'Cell{ a: u32.wrap(n), b: [1, u16.wrap(m), 3], c: -1 }'], ')', 96),
                    'b.x = mix(b.x, old.digest())'], step

        # The left side's index runs before the right side (docs/syntax.md "Operators").
        def step(b, v):
            index, value = v['s'].next(), v['s'].next()
            b['row'][index % 4]['b'][k] = value & 0xffff
        return [f'b.row[usize(s->next() % 4)].b[{k}] = u16.wrap(s->next())'], step

    def stirred(c, n):
        c['a'] = u32.wrap((c['a'] ^ n) * 31)
        c['b'][n % 3] = u16.wrap(c['b'][n % 3] + 7)
        return c['a']

    def picked(b, n):
        return b['two'] if n % 5 == 4 else b['row'][n % 4]

    run = ['fn run(seed: u64, out: mut String) {', '    var stream = Stream{ state: seed }', '    let s: mut Stream = mut stream',
           '    var board: Board = s->board()']
    for i in range(60):
        steps = [statement() for _ in range(rng.choice((1, 2, 4)))]
        parts = []
        body += [f'fn (b: mut Board)->step{i}(s: mut Stream) {{', '    b.x +%= s->next()']
        for n, (lines, _) in enumerate(steps):
            # A parameter that nothing reads is a warning, so each part takes the operands its lines name.
            used = [name for name in 'nms' if re.search(rf'\b{name}\b', '\n'.join(lines))]
            types = {'n': 'u64', 'm': 'u64', 's': 'mut Stream'}
            body += [*(f'    let {name}{n}: u64 = s->next()' for name in 'nm' if name in used),
                     f'    b->part{i}_{n}({", ".join("mut s" if name == "s" else f"{name}{n}" for name in used)})']
            parts += [f'fn (b: mut Board)->part{i}_{n}({", ".join(f"{name}: {types[name]}" for name in used)}) {{',
                      *('    ' + text for text in lines), '}', '']
        body += ['}', '', *parts]
        run += [f'    board->step{i}(mut s)', '    out->append("${board.digest()}\\n")']
        blocks.append([(step, [name for name in 'nm' if re.search(rf'\b{name}\b', '\n'.join(lines))]) for lines, step in steps])
    body += [*run, '}']

    def model(seed):
        s = Stream(seed)
        b, rows = filled(BOARD, s), []
        for i, steps in enumerate(blocks):
            b['x'] = WORD.wrap(b['x'] + s.next())
            for step, used in steps:
                step(b, {'s': s} | {name: s.next() for name in used})
            rows.append((str(digest(BOARD, b)), f'the board after step{i}'))
        return rows
    return seeded('places', body, model, (0, 5, 77, WORD.high), ('return b.two', 'return b.one'),
                  HEADER.replace('import std::math', 'import std::math\nimport std::mem'))


OWNERS = """struct Tag implements std::Cleanup {
    id: u32,
    log: Ptr<u32>,
}

fn note(log: Ptr<u32>, n: u32) {
    let count: u32 = ptr::read(log) + 1
    if count == 4096 {
        panic("full log")
    }
    ptr::write(log, count)
    ptr::write(ptr::add(log, usize(count)), n)
}

// Every value's making and dropping is logged: 3n and 3n + 1. A look at it is 3n + 2.
fn tag(id: u32, log: Ptr<u32>) Tag {
    note(log, id * 3)
    return Tag{ id: id, log: log }
}

fn (t: mut Tag)->note(n: u32) {
    let count: u32 = ptr::read(t.log) + 1
    if count == 4096 {
        panic("full log")
    }
    ptr::write(t.log, count)
    ptr::write(ptr::add(t.log, usize(count)), n)
}

fn (t: mut Tag)->cleanup() {
    t->note((t.id * 3) + 1)
}

fn (t: Tag).look(log: Ptr<u32>) {
    note(log, (t.id * 3) + 2)
}

struct Pair {
    a: Tag,
    b: Tag,
}

fn (p: Pair).look(log: Ptr<u32>) {
    p.a.look(log)
    p.b.look(log)
}

struct Guard implements std::Cleanup {
    id: u32,
    first: Tag,
    rest: Pair,
}

fn (g: mut Guard)->cleanup() {
    g.first->note((g.id * 3) + 1)
}

fn (g: Guard).look(log: Ptr<u32>) {
    g.first.look(log)
    g.rest.look(log)
}

struct Two {
    items: [2]Tag,
}

fn (t: Two).look(log: Ptr<u32>) {
    for x in t.items {
        x.look(log)
    }
}

struct Many {
    items: List<Tag>,
}

fn (m: Many).look(log: Ptr<u32>) {
    for x in m.items {
        x.look(log)
    }
}

struct Maybe {
    tag: ?Tag,
}

fn (m: Maybe).look(log: Ptr<u32>) {
    if m.tag != null {
        m.tag.look(log)
    }
}

enum Choice {
    Empty,
    One {
        only: Tag,
    },
    Both {
        first: Pair,
        last: Tag,
    },
}

fn (c: Choice).look(log: Ptr<u32>) {
    match c {
        Choice.Empty => {}
        Choice.One => c.only.look(log)
        Choice.Both => {
            c.last.look(log)
            c.first.look(log)
        }
    }
}

fn guard(id: u32, log: Ptr<u32>) Guard {
    let first: Tag = tag(id + 1, log)
    return Guard{ id: id, first: own first, rest: Pair{ a: tag(id + 2, log), b: tag(id + 3, log) } }
}

fn pair(id: u32, log: Ptr<u32>) Pair {
    return Pair{ a: tag(id, log), b: tag(id + 1, log) }
}

fn both(id: u32, log: Ptr<u32>) Choice {
    return Choice.Both{
        first: Pair{ a: tag(id, log), b: tag(id + 1, log) },
        last: tag(id + 2, log),
    }
}

enum Oops implements std::Error {
    Bad,
}

fn check(bad: bool) !Oops {
    if bad {
        return Oops.Bad
    }
}

fn bit(flags: u64, n: u64) bool {
    return ((flags >> n) & 1) == 1
}
"""


class Leave(Exception):
    """A `break`, `continue`, `return` or failed `try` on its way out."""


class Owned:
    """A value: its own identity if it has a cleanup, and the owners inside it in the order they are dropped."""
    def __init__(self, parts=(), id=None, kind=''):
        self.id, self.parts, self.kind = id, list(parts), kind


class Machine:
    """docs/ownership.md "Cleanup": a scope's locals last declared first; a value's own cleanup before its fields; fields
    in declaration order; items first to last. A moved value isn't dropped."""
    def __init__(self, flags):
        self.flags, self.log, self.slots, self.scopes = flags, [], {}, []

    def bit(self, n):
        return self.flags >> n & 1 == 1

    def drop(self, value):
        if value is not None:
            if value.id is not None:
                self.log.append(value.id * 3 + 1)
            for part in value.parts:
                self.drop(part)

    def look(self, value):
        parts = value.parts
        if value.kind == 'Both':  # Its `look` reads the last field first.
            parts = parts[::-1]
        if value.kind == 'Tag':
            self.log.append(value.id * 3 + 2)
        for part in parts:
            self.look(part)

    def block(self, steps):
        scope = []
        self.scopes.append(scope)
        try:
            for step in steps:
                step(self)
        finally:
            self.scopes.pop()
            for name in reversed(scope):
                self.drop(self.slots.pop(name))

    def bind(self, name, value):
        self.scopes[-1].append(name)
        self.slots[name] = value

    def take(self, name):
        value, self.slots[name] = self.slots[name], None
        return value


class Owners:
    """Writes one function and the steps that model it."""
    KINDS = ('Tag', 'Pair', 'Guard', 'Two', 'Many', 'Maybe', 'Choice')

    def __init__(self, rng, number):
        self.rng, self.number, self.count, self.written, self.bits = rng, number, 0, set(), 0
        self.spent = set()  # The kinds a statement passes on with `own`.

    def flag(self):
        self.bits += 1
        return (self.bits - 1) % 64

    def fresh(self):
        self.count += 1
        return self.count

    def new(self, kind):
        """An expression that makes a value, and the function that models it."""
        if kind == 'Tag':
            id = self.number * 1000 + self.fresh()

            def make(m):
                m.log.append(id * 3)
                return Owned(id=id, kind='Tag')
            return f'tag({id}, log)', make

        def several(kinds, form, id=None, name=kind):
            made = [self.new(k) for k in kinds]
            return form.format(*(text for text, _ in made)), lambda m: Owned([f(m) for _, f in made], id, name)
        if kind == 'Pair':
            return several(('Tag', 'Tag'), 'Pair{{ a: {}, b: {} }}')
        if kind == 'Guard':
            return self.helped(kind, 4)
        if kind == 'Two':
            return several(('Tag', 'Tag'), 'Two{{ items: [{}, {}] }}')
        if kind == 'Many':
            n = self.rng.randrange(1, 3)
            return several(('Tag',) * n, 'Many{{ items: List<Tag>.from([' + ', '.join(['{}'] * n) + ']) }}')
        if kind == 'Maybe':
            return several(('Tag',), 'Maybe{{ tag: {} }}') if self.rng.random() < 0.7 else ('Maybe{ tag: null }', lambda m: Owned(kind='Maybe'))
        which = self.rng.randrange(3)
        if which == 0:
            return 'Choice.Empty', lambda m: Owned(kind='Empty')
        if which == 1:
            return several(('Tag',), 'Choice.One{{ only: {} }}', name='One')
        return self.helped('both', 3)

    def pair(self, _):
        return self.helped('pair', 2)

    def helped(self, kind, count):
        """`guard`, `both` and `pair` take the first of the consecutive names their parts get, in field order."""
        base = self.number * 1000 + self.count + 1
        self.count += count

        def make(m):
            tags = [Owned(id=base + i, kind='Tag') for i in range(count)]
            if kind == 'Guard':
                m.log += [3 * (base + i) for i in (1, 2, 3)]
                return Owned([tags[1], Owned(tags[2:], kind='Pair')], base, kind)
            m.log += [3 * (base + i) for i in range(count)]
            if kind == 'pair':
                return Owned(tags, kind='Pair')
            return Owned([Owned(tags[:2], kind='Pair'), tags[2]], kind='Both')
        return f'{kind.lower()}({base}, log)', make

    def block(self, names, depth, loop, fixed=frozenset()):
        """Some statements. `names` maps each live local to its kind; one in `fixed` lies outside a loop, so can't move."""
        lines, steps, names = [], [], dict(names)
        outer = set(names)
        moved = set()
        for _ in range(self.rng.randrange(2, 6)):
            text, step = self.statement(names, depth, loop, fixed, moved)
            lines += text
            steps.append(step)
        return lines, steps, moved & outer

    def choose(self, names, kinds=KINDS, fixed=()):
        found = sorted(n for n, k in names.items() if k in kinds and n not in fixed)
        return self.rng.choice(found) if found else None

    def statement(self, names, depth, loop, fixed, moved):
        rng = self.rng
        kind = rng.choice(('local', 'local', 'assign', 'spend', 'maybe spend', 'if', 'for', 'leave', 'try', 'field', 'replace',
                           'push', 'pop', 'temporary', 'match', 'swap', 'part', 'clear'))
        if kind == 'assign' and (v := self.choose(names)):
            self.written.add(v)
            text, make = self.new(names[v])

            def step(m):
                new = make(m)
                old, m.slots[v] = m.slots[v], new
                m.drop(old)
            return [f'{v} = {text}'], step
        if kind in ('spend', 'maybe spend') and (v := self.choose(names, fixed=fixed)):
            id = self.number * 1000 + self.fresh()
            n = self.flag()

            def spend(m):
                value = m.take(v)
                m.log.append(id * 3)  # The callee makes a tag of its own after it has taken the value.
                m.look(value)
                m.log.append(id * 3 + 1)
                m.drop(value)
            self.spent.add(names[v])
            del names[v]
            moved.add(v)
            if kind == 'spend':
                return [f'(own {v}).spend({id}, log)'], spend
            return [f'if bit(flags, {n}) {{', f'    (own {v}).spend({id}, log)', '}'], lambda m: spend(m) if m.bit(n) else None
        if kind == 'if' and depth < 3:
            n = self.flag()
            yes, yes_steps, gone = self.block(names, depth + 1, loop, fixed)
            no, no_steps, also = self.block(names, depth + 1, loop, fixed)
            for v in gone | also:
                names.pop(v, None)
                moved.add(v)
            return ([f'if bit(flags, {n}) {{', *('    ' + x for x in yes), '} else {', *('    ' + x for x in no), '}'],
                    lambda m: m.block(yes_steps if m.bit(n) else no_steps))
        if kind == 'for' and depth < 3:
            body, body_steps, _ = self.block(names, depth + 1, True, frozenset(names))
            passes = rng.randrange(1, 4)

            def step(m):
                for _ in range(passes):
                    try:
                        m.block(body_steps)
                    except Leave as leave:
                        if leave.args[0] == 'break':
                            break
                        if leave.args[0] != 'continue':
                            raise
            return [f'for _ in 0..<{passes} {{', *('    ' + x for x in body), '}'], step
        if kind == 'leave':
            n = self.flag()
            how = rng.choice(('break', 'continue', 'return')) if loop else 'return'
            text, make = self.new('Tag') if how == 'return' else ('', None)

            def step(m):
                if m.bit(n):
                    raise Leave(how, make and make(m))
            return [f'if bit(flags, {n}) {{', f'    {how} {text}'.rstrip(), '}'], step
        if kind == 'try':
            n = self.flag()

            def step(m):
                if m.bit(n):
                    raise Leave('error', None)
            return [f'try check(bit(flags, {n}))'], step
        if kind == 'field' and (v := self.choose(names, ('Pair',))):
            self.written.add(v)
            k = rng.randrange(2)
            text, make = self.new('Tag')

            def step(m):
                new = make(m)
                old, m.slots[v].parts[k] = m.slots[v].parts[k], new
                m.drop(old)
            return [f'{v}.{"ab"[k]} = {text}'], step
        if kind == 'replace' and (v := self.choose(names, ('Two',))):
            self.written.add(v)
            k, name = rng.randrange(2), f'v{self.fresh()}'
            text, make = self.new('Tag')
            names[name] = 'Tag'

            def step(m):
                new = make(m)
                old, m.slots[v].parts[k] = m.slots[v].parts[k], new
                m.bind(name, old)
                m.look(old)
            return [f'\0{name}\0 {name}: Tag = mem::replace(mut {v}.items[{k}], {text})', f'{name}.look(log)'], step
        if kind in ('push', 'pop', 'clear') and (v := self.choose(names, ('Many',))):
            self.written.add(v)
            if kind == 'push':
                text, make = self.new('Tag')
                return [f'{v}.items->push({text})'], lambda m: m.slots[v].parts.append(make(m))
            if kind == 'clear':
                def step(m):
                    items, m.slots[v].parts = m.slots[v].parts, []
                    for item in items:
                        m.drop(item)
                return [f'{v}.items->clear()'], step
            name = f'v{self.fresh()}'
            names[name] = 'Maybe'

            def step(m):
                items = m.slots[v].parts
                m.bind(name, Owned([items.pop()] if items else [], kind='Maybe'))
                m.look(m.slots[name])
            return [f'\0{name}\0 {name} = Maybe{{ tag: {v}.items->pop() }}', f'{name}.look(log)'], step
        if kind == 'temporary':  # Dropped at the end of its statement.
            # A call makes the value. Today a literal lent where it is written drops its parts last to first, against
            # design/memory.md's order; a Pair written here in place of the call shows it.
            text, make = rng.choice((self.new, self.new, self.pair))(rng.choice(('Tag', 'Guard')))

            def step(m):
                value = make(m)
                m.look(value)
                m.drop(value)
            return [f'{text}.look(log)'], step
        if kind == 'match':  # The value a `match` is on lives until the `match` ends (design/memory.md).
            text, make = self.new('Choice')
            a, b = (self.number * 1000 + self.fresh() for _ in range(2))

            def step(m):
                value = make(m)
                if value.kind != 'Empty':
                    m.log.append(3 * (a if value.kind == 'One' else b))
                m.drop(value)
            return [f'match {text} {{', '    Choice.Empty => {}', f'    Choice.One => note(log, {3 * a})',
                    f'    Choice.Both => note(log, {3 * b})', '}'], step
        if kind == 'swap' and (v := self.choose(names)) and (w := self.choose({n: k for n, k in names.items() if n != v}, (names[v],))):
            self.written |= {v, w}

            def step(m):
                m.slots[v], m.slots[w] = m.slots[w], m.slots[v]
            return [f'mem::swap(mut {v}, mut {w})'], step
        if kind == 'part' and (v := self.choose(names, ('Pair',), fixed)):  # The other field is still dropped with its scope.
            k, id = rng.randrange(2), self.number * 1000 + self.fresh()
            self.spent.add('Tag')
            del names[v]
            moved.add(v)

            def step(m):
                part, m.slots[v].parts[k] = m.slots[v].parts[k], None
                m.log.append(id * 3)
                m.look(part)
                m.log.append(id * 3 + 1)
                m.drop(part)
            return [f'(own {v}.{"ab"[k]}).spend({id}, log)'], step
        shape, name = rng.choice(self.KINDS), f'v{self.fresh()}'
        text, make = self.new(shape)
        names[name] = shape

        def step(m):
            m.bind(name, make(m))
            m.look(m.slots[name])
        return [f'\0{name}\0 {name}{": " + shape if text[0].islower() else ""} = {text}', f'{name}.look(log)'], step

    def function(self):
        lines, steps, _ = self.block({}, 0, False)

        def first(m):
            if m.bit(63) and m.bit(62):
                raise Leave('error', None)
        lines.insert(0, 'try check(bit(flags, 63) && bit(flags, 62))')
        steps.insert(0, first)
        text, make = self.new('Tag')

        def last(m):
            raise Leave('return', make(m))
        body = '\n'.join([f'fn case{self.number}(flags: u64, log: Ptr<u32>) Tag!Oops {{', *('    ' + x for x in lines), f'    return {text}', '}', ''])
        body = re.sub(r'\0(\w+)\0', lambda name: 'var' if name[1] in self.written else 'let', body)

        def model(flags):
            m = Machine(flags)
            try:
                m.block([*steps, last])
            except Leave as leave:
                how, value = leave.args
                m.log.append(1 if how == 'error' else 2)
                if value:
                    m.look(value)
                    m.drop(value)
            return m.log
        return body.splitlines(), model, self.spent


def owners(seed=2015):
    """Who drops what, and when: random functions over owners, with their moves, exits and temporaries."""
    rng = random.Random(seed)
    body, models = OWNERS.splitlines(), []
    functions = [Owners(rng, n + 1).function() for n in range(60)]
    called = {kind for _, _, kinds in functions for kind in kinds}
    for kind in filter(called.__contains__, Owners.KINDS):
        body += ['', f'fn (x: own {kind}).spend(id: u32, log: Ptr<u32>) {{', f'    let taken: {kind} = own x', '    let mine: Tag = tag(id, log)',
                 '    taken.look(log)', '    if mine.id != id {', '        panic("wrong tag")', '    }', '}']
    body.append('')
    run = ['fn run(seed: u64, out: mut String) {', '    var stream = Stream{ state: seed }', '    let s: mut Stream = mut stream',
           '    var cells = [4096]u32.filled(0)', '    let log: Ptr<u32> = ptr::of(mut cells[0])']
    for n, (lines, model, _) in enumerate(functions):
        body += [*lines, '', f'fn show{n + 1}(flags: u64, log: Ptr<u32>) {{', f'    let kept: Tag!Oops = case{n + 1}(flags, log)',
                 '    if kept.error != null {', '        note(log, 1)', '        return', '    }', '    note(log, 2)',
                 '    kept.look(log)', '}', '']
        models.append(model)
        run += [f'    show{n + 1}(s->next(), log)', '    print_log(log, mut out)']
    body += ['fn print_log(log: Ptr<u32>, out: mut String) {', '    for i in 0..<ptr::read(log) {',
             '        let n: u32 = ptr::read(ptr::add(log, usize(i) + 1))', '        out->append("${n} ")', '    }',
             '    out->append("\\n")', '    ptr::write(log, 0)', '}', '', *run, '}']

    def all_models(seed):
        s = Stream(seed)
        return [(''.join(f'{n} ' for n in model(s.next())), f'case{i}') for i, model in enumerate(models, 1)]
    return seeded('owners', body, all_models, (0, 1, 2, 3, 5, 8, 13, 21, WORD.high),
                  # The two locals end in the other order. Nothing else changes.
                  ('    let taken: Tag = own x\n    let mine: Tag = tag(id, log)\n', '    let mine: Tag = tag(id, log)\n    let taken: Tag = own x\n'),
                  HEADER.replace('import std::math', 'import std::math\nimport std::mem\nimport std::ptr'))


# What each core section computes. Making one takes up to a few seconds, so only a section that runs does it.
SECTIONS = {
    'scalar': (integers,),
    'numeric': (floats, conversions, display),
    'layout': (carried, c_layouts),
    'places': (places,),
    'ownership': (owners,),
}


# A development panic's frames come from a table of the native product's calls, which LLVM's code has no rows in.
FRAMES = re.compile(rb'^ +(?:in [^\n]*|\xe2\x80\xa6 \d+ frames?(?: in std)?)\n', re.M)
FAULT = re.compile(rb'ERROR: AddressSanitizer: ([a-z-]+) on address [^\n]+\n(READ|WRITE) of size (\d+) at ')


class Refusal(AssertionError):
    """A result that isn't the computed one."""


def verify(program, launch, status, stdout, stderr, *, tier='dev', llvm=False):
    """Refuse any result but the computed one, and say which computation went wrong."""
    if launch.fault:
        found = FAULT.search(stderr)
        got = b'%s %s of size %s' % found.groups() if found else stderr[:300]
        if status == 0 or stdout != launch.stdout or got != launch.fault.encode():
            raise Refusal(f'{program.name}: {launch.args}: expected {launch.fault}, got exit {status}: {stdout[:200]!r} {got!r}')
        return
    if launch.panic:
        lines = stderr.decode(errors='replace').splitlines()
        if status != -signal.SIGABRT or stdout != launch.stdout or lines[:1] != ['panic: ' + launch.panic]:
            raise Refusal(f'{program.name}: {launch.args or launch.stdin!r}: expected panic: {launch.panic}, '
                                 f'got exit {status}: {stdout[:200]!r} {lines[:3]}')
        if launch.trace is not None:
            wanted = f'panic: {launch.panic}\n'.encode() + (launch.trace if tier == 'dev' and not llvm else b'')
            if (FRAMES.sub(b'', stderr) if llvm else stderr) != wanted:
                raise Refusal(f'{program.name}: {launch.args}: expected the trace {wanted.decode()}got {stderr.decode()}')
        return
    if program.tests:  # The report holds the traces, as a development build prints them.
        report = launch.stdout if tier == 'dev' else comparable_test_output(launch.stdout, error_traces=False)
        launch = replace(launch, stdout=FRAMES.sub(b'', report) if tier != 'dev' or llvm else report)
        stdout = FRAMES.sub(b'', stdout) if llvm else stdout
    wanted = launch.stderr + (launch.trace or b'' if tier == 'dev' else b'')
    if (status, stderr) != (launch.status, wanted):
        raise Refusal(f'{program.name}: {launch.args}: expected exit {launch.status}: {wanted.decode()!r}, '
                             f'got exit {status}: {stderr[:500]!r}')
    if stdout == launch.stdout:
        return
    wanted, got = (text.decode(errors='replace').splitlines() for text in (launch.stdout, stdout))
    wrong = [i for i, pair in enumerate(zip(wanted, got)) if pair[0] != pair[1]]
    label = launch.labels[wrong[0]] if wrong and wrong[0] < len(launch.labels) else f'line {wrong[0] + 1}' if wrong else ''
    detail = f'{label}: expected {wanted[wrong[0]]}, got {got[wrong[0]]}' if wrong else 'every shared line agrees'
    raise Refusal(f'{program.name}: {len(wrong)} wrong of {len(wanted)} results ({len(got)} printed): {detail}')


def verify_reached(program, keys):
    """A program holds code only for what its entry reaches (design/build.md "Compilation")."""
    got = {name for key in keys for name in re.findall(r':(node\d\d)', key)}
    if got != program.reached:
        raise Refusal(f'{program.name}: reached {sorted(got - program.reached)} beyond the computed functions, '
                             f'missed {sorted(program.reached - got)}')
