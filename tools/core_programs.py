"""Computed programs that reach past the compiler's own code: C, files, arguments, traces, sanitizers and text.

More of core_computed.py, which says what these are and holds the parts both files use. A result that C decides comes
from C source that the system's compiler builds; every other one is worked out here from the rules cited beside it.
"""
from dataclasses import dataclass, replace
import random
import re

import kova_comments
from core_computed import (BOOL, F32, F64, INTS, MIX, SCALARS, Array, Fault, Float, Int, Launch, Program, Record, Stream, bits_of,
                           digest, fill, filled, float_text, laid, leaves, made, mix, model_bits, record_functions, replaced, scalar, seeded, WORD)


IMPORTS = 'import std\n'


def package(name, *files, c_sources=()):
    """The files of a package, its `source` first and without text. Pass as a Program's `files`."""
    manifest = f'name = "{name}"\nversion = "0.1.0"\n'
    if c_sources:
        manifest += f'\n[c]\nsources = [{", ".join(map(repr, c_sources))}]\n'.replace("'", '"')
    return ('src/main.kova', ''), ('kova.toml', manifest), *files


# docs/strings.md "Searching": Unicode's White_Space.
SPACES = [chr(n) for n in (*range(9, 14), 0x20, 0x85, 0xa0, 0x1680, *range(0x2000, 0x200b), 0x2028, 0x2029, 0x202f, 0x205f, 0x3000)]
SPACE = b'(?:' + b'|'.join(c.encode() for c in SPACES) + b')'


def units(text):
    """The code points of any bytes, one U+FFFD for each maximal broken part (design/strings.md), and their lengths.
    Python's decoder replaces the same parts (Unicode 3.9, "U+FFFD Substitution of Maximal Subparts")."""
    at = 0
    while at < len(text):
        for n in range(1, 5):
            try:
                yield ord(text[at:at + n].decode()), text[at:at + n]
                break
            except UnicodeDecodeError as error:
                if at + n < len(text) and error.reason == 'unexpected end of data':
                    continue
                broken = error.end if error.reason != 'unexpected end of data' else n
                yield 0xfffd, text[at:at + broken]
                n = broken
                break
        at += n


def columns(text):
    """design/unicode.md: for the characters used here, 2 for a wide one, 0 for a mark or a control, 1 for the rest."""
    clusters = []
    for point, raw in units(text):
        width = 2 if 0x3041 <= point <= 0x9fff else 0 if point < 32 or point == 0x301 else 1
        if point == 0x301 and clusters and clusters[-1][1] and raw != clusters[-1][0]:
            clusters[-1] = (clusters[-1][0] + raw, clusters[-1][1])
        else:
            clusters.append((raw, width))
    return clusters


def width(text):
    return sum(n for _, n in columns(text))


def padded(text, side, n, fill=b' '):
    """Rust's `format!`, whose options these are: a centred text has the odd column on its right."""
    room = max(0, n - width(text))
    left = {'<': 0, '>': room, '^': room // 2}[side]
    return fill * left + text + fill * (room - left)


def truncated(text, n):
    out = b''
    for raw, size in columns(text):
        if size > n:
            break
        out, n = out + raw, n - size
    return out


def quoted(text):
    """A string's literal form: as the language writes it, hex escapes in capitals (design/strings.md)."""
    out = ''
    for point, raw in units(text):
        plain = {0x22: '\\"', 0x5c: '\\\\', 10: '\\n', 13: '\\r', 9: '\\t'}.get(point)
        broken = point == 0xfffd and raw != '\ufffd'.encode()
        out += plain or (''.join(f'\\x{b:02X}' for b in raw) if point < 32 or point == 127 or broken else raw.decode())
    return out.replace('${', '\\${').encode()


def cut_text(text, limit, inclusive=False, start=None):
    """A failed check names the range as it is written."""
    end, spelled = limit + inclusive, f'slice [{"" if start is None else start}..{"=" if inclusive else "<"}{limit}]'
    if (start or 0) > end:
        raise Fault(f'{spelled} starts after its end', '[')
    if end > len(text):
        raise Fault(f'{spelled} is out of range for a length of {len(text)}', '[')
    return text[start:end]


def text_lines(text):
    parts = text.split(b'\n')
    ended = [part.removesuffix(b'\r') for part in parts[:-1]]
    return ended + [parts[-1]] if parts[-1] else ended


def number(n):
    return b'null' if n is None else str(n).lower().encode()


def found(at):
    return number(None if at < 0 else at)


def text_operations():
    """Each: the statements that append to `r`, and the bytes they append. `a` and `b` are any strings, `i` and `j` numbers."""
    def one(text, model):
        return (f'r->append("${{{text}}}")',), model

    def each(source, model):
        return (f'for x in {source} {{', '    r->append("<${x}>")', '}'), lambda a, b, i, j: b''.join(b'<%s>' % x for x in model(a, b))

    space = re.compile(SPACE + b'+')
    yield ('r->append(a[i..<j])',), lambda a, b, i, j: cut_text(a, j, start=i)
    yield ('r->append(a[i..=j])',), lambda a, b, i, j: cut_text(a, j, True, i)
    yield ('r->append(a[..<j])',), lambda a, b, i, j: cut_text(a, j)
    yield ('r->append(a[..=j])',), lambda a, b, i, j: cut_text(a, j, True)

    def tail(a, b, i, j):
        if i > len(a):
            raise Fault(f'slice [{i}..] is out of range for a length of {len(a)}', '[')
        return a[i:]
    yield ('r->append(a[i..])',), tail

    def at(a, b, i, j):
        if i >= len(a):
            raise Fault(f'index {i} is out of range for a length of {len(a)}', '[')
        return number(a[i])
    yield one('a[i]', at)
    yield one('a.get(i)', lambda a, b, i, j: number(a[i] if i < len(a) else None))
    yield one('a.get_last()', lambda a, b, i, j: number(a[-1] if a else None))
    yield one('a.trim_start()', lambda a, b, i, j: re.sub(b'^' + space.pattern, b'', a))
    yield one('a.trim_end()', lambda a, b, i, j: re.sub(space.pattern + rb'\Z', b'', a))
    yield one('a.trim()', lambda a, b, i, j: re.sub(space.pattern + rb'\Z', b'', re.sub(b'^' + space.pattern, b'', a)))
    yield one('a.trim_prefix(b)', lambda a, b, i, j: a.removeprefix(b))
    yield one('a.trim_suffix(b)', lambda a, b, i, j: a.removesuffix(b))
    yield one('a.contains(b)', lambda a, b, i, j: number(b in a))
    yield one('a.starts_with(b)', lambda a, b, i, j: number(a.startswith(b)))
    yield one('a.ends_with(b)', lambda a, b, i, j: number(a.endswith(b)))
    yield one('a.index_of(b)', lambda a, b, i, j: found(a.find(b)))
    yield one('a.last_index_of(b)', lambda a, b, i, j: found(a.rfind(b)))
    yield one('a.count(b)', lambda a, b, i, j: number(a.count(b)))
    yield one('a.replace_all(b, "<>")', lambda a, b, i, j: a.replace(b, b'<>'))
    yield one('a.repeat(i % 5)', lambda a, b, i, j: a * (i % 5))
    for name, split in (('cut', bytes.partition), ('cut_last', bytes.rpartition)):
        yield ((f'let c: ?std::Cut = a.{name}(b)', 'if c != null {', '    r->append("${c.before}|${c.after}")', '}'),
               lambda a, b, i, j, split=split: b'|'.join(split(a, b)[::2]) if b in a else b'')
    yield each('a.lines()', lambda a, b: text_lines(a))
    yield each('a.split(b)', lambda a, b: a.split(b))
    yield each('a.words()', lambda a, b: [w for w in space.split(a) if w])
    yield (('let xs: [3]String = [a.clone(), b.clone(), a.clone()]', 'r->append(xs.join(b))'), lambda a, b, i, j: b.join((a, b, a)))
    yield (('r->append(a)', 'r->append(b)', 'r->keep_first(r.len() - (r.len() / 3))', 'let last: ?u8 = r->pop()',
            'r->append("${last}${a}")', 'r->push(b[0])'),
           lambda a, b, i, j: (lambda t: (lambda t: t[:-1] + number(t[-1]) + a + b[:1])(t[:len(t) - len(t) // 3]))(a + b))
    yield (('var t: String = "seed"', 't->append("${a}")', 'let u: String = t.clone()', 't->clear()', 't->append(b)',
            'r->append("${t}/${u}/${t.len()}")'), lambda a, b, i, j: b + b'/seed' + a + b'/' + number(len(b)))
    for op, model in (('==', bytes.__eq__), ('!=', bytes.__ne__), ('<', bytes.__lt__), ('<=', bytes.__le__), ('>', bytes.__gt__),
                      ('>=', bytes.__ge__)):
        yield one(f'a {op} b', lambda a, b, i, j, model=model: number(model(a, b)))
        yield one(f'a[..<(a.len() / 2)] {op} b[..<(b.len() / 2)]',
                  lambda a, b, i, j, model=model: number(model(a[:len(a) // 2], b[:len(b) // 2])))
    for side, fill in (('<', ' '), ('>', ' '), ('^', ' '), ('*^', '*'), ('.>', '.')):
        yield one(f'a:{side}w$', lambda a, b, i, j, side=side, fill=fill: padded(a, side[-1], i % 40, fill.encode()))
    yield one('a:.w$', lambda a, b, i, j: truncated(a, i % 40))
    yield one('a:-<9.4', lambda a, b, i, j: padded(truncated(a, 4), '<', 9, b'-'))
    yield one('a:?', lambda a, b, i, j: b'"%s"' % quoted(a))
    yield one('utf8::count(a)', lambda a, b, i, j: number(len(list(units(a)))))
    yield one('utf8::is_valid(a)', lambda a, b, i, j: number(broken_at(a) is None))
    yield one('utf8::index_of_invalid(a)', lambda a, b, i, j: number(broken_at(a)))
    yield one('utf8::replace_invalid(a)', lambda a, b, i, j: ''.join(chr(p) for p, _ in units(a)).encode())
    yield each('utf8::code_points(a)', lambda a, b: [number(p) for p, _ in units(a)])
    yield one('ascii::lower(a)', lambda a, b, i, j: a.lower())  # Python's bytes also change only A to Z.
    yield one('ascii::upper(a)', lambda a, b, i, j: a.upper())
    yield one('ascii::equal_ignore_case(a, ascii::upper(a))', lambda a, b, i, j: b'true')


def broken_at(text):
    at = 0
    for point, raw in units(text):
        if point == 0xfffd and raw != '\ufffd'.encode():
            return at
        at += len(raw)
    return None


TEXTS = '''import std
import std::ascii
import std::fs
import std::hex
import std::stdout
import std::utf8

fn read(field: ?String) usize {
    if field == null {
        panic("missing number")
    }
    let n: ?usize = usize.parse(field)
    if n == null {
        panic("bad number")
    }
    return n
}

fn bytes(field: ?String) String {
    if field == null {
        panic("missing text")
    }
    let text: List<u8>!std::DecodeError = hex::decode(field)
    if text.error != null {
        panic("bad text")
    }
    return String.from(own text)
}

'''
TEXT_MAIN = '''
// Each input line is an operation, two strings in hex and two numbers. So is each result, in hex.
fn main(io: std::Io) !std::IoError {
    var input = fs::FileReader.stdin(io)
    let text: String = try input->read_all(67108864, io)
    var out: String = ""
    for line in text.lines() {
        var fields = List<String>.new()
        for field in line.split(" ") {
            fields->push(field.clone())
        }
        let a: String = bytes(fields.get(1))
        let b: String = bytes(fields.get(2))
        let r: String = compute(read(fields.get(0)), a, b, read(fields.get(3)), read(fields.get(4)))
        out->append(hex::encode(r))
        out->append("\\n")
    }
    try stdout::print(out, io)
}
'''


def strings(seed=1968):
    """Views, searches, building, comparison, formatting and decoding, over text and over bytes that are no text."""
    rng = random.Random(seed)
    alphabet = [*'aabbcAZ,,=  \n', '\r\n', '\t', '"', '\\', '${', '\x1b', 'é', 'e\u0301', '山', 'ー', '\u00a0', '\u2003', '\ufffd', '🌲']
    alphabet = [c.encode() for c in alphabet if c != '🌲'] + [b'\xff', b'\xe2\x82', b'\xc0\x80', b'\xed\xa0\x80', b'\xf0\x9f\x8c']
    def several(n):
        return b''.join(rng.choice(alphabet) for _ in range(n))
    whole = [b'', b'a', b' ', b'\n', b'a\nb\n', b'a\r\nb', b',a,,b,', 'été 山田'.encode(), bytes(range(1, 128))]
    whole += [several(rng.choice((2, 5, 9, 15, 16, 17, 40, 90))) for _ in range(30)]
    parts = [b',', b'a', b'ab', b'\n', b'aa', ' '.encode(), 'é'.encode(), b'abcabcabcabcabcabcabc']
    arms, stdin, stdout, labels, panics = [], [], [], [], []
    for index, (body, model) in enumerate(text_operations()):
        uses = '\n'.join(body)
        lines = [f'        {index} => {body[0]}'] if len(body) == 1 else [f'        {index} => {{', *(f'            {x}' for x in body), '        }']
        faulted = set()
        for a in whole:
            for b in (rng.choice(parts), a[len(a) // 3:][:2] or b'x', rng.choice(whole[1:])) if re.search(r'\bb\b', uses) else (b'-',):
                i, j = sorted((rng.randint(0, len(a)), rng.randint(0, len(a)))) if '[' in uses else (rng.randrange(41), 0)
                for i, j in ((i, j), (len(a), len(a)), (j + 1, j), (0, len(a) + 1)) if '[i' in uses or 'j]' in uses else ((i, j),):
                    case = f'{index} {a.hex()} {b.hex()} {i} {j}\n'
                    try:
                        value = model(a, b, i, j)
                    except Fault as fault:
                        if (kind := fault.message.partition('] ')[2][:6]) not in faulted:
                            panics.append((case, fault, len(arms), lines))
                        faulted.add(kind)
                        continue
                    stdin.append(case)
                    stdout.append(value.hex() + '\n')
                    labels.append(f'{"; ".join(body)}: a={a} b={b} i={i} j={j}')
        arms += lines
    head = [*TEXTS.splitlines(), 'fn compute(op: usize, a: String, b: String, i: usize, j: usize) String {', '    let w: usize = i % 40',
            '    var r: String = ""', '    match op {']
    source = '\n'.join([*head, *arms, '        _ => panic("unknown operation")', '    }', '    return r', '}']) + '\n' + TEXT_MAIN
    launches = [Launch(''.join(stdin).encode(), ''.join(stdout).encode(), labels=tuple(labels))]
    for case, fault, at, lines in panics:
        (line, column), = [(len(head) + at + n + 1, text.index('a[') + 2) for n, text in enumerate(lines) if 'a[' in text]
        launches.append(Launch(case.encode(), panic=f'{fault.message} at main.kova:{line}:{column}'))
    return Program('strings', source, tuple(launches), ('a.last_index_of(b)', 'a.index_of(b)'))


WORDS = ('', 'plain', 'a "quoted" word', 'back\\slash', 'line\nbreak\ttab\r', '${x} $x', '\x1b[0m\x7f\x01', 'été 山田')


@dataclass(frozen=True)
class Text:
    name = 'String'


@dataclass(frozen=True)
class Maybe:
    item: object

    @property
    def name(self):
        return f'?{self.item.name}'


@dataclass(frozen=True)
class Items:
    item: object

    @property
    def name(self):
        return f'List<{self.item.name}>'


@dataclass(frozen=True)
class Choice:
    name: str
    variants: tuple[tuple[str, tuple[tuple[str, object], ...]], ...]


def literals(seed=1957):
    """The literal form that the compiler writes for every type, on one line and over several (design/strings.md)."""
    rng = random.Random(seed)
    types = []
    for i in range(14):
        def field():
            t = rng.choice((*SCALARS, Text(), Text(), *types[-4:]))
            wrap = rng.choice((None, None, Maybe, Items, lambda t: Array(t, 2), lambda t: Items(Maybe(t)), lambda t: Maybe(Items(t))))
            return wrap(t) if wrap else t

        def fields():
            return tuple((f'm{j}', field()) for j in range(rng.choice((1, 2, 3, 5))))
        types.append(Choice(f'C{i}', (('Empty', ()), ('Some', fields()), ('More', fields()))) if i % 3 == 1 else Record(f'R{i}', fields()))
    helpers = {}

    def spelled(t):
        """The function that makes a `t` from the stream. Each kind of value has one."""
        name = 'any_' + re.sub(r'\W+', '_', t.name.replace('?', 'maybe ').replace('[', 'array ').replace('<', ' of ')).strip('_').lower()
        if name in helpers:
            return f's->{name}()'
        helpers[name] = []
        head = f'fn (s: mut Stream)->{name}() {t.name} {{'
        if isinstance(t, Text):
            lines = ['    return WORDS[usize(s->next() % 8)].clone()']
        elif isinstance(t, Maybe):
            lines = ['    if s->next() % 3 == 0 {', '        return null', '    }', f'    return {spelled(t.item)}']
        elif isinstance(t, Items):
            lines = [f'    var out = {t.name}.new()', '    for _ in 0..<(s->next() % 3) {', f'        out->push({spelled(t.item)})', '    }', '    return out']
        elif isinstance(t, Array):
            lines = [f'    return [{spelled(t.item)}, {spelled(t.item)}]']
        elif isinstance(t, Record):
            lines = [*(f'    let {n}: {f.name} = {spelled(f)}' for n, f in t.fields), *built(t.name, t.fields)]
        elif isinstance(t, Choice):
            lines = ['    match s->next() % 3 {', f'        0 => return {t.name}.Empty']
            for k, (variant, fields) in enumerate(t.variants[1:], 1):
                lines += [f'        {k if k < 2 else "_"} => {{', *(f'            let {n}: {f.name} = {spelled(f)}' for n, f in fields),
                          *('        ' + line for line in built(f'{t.name}.{variant}', fields)), '        }']
            lines.append('    }')
        else:
            lines = [f'    return {made(t, "s->next()")}']
        helpers[name] = [head, *lines, '}', '']
        return f's->{name}()'

    def built(name, fields):
        # A name bound with `let` to an owner needs `own` to move into a field.
        return laid(f'    return {name}{{', [f'{n}: {"" if plain(f) else "own "}{n}' for n, f in fields], '}')

    def value(t, s):
        if isinstance(t, Text):
            return WORDS[s.next() % 8]
        if isinstance(t, Maybe):
            return None if s.next() % 3 == 0 else value(t.item, s)
        if isinstance(t, Items):
            return [value(t.item, s) for _ in range(s.next() % 3)]
        if isinstance(t, Array):
            return [value(t.item, s) for _ in range(2)]
        if isinstance(t, Record):
            return [value(f, s) for _, f in t.fields]
        if isinstance(t, Choice):
            k = s.next() % 3
            return k, [value(f, s) for _, f in t.variants[k][1]]
        return scalar(t, s.next())

    def tree(t, v):
        """What the form writes: a word, or an opening, the parts inside and a closing."""
        if isinstance(t, Text):
            return '"' + quoted(v.encode()).decode() + '"'
        if isinstance(t, Maybe):
            return 'null' if v is None else tree(t.item, v)
        if isinstance(t, (Items, Array)):
            return '[', [('', tree(t.item, x)) for x in v], ']'
        if isinstance(t, Record):
            return t.name + '{', [(f'{n}: ', tree(f, x)) for (n, f), x in zip(t.fields, v)], '}'
        if isinstance(t, Choice):
            name, fields = t.variants[v[0]]
            return (f'{t.name}.{name}{{', [(f'{n}: ', tree(f, x)) for (n, f), x in zip(fields, v[1])], '}') if fields else f'{t.name}.{name}'
        return str(v).lower() if t is BOOL else float_text(t, v) if isinstance(t, Float) else str(v)

    def one_line(form):
        if isinstance(form, str):
            return form
        head, parts, tail = form
        pad = ' ' if tail == '}' else ''
        return f'{head}{pad}{", ".join(name + one_line(x) for name, x in parts)}{pad}{tail}' if parts else head + tail

    def lined(form, indent=''):
        if isinstance(form, str) or not form[1]:
            return one_line(form)
        return f'{form[0]}\n{"".join(f"{indent}    {name}{lined(x, indent + chr(32) * 4)},{chr(10)}" for name, x in form[1])}{indent}{form[2]}'

    declared = []
    for t in types:
        declared += t.declare() if isinstance(t, Record) else [
            f'enum {t.name} {{', *(line for name, fields in t.variants for line in
                                   ([f'    {name} {{', *(f'        {n}: {f.name},' for n, f in fields), '    },'] if fields else [f'    {name},'])), '}', '']
    run = ['fn run(seed: u64, out: mut String) {', '    var stream = Stream{ state: seed }', '    let s: mut Stream = mut stream']
    for i, t in enumerate(types):
        run += [f'    let x{i}: {t.name} = {spelled(t)}', f'    out->append("${{x{i}}}\\n${{x{i}:#?}}\\n")']
    words = laid('const WORDS: [_]String = [', [f'"{quoted(w.encode()).decode()}"' for w in WORDS], ']')

    def model(seed):
        s, rows = Stream(seed), []
        for t in types:
            form = tree(t, value(t, s))
            rows.append((one_line(form), t.name))
            rows += [(line, f'{t.name} over lines') for line in lined(form).split('\n')]
        return rows
    body = [*words, '', *declared, *(line for lines in helpers.values() for line in lines), *run, '}']
    return seeded('literals', body, model, range(20), ('${x0:#?}', '${x0:?}'))


def plain(t):
    """Whether a value is copied where it is used: plain data owns nothing (docs/ownership.md)."""
    if isinstance(t, (Text, Items)):
        return False
    if isinstance(t, (Maybe, Array)):
        return plain(t.item)
    if isinstance(t, Record):
        return all(plain(f) for _, f in t.fields)
    if isinstance(t, Choice):
        return all(plain(f) for _, fields in t.variants for _, f in fields)
    return True


GRAPH = """fn applied(f: fn(u64, u64) u64, d: u64, n: u64) u64 {
    return f(d, n) ^ 1
}

interface Step {
    fn (x: Self).step(d: u64) u64
}

fn stepped(x: Step, d: u64) u64 {
    return x.step(d) ^ 2
}

interface Maker {
    fn Self.make(d: u64, n: u64) u64
}

fn built<T: Maker>(d: u64, n: u64) u64 {
    return T.make(d, n) ^ 3
}
"""


def graph(seed=1757):
    """Which functions run, and which a program holds: what its entry reaches along calls, function values, interfaces
    and the operations a type writes for itself, and nothing else (design/build.md "Compilation").

    `nodeNN(d, n)` mixes its number into `n`, then the results of the functions it calls, until `d` runs out. So a
    result tells which functions ran, and in what order."""
    rng = random.Random(seed)
    count, roots, depth = 90, (0, 1, 2), 8
    kinds = ('call', 'sometimes', 'value', 'table', 'passed', 'anonymous', 'interface', 'type', 'format', 'equality', 'clone', 'cleanup',
             'iterator', 'absent')
    edges, support, body, made_edges = {}, [], [], 0
    for node in range(count):
        out = edges[node] = []
        lines = []
        for i in range(rng.choice((0, 1, 1, 2, 2))):
            kind = kinds[made_edges % len(kinds)]
            made_edges += 1
            to, other = (rng.choice([n for n in range(count) if n != node]) for _ in range(2))
            out.append((kind, to, other))
            call, name = f'node{to:02}', f'E{node}{"AB"[i]}'
            fields = ['    d: u64,', '    n: u64,', '}', '']
            value = f'{name}{{ d: d - 1, n: h }}'
            if kind == 'call':
                lines += [f'h = mix(h, {call}(d - 1, h))']
            elif kind == 'sometimes':
                lines += ['if h % 3 == 1 {', f'    h = mix(h, {call}(d - 1, h))', '}']
            elif kind == 'value':
                lines += [f'let f{i}: fn(u64, u64) u64 = {call}', f'h = mix(h, f{i}(d - 1, h))']
            elif kind == 'table':  # One of the two runs. The program holds both.
                lines += [f'let t{i}: [2]fn(u64, u64) u64 = [{call}, node{other:02}]',
                          f'let f{i}: fn(u64, u64) u64 = t{i}[usize(h % 2)]', f'h = mix(h, f{i}(d - 1, h))']
            elif kind == 'passed':
                lines += [f'h = mix(h, applied({call}, d - 1, h))']
            elif kind == 'anonymous':
                lines += [f'let v{i}: u64 = applied(', '    fn(e: u64, m: u64) u64 {', f'        return {call}(e, m ^ 7)', '    },', '    d - 1,',
                          '    h,', ')',
                          f'h = mix(h, v{i} ^ 1)']
            elif kind == 'interface':
                support += [f'struct {name} implements Step {{', '    n: u64,', '}', '', f'fn (x: {name}).step(d: u64) u64 {{',
                            f'    return {call}(d, x.n)', '}', '']
                lines += [f'h = mix(h, stepped({name}{{ n: h }}, d - 1))']
            elif kind == 'type':
                support += [f'struct {name} implements Maker {{}}', '', f'fn {name}.make(d: u64, n: u64) u64 {{', f'    return {call}(d, n)', '}', '']
                lines += [f'h = mix(h, built<{name}>(d - 1, h))']
            elif kind == 'format':
                support += [f'struct {name} implements std::Format {{', *fields, f'fn (x: {name}).format(out: mut String) {{',
                            f'    out->append("${{{call}(x.d, x.n)}}")', '}', '']
                lines += [f'let s{i}: ?u64 = u64.parse("${{{value}}}")', f'h = mix(h, s{i} ?? 0)']
            elif kind == 'equality':
                support += [f'struct {name} implements std::Equality {{', *fields, f'fn (a: {name}) == (b: {name}) bool {{',
                            f'    return {call}(a.d, a.n) % 2 == b.n % 2', '}', '']
                lines += [f'let a{i} = {value}', f'let b{i} = {name}{{ d: d, n: h ^ 5 }}', f'if a{i} == b{i} {{', '    h = mix(h, 11)', '}']
            elif kind == 'clone':
                support += [f'struct {name} implements std::Cleanup, std::Clone {{', *fields, f'fn (_: mut {name})->cleanup() {{}}', '',
                            f'fn (x: {name}).clone() {name} {{', f'    return {name}{{ d: x.d, n: {call}(x.d, x.n) }}', '}', '']
                lines += [f'let a{i} = {value}', f'let b{i}: {name} = a{i}.clone()', f'h = mix(h, b{i}.n)']
            elif kind == 'cleanup':
                support += [f'struct {name} implements std::Cleanup {{', '    cell: Ptr<u64>,', *fields, f'fn (x: mut {name})->cleanup() {{',
                            f'    ptr::write(x.cell, {call}(x.d, x.n))', '}', '']
                lines += [f'var c{i}: u64 = 0', 'if h % 4 != 0 {', f'    let a{i} = {name}{{ cell: ptr::of(mut c{i}), d: d - 1, n: h }}',
                          f'    h = mix(h, a{i}.n)', '}', f'h = mix(h, c{i})']
            elif kind == 'iterator':
                support += [f'iterator each_{name.lower()}(d: u64, n: u64) u64 {{', f'    yield {call}(d, n)', '    yield n', '}', '']
                lines += [f'let w{i}: u64 = h', f'for x in each_{name.lower()}(d - 1, w{i}) {{', '    h = mix(h, x)', '}']
            elif kind == 'absent':
                lines += [f'let i{i}: ?i64 = i64.checked(h)', f'if i{i} == null {{', f'    h = mix(h, {call}(d - 1, h))', '}']
        body += [f'pub fn node{node:02}(d: u64, n: u64) u64 {{', *([f'    if d == 0 {{', '        return n', '    }',
                 f'    var h: u64 = mix(n, {node})', *('    ' + x for x in lines), '    return h'] if lines else [f'    return mix(n, {node} + d)']), '}', '']
    reached, todo = set(), list(roots)
    while todo:
        if (node := todo.pop()) not in reached:
            reached.add(node)
            for kind, to, other in edges[node]:
                todo += (to, other) if kind == 'table' else (to,)
    ran = set()

    def visit(node, d, n):
        ran.add(node)
        if not edges[node]:
            return mix(n, node + d)
        if d == 0:
            return n
        h = mix(n, node)
        for kind, to, other in edges[node]:
            if kind == 'sometimes':
                h = mix(h, visit(to, d - 1, h)) if h % 3 == 1 else h
            elif kind == 'table':
                h = mix(h, visit((to, other)[h % 2], d - 1, h))
            elif kind == 'anonymous':
                h = mix(h, visit(to, d - 1, h ^ 7))
            elif kind in ('passed', 'interface', 'type'):
                h = mix(h, visit(to, d - 1, h) ^ {'passed': 1, 'interface': 2, 'type': 3}[kind])
            elif kind == 'equality':
                h = mix(h, 11) if visit(to, d - 1, h) % 2 == (h ^ 5) % 2 else h
            elif kind == 'cleanup':  # The value is dropped where its block ends.
                n = h
                h = mix(mix(n, n), visit(to, d - 1, n)) if n % 4 else mix(n, 0)
            elif kind == 'iterator':
                n = h
                h = mix(mix(n, visit(to, d - 1, n)), n)
            elif kind == 'absent':
                h = h if h < 1 << 63 else mix(h, visit(to, d - 1, h))
            else:
                h = mix(h, visit(to, d - 1, h))
        return h

    def model(seed):
        s = Stream(seed)
        return [(str(visit(root, depth, s.next())), f'node{root:02}') for root in roots]
    # One call goes to a function that nothing else reaches.
    text = '\n'.join(body)
    caller = next(node for node in sorted(reached) if edges[node] and edges[node][0][0] == 'call')
    before = text[text.index(f'pub fn node{caller:02}('):].partition('\n}\n')[0]
    after = before.replace(f'node{edges[caller][0][1]:02}(d', f'node{min(set(range(count)) - reached):02}(d')
    run = ['fn run(seed: u64, out: mut String) {', '    var stream = Stream{ state: seed }', '    let s: mut Stream = mut stream',
           *(f'    out->append("${{node{root:02}({depth}, s->next())}}\\n")' for root in roots), '}']
    program = seeded('graph', [*GRAPH.splitlines(), '', *support, *body, *run], model, range(40), (before, after),
                     IMPORTS + 'import std::fs\nimport std::ptr\nimport std::stdout\n\n')
    if not len(ran) < len(reached) < count or {kind for node in reached for kind, *_ in edges[node]} != set(kinds):
        raise ValueError('graph: this seed leaves something out')
    return replace(program, files=package('graph'), reached=frozenset(f'node{n:02}' for n in reached))


def moves(seed=1978):
    """Copies and fills of many sizes, beside a list of Python's own: arrays as values, runs that overlap in one list
    (design/memory.md: `xs[a..<b] = src` copies the items of `src`, which may lie in the same list), `ptr::copy`, whose
    sides may overlap too (docs/c-abi.md), and the moves inside `List`."""
    rng = random.Random(seed)
    byte = Int(8, False)
    rgb = Record('Rgb', tuple((name, byte) for name in 'rgb'))
    wide = Record('Wide', (('a', WORD), ('b', Array(Int(32, True), 5)), ('c', Int(16, False))))
    # Around the sizes where a target changes from registers to wider ones, to a loop and to a call.
    lengths = {byte: (1, 3, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 255, 256, 257, 1000, 4096, 40000),
               Int(16, False): (1, 5, 40, 300), Int(32, True): (2, 3, 21, 130), WORD: (1, 2, 3, 4, 5, 8, 9, 16, 17, 33, 512, 1025),
               rgb: (1, 5, 11, 86), wide: (1, 2, 3, 30)}
    body, run, steps = [*record_functions(rgb), *record_functions(wide)], [], []
    for t, sizes in lengths.items():
        name = t.name.lower()
        raw = [] if isinstance(t, Record) else [f'    let place: Ptr<{t.name}> = ptr::of(mut xs[to])', '    ptr::copy(place, xs[from..<(from + k)])']
        body += [f'fn sum_{name}(xs: []{t.name}) u64 {{', '    var h: u64 = u64(xs.len())', '    for x in xs {',
                 f'        h = mix(h, {"x.digest()" if isinstance(t, Record) else bits_of(t, "x")})', '    }', '    return h', '}', '',
                 f'fn (s: mut Stream)->{name}_runs(n: u64, out: mut String) {{', f'    var xs = List<{t.name}>.new()', '    for _ in 0..<n {',
                 f'        xs->push({fill(t)})', '    }', '    for _ in 0..<4 {', '        let size: u64 = s->next() % (n + 1)',
                 '        let k = usize(size)', '        let to = usize(s->next() % (n - size + 1))', '        let from = usize(s->next() % (n - size + 1))',
                 '        xs[to..<(to + k)] = xs[from..<(from + k)]', f'        out->append("${{sum_{name}(xs)}} ")', '    }',
                 '    let size: u64 = s->next() % n', '    let k = usize(size)', '    let to = usize(s->next() % (n - size))',
                 '    let from = usize(s->next() % (n - size))', *raw, f'    xs->insert_at(to, {fill(t)})', '    xs->remove_at(from)',
                 '    xs->drop_first(k / 2)', f'    var ys: List<{t.name}> = xs.clone()', '    ys->append(own xs)',
                 f'    let zs = List<{t.name}>.filled(from + 1, ys[0])', f'    out->append("${{sum_{name}(ys)}} ${{sum_{name}(zs)}}\\n")', '}', '']
        for n in sizes:
            a, b = sorted((rng.randint(0, n), rng.randint(0, n)))
            c = rng.randint(0, n - (b - a))
            size = f'[{n}]{t.name}'
            body += [f'fn {name}_{n}_kept(xs: {size}, x: {t.name}, at: usize) {size} {{', f'    var ys: {size} = xs', '    ys[at] = x', '    return ys', '}', '',
                     f'fn (s: mut Stream)->{name}_{n}(out: mut String) {{', f'    var xs = {size}.filled({fill(t)})',
                     *([f'    for x in mut xs[{n // 2}..] {{', f'        x.* = {fill(t)}', '    }'] if n < 5000 else [f'    xs[{n - 7}] = {fill(t)}']),
                     f'    let old: {size} = xs', f'    let new: {size} = {name}_{n}_kept(xs, {fill(t)}, usize(s->next() % {n}))',
                     *([f'    xs[{a}..<{b}] = new[{c}..<{c + b - a}]'] if b > a else []),
                     f'    out->append("${{sum_{name}(old)}} ${{sum_{name}(new)}} ${{sum_{name}(xs)}}\\n")', '}', '']
            run.append(f'    s->{name}_{n}(mut out)')
            steps.append((t, n, a, b, c))
            if n < 5000:
                run.append(f'    s->{name}_runs({n}, mut out)')
                steps.append((t, n))

    def total(t, xs):
        h = len(xs)
        for x in xs:
            h = mix(h, digest(t, x))
        return str(h)

    def model(seed):
        s, rows = Stream(seed), []
        for t, n, *cut in steps:
            if cut:
                a, b, c = cut
                xs = [filled(t, s)] * n
                for i in range(n // 2, n) if n < 5000 else (n - 7,):
                    xs[i] = filled(t, s)
                old, new, x = xs[:], xs[:], filled(t, s)
                new[s.next() % n] = x
                xs[a:b] = new[c:c + b - a]
                rows.append((' '.join(total(t, v) for v in (old, new, xs)), f'[{n}]{t.name} as values'))
                continue
            xs, sums = [filled(t, s) for _ in range(n)], []
            for _ in range(4):
                k = s.next() % (n + 1)
                to, start = s.next() % (n - k + 1), s.next() % (n - k + 1)
                xs[to:to + k] = xs[start:start + k]
                sums.append(total(t, xs))
            k = s.next() % n
            to, start = s.next() % (n - k), s.next() % (n - k)
            if not isinstance(t, Record):
                xs[to:to + k] = xs[start:start + k]
            xs.insert(to, filled(t, s))
            del xs[start]
            xs = xs[k // 2:] * 2
            rows.append((' '.join([*sums, total(t, xs), total(t, [xs[0]] * (start + 1))]), f'runs in a List<{t.name}> of {n}'))
        return rows
    body += ['fn run(seed: u64, out: mut String) {', '    var stream = Stream{ state: seed }', '    let s: mut Stream = mut stream', *run, '}']
    program = seeded('moves', body, model, (0, 1, 1978, WORD.high),
                     ('let from = usize(s->next() % (n - size + 1))', 'let from = usize(s->next() % (n - size + 1)) / 2'),
                     IMPORTS + 'import std::fs\nimport std::ptr\nimport std::stdout\n\n')
    return replace(program, flags=('', '--sanitize'))


LIFETIMES = """// The address of one value, of whichever type. C or a raw pointer can keep one past the value's life.
struct Saved {
    p8: ?Ptr<u8>,
    p16: ?Ptr<u16>,
    p32: ?Ptr<u32>,
    p64: ?Ptr<u64>,
}

fn (s: mut Saved)->touch(write: bool) String {
"""


def lifetimes(seed=1996):
    """A pointer read or written while its value lives gives the value; after that the address sanitizer must stop the
    program at the access. A local lives until its block ends, a list's items until the list is dropped there
    (docs/ownership.md "Cleanup"), and nothing in a function outlives its return.

    The sanitizer names the memory: poisoned by hand for a block that has ended, a frame that has returned, or a freed
    block of the heap. It also names the access and its size."""
    rng = random.Random(seed)
    body = kova_comments.fill(LIFETIMES).splitlines()
    for bits in (8, 16, 32, 64):
        body += [f'    if s.p{bits} != null {{', '        if write {', f'            ptr::write(s.p{bits}, 1)', '            return "written"', '        }',
                 f'        return "${{ptr::read(s.p{bits})}}"', '    }']
    body += ['    return "none"', '}', '']
    cases = []  # The function, the value to save, where to touch it, and what is known of the value there.
    for number in range(6):
        values, probes, live = [], [], []
        lines = [f'fn (s: mut Saved)->case{number}(want: u64, at: u64, write: bool) String {{']

        def block(depth, indent):
            here = []
            for _ in range(rng.choice((2, 3, 4))):
                kind = rng.choice(('local', 'items', 'list', 'block', 'loop')) if depth < 3 else rng.choice(('local', 'items', 'list'))
                pad = '    ' * indent
                if kind in ('block', 'loop'):
                    lines.append(pad + ('if want < 99 {' if kind == 'block' else 'for _ in at..<(at + 1) {'))
                    block(depth + 1, indent + 1)
                    lines.append(pad + '}')
                else:
                    bits, id = rng.choice((8, 16, 32, 64)), len(values)
                    at = rng.randrange(5)
                    lines.append(pad + f'var x{id}' + (f': u{bits} = {id + 100}' if kind == 'local' else f' = [5]u{bits}.filled({id + 100})' if kind == 'items' else
                                                       f' = List<u{bits}>.filled(5, {id + 100})'))
                    lines.extend((pad + f'if want == {id} {{', pad + f'    s.p{bits} = ptr::of(mut x{id}{"" if kind == "local" else f"[{at}]"})', pad + '}'))
                    values.append((kind, bits))
                    here.append(id)
                    live.append(id)
                probe = len(probes)
                probes.append((len(values), frozenset(live)))
                lines.extend((pad + f'if at == {probe} {{', pad + '    return s->touch(write)', pad + '}'))
            for id in here:
                live.remove(id)
        block(0, 1)
        lines += ['    return ""', '}', '']
        body += lines
        for id, (kind, bits) in enumerate(values):
            for at, (made, alive) in [*enumerate(probes), (len(probes), (len(values), None))]:
                state = 'none' if id >= made else 'live' if alive and id in alive else 'freed' if kind == 'list' else 'returned' if alive is None else 'ended'
                cases.append((number, id, at, state, bits))
    launches = []
    for state, size in (('none', 4), ('live', 24), ('ended', 24), ('freed', 12), ('returned', 12)):
        picked = [case for case in cases if case[3] == state]
        for number, id, at, _, bits in rng.sample(picked, size):
            write = len(launches) % 2 == 1
            args = (str(number), str(id), str(at), 'write' if write else 'read')
            fault = {'ended': 'use-after-poison', 'freed': 'heap-use-after-free', 'returned': 'stack-use-after-return'}.get(state)
            if fault:
                launches.append(Launch(b'', args=args, fault=f'{fault} {"WRITE" if write else "READ"} of size {bits // 8}'))
            else:
                out = 'none' if state == 'none' else 'written' if write else str(id + 100)
                launches.append(Launch(b'', f'{out}\n'.encode(), args=args, labels=(state,)))
    body += [*NUMBER.splitlines()[1:], '',
             'fn main(args: []String, io: std::Io) !std::IoError {', '    let want: u64 = number(args[2])', '    let at: u64 = number(args[3])',
             '    let write: bool = args[4] == "write"', '    var s = Saved{ p8: null, p16: null, p32: null, p64: null }', '    var text: String = ""',
             '    match number(args[1]) {', *(f'        {n} => text = s->case{n}(want, at, write)' for n in range(6)), '        _ => panic("no such case")', '    }',
             '    if text == "" {', '        text = s->touch(write)', '    }', '    try stdout::print("${text}\\n", io)', '}']
    source = IMPORTS + 'import std::ptr\nimport std::stdout\n\n' + '\n'.join(body) + '\n'
    unseen = 8 * next(int(x.fault.split()[-1]) for x in launches if 'WRITE' in x.fault)
    return Program('lifetimes', source, tuple(launches),
                   # As if the sanitizer didn't see one kind of write.
                   (f'            ptr::write(s.p{unseen}, 1)\n', ''), flags=('--sanitize',))


C_TYPES = {**{t: f'{"" if t.signed else "u"}int{t.bits}_t' for t in INTS}, F32: 'float', F64: 'double', BOOL: 'bool'}
C_HELPERS = """static inline uint64_t mix(uint64_t h, uint64_t n) { return (h ^ n) * UINT64_C(0x100000001b3); }
static inline uint64_t float_bits(float x) { uint32_t n; memcpy(&n, &x, sizeof n); return n; }
static inline uint64_t double_bits(double x) { uint64_t n; memcpy(&n, &x, sizeof n); return n; }
"""


def c_name(t):
    return t.name if isinstance(t, Record) else C_TYPES[t]


def c_bits(t, text):
    """A scalar as `model_bits` has it, or a record's `digest`."""
    if isinstance(t, Record):
        return f'digest_{t.name}({text})'
    return f'float_bits({text})' if t is F32 else f'double_bits({text})' if t is F64 else f'(uint64_t){text}'


def c_made(t, text):
    """`scalar`, in C. GCC and Clang wrap a conversion to a narrower signed integer."""
    return f'(({text} & 1) == 1)' if t is BOOL else f'({C_TYPES[t]})({text} & 0xffff)' if isinstance(t, Float) else f'({C_TYPES[t]}){text}'


def c_records(records, declared=True):
    lines = []
    for t in records:
        parts = [(name, *((f.item, f.length) if isinstance(f, Array) else (f, 0))) for name, f in t.fields]
        if declared:
            lines += ['typedef struct {', *(f'    {c_name(f)} {name}{f"[{n}]" if n else ""};' for name, f, n in parts), f'}} {t.name};']
        lines += [f'static inline uint64_t digest_{t.name}({t.name} r) {{', '    uint64_t h = 0;',
                  *(f'    for (int i = 0; i < {n}; i++) h = mix(h, {c_bits(f, f"r.{name}[i]")});' if n else f'    h = mix(h, {c_bits(f, f"r.{name}")});'
                    for name, f, n in parts), '    return h;', '}']
    return lines


def random_records(rng, count, sizes, arrays=True):
    """Records for C. An array of C's `bool` can't be read from Kova yet."""
    records = []
    for i in range(count):
        fields = []
        for j in range(rng.choice(sizes)):
            t = rng.choice(SCALARS) if rng.random() < 0.8 or not records else rng.choice(records[-4:])
            fields.append((f'm{j}', Array(t, rng.choice((1, 2, 3, 7))) if arrays and t is not BOOL and rng.random() < 0.2 else t))
        records.append(Record(f'R{i}', tuple(fields)))
    return records


@dataclass(frozen=True)
class Call:
    """A function of many arguments: it digests them in an `order` of its own and returns the last, a record, with the
    scalar at `place` replaced by the digest."""
    number: int
    params: tuple
    order: tuple[int, ...]
    result: Record
    place: str
    spot: object

    @classmethod
    def random(cls, rng, number, records):
        params = tuple(rng.choice(records) if rng.random() < 0.3 else rng.choice(SCALARS) for _ in range(rng.choice((0, 2, 4, 6, 9, 14, 20))))
        t = rng.choice(records)
        spot, place, _ = rng.choice(list(leaves(t, 'r', filled(t, Stream(0)))))
        return cls(number, params, tuple(rng.sample(range(len(params)), len(params))), t, place, spot)

    def c_params(self, named=True):
        return ', '.join([*(f'{c_name(t)}{f" p{n}" if named else ""}' for n, t in enumerate(self.params)), self.result.name + (' r' if named else '')])

    def c_names(self):
        return ', '.join([*(f'p{n}' for n in range(len(self.params))), 'r'])

    def c_body(self):
        return ['    uint64_t h = 1;', *(f'    h = mix(h, {c_bits(self.params[n], f"p{n}")});' for n in self.order),
                f'    {self.place} = {c_made(self.spot, "h")};', '    return r;', '}']

    def kova(self, name, prefix):
        """The same function in Kova, for C to call: through a pointer where its records are those of `c.h`, else by name."""
        spell = lambda t: prefix + t.name if isinstance(t, Record) else t.name
        t = spell(self.result)

        def digested(p, place):
            if not isinstance(p, Record):
                return bits_of(p, place)
            return f'digest_{p.name.lower()}({place})' if prefix else f'{place}.digest()'
        return [*laid(f'{"c fn" if prefix else "export c fn"} {name}(', [*(f'p{n}: {spell(p)}' for n, p in enumerate(self.params)), f'r: {t}'], f') {t} {{'),
                f'    {"var" if self.order else "let"} h: u64 = 1',
                 *(f'    h = mix(h, {digested(self.params[n], f"p{n}")})' for n in self.order), f'    var q: {t} = r', f'    q{self.place[1:]} = {made(self.spot, "h")}', '    return q', '}', '']

    def model(self, args, r):
        h = 1
        for n in self.order:
            h = mix(h, digest(self.params[n], args[n]))
        return replaced(r, self.place, scalar(self.spot, h))


def kova_digest(t, prefix):
    """`Record.digest` as a function, since C's types take no methods."""
    lines = [f'fn digest_{t.name.lower()}(r: {prefix}{t.name}) u64 {{', '    var h: u64 = 0']
    for name, f in t.fields:
        item, each = (f.item, True) if isinstance(f, Array) else (f, False)
        place = 'x' if each else f'r.{name}'
        one = f'digest_{item.name.lower()}({place})' if isinstance(item, Record) else bits_of(item, place)
        lines += [f'    for x in r.{name} {{', f'        h = mix(h, {one})', '    }'] if each else [f'    h = mix(h, {one})']
    return [*lines, '    return h', '}', '']


def callees(seed=1972):
    """Calls to C and back with records and scalars of every class: the functions digest what they receive, so a wrong
    register, stack slot, extension or padding shows. C's side is the system compiler's."""
    rng = random.Random(seed)
    records = random_records(rng, 12, (1, 1, 2, 2, 3, 4, 6, 12))
    calls = [Call.random(rng, i, records) for i in range(36)]
    kinds = ('call', 'back', 'pointer')
    header = ['#include <stdbool.h>', '#include <stdint.h>', '#include <string.h>', '', *C_HELPERS.splitlines(), *c_records(records)]
    source, entries = ['#include <stdarg.h>', '#include "c.h"'], ['import c', *MIX.splitlines(), '']
    body, run, steps = [], [], []
    for t in records:
        body += [f'fn (s: mut Stream)->{t.name.lower()}() c::{t.name} {{', f'    var r = c::{t.name}.zero()']
        for name, f in t.fields:
            for k in range(f.length) if isinstance(f, Array) else ('',):
                body.append(f'    r.{name}{f"[{k}]" if k != "" else ""} = {fill(f.item if k != "" else f)}')
        body += ['    return r', '}', '']
        entries += [line.replace('fn', 'pub fn', 1) if line[:3] == 'fn ' else line for line in kova_digest(t, 'c::')]
    for call in calls:
        i, t, kind = call.number, call.result, kinds[call.number % 3]
        head = f'{t.name} call{i}({call.c_params()})'
        if kind != 'call':
            header.append(f'typedef {t.name} (*fn{i})({call.c_params(False)});')
        if kind == 'back':
            header.append(f'{t.name} back{i}(fn{i} f, {call.c_params()});')
            source += [f'{t.name} back{i}(fn{i} f, {call.c_params()}) {{ return f({call.c_names()}); }}']
            entries += ['pub ' + call.kova(f'entry{i}', 'c::')[0], *call.kova(f'entry{i}', 'c::')[1:]]
        else:
            header.append(head + ';' if kind == 'call' else f'fn{i} get{i}(void);')
            source += [('' if kind == 'call' else 'static ') + head + ' {', *call.c_body()]
            if kind == 'pointer':
                source += [f'fn{i} get{i}(void) {{ return call{i}; }}']
        args = [*map(fill, call.params), f'r{i}']
        lines = [f'    let r{i}: c::{t.name} = s->{t.name.lower()}()']
        if kind == 'pointer':
            lines += [f'    let f: c::fn{i} = c::get{i}()', '    if f == null {', '        panic("no function")', '    }']
        lines += laid(f'    let q{i}: c::{t.name} = ' + {'call': f'c::call{i}(', 'back': f'c::back{i}(', 'pointer': 'ptr::call('}[kind],
                      [*{'call': (), 'back': (f'entries::entry{i}',), 'pointer': ('f',)}[kind], *args], ')')
        body += ['#c(never_blocks)', f'fn (s: mut Stream)->step{i}(out: mut String) {{', *lines,
                 f'    out->append("${{entries::digest_{t.name.lower()}(q{i})}} ${{entries::digest_{t.name.lower()}(r{i})}}\\n")', '}', '']
        run.append(f'    s->step{i}(mut out)')
    header.append('uint64_t various(const char *spec, ...);')
    source += ['uint64_t various(const char *spec, ...) {', '    va_list rest;', '    va_start(rest, spec);', '    uint64_t h = 1;', '    for (; *spec; spec++) {',
               "        if (*spec == 'i') h = mix(h, (uint64_t)va_arg(rest, int));", "        if (*spec == 'u') h = mix(h, va_arg(rest, unsigned));",
               "        if (*spec == 'l') h = mix(h, (uint64_t)va_arg(rest, int64_t));", "        if (*spec == 'k') h = mix(h, va_arg(rest, uint64_t));",
               "        if (*spec == 'd') h = mix(h, double_bits(va_arg(rest, double)));", '    }', '    va_end(rest);', '    return h;', '}']
    variadic = []
    for i in range(8):  # C reads an argument narrower than an `int` as one, and a `float` as a `double`.
        kinds_ = [rng.choice((*INTS, F32, F64)) for _ in range((1, 2, 3, 6, 9, 15, 24, 30)[i])]
        spec = ''.join('d' if isinstance(t, Float) else 'i' if t.bits < 32 else
                       {(32, True): 'i', (32, False): 'u', (64, True): 'l', (64, False): 'k'}[t.bits, t.signed] for t in kinds_)
        variadic.append(kinds_)
        body += ['#c(never_blocks)', f'fn (s: mut Stream)->various{i}() u64 {{', *laid('    return c::various(', [f'"{spec}"', *map(fill, kinds_)], ')'), '}', '']
        run.append(f'    out->append("${{s->various{i}()}}\\n")')

    def model(seed):
        s, rows = Stream(seed), []
        for call in calls:
            r = filled(call.result, s)
            args = [filled(t, s) for t in call.params]
            q = call.model(args, r)
            rows.append((f'{digest(call.result, q)} {digest(call.result, r)}', f'{kinds[call.number % 3]} {call.number}: {call.c_params(False)}'))
        for kinds_ in variadic:
            h = 1
            for t in kinds_:
                value = filled(t, s)
                h = mix(h, F64.pack(value) if t is F32 else model_bits(t, value))
            rows.append((str(h), f'variadic: {", ".join(t.name for t in kinds_)}'))
        return rows
    body += ['fn run(seed: u64, out: mut String) {', '    var stream = Stream{ state: seed }', '    let s: mut Stream = mut stream', *run, '}']
    # As if only the low byte of one 16-bit value reached C.
    program = seeded('callees', body, model, range(12), ('i16.wrap(s->next())', 'i16(i8.wrap(s->next()))'),
                     'import c\nimport callees::entries\n' + IMPORTS + 'import std::fs\nimport std::ptr\nimport std::stdout\n\n')
    return replace(program, files=package('callees', ('src/entries/entries.kova', '\n'.join(entries[:-1]) + '\n'), ('c.h', '\n'.join(header) + '\n'),
                                          ('callees.c', '\n'.join(source) + '\n'), c_sources=['callees.c']))


HANDLES = """// A value that C holds by its address. Its drop is counted in C.
struct Bag implements std::Cleanup {
    items: List<u32>,
}

#c(never_blocks)
fn (b: mut Bag)->cleanup() {
    c::note_drop(u64(b.items.len()))
}

export c fn exports_bag(items: []u32) Bag {
    return Bag{ items: items.clone() }
}

export c fn exports_bag_if(items: []u32, wanted: bool) ?Bag {
    if !wanted {
        return null
    }
    return exports_bag(items)
}

export c fn exports_push(b: mut Bag, x: u32, len: mut u64) {
    b.items->push(x)
    len.* = u64(b.items.len())
}

export c fn exports_sum(b: ?Bag, none: u64) u64 {
    if b == null {
        return none
    }
    var h: u64 = 2
    for x in b.items {
        h = mix(h, u64(x))
    }
    return h
}

// Both are given up. One comes back with the items of both, and the other is dropped.
export c fn exports_joined(a: own Bag, b: own ?Bag) Bag {
    if b != null {
        a.items->append(b.items.clone())
    }
    return a
}

export c fn exports_free(b: own ?Bag) {}

#c(never_blocks)
export c fn exports_visit(b: Bag, f: c fn(?AnyPtr, u32, []u32) u64, ctx: ?AnyPtr) u64 {
    var h: u64 = 3
    for i, x in b.items {
        h = mix(h, ptr::call(f, ctx, x, b.items[i..]))
    }
    return h
}

export c fn exports_text(text: String, bias: i8, out: mut []u8) u64 {
    var h: u64 = u64.wrap(bias)
    for i, b in text.bytes() {
        h = mix(h, u64(b))
        if i < out.len() {
            out[i] = b ^ 0x20
        }
    }
    return h
}
"""
HOST = """static uint64_t state;

static uint64_t next(void) {
    uint64_t z = state += UINT64_C(0x9e3779b97f4a7c15);
    z = (z ^ (z >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)) * UINT64_C(0x94d049bb133111eb);
    return z ^ (z >> 31);
}

static uint64_t visit(void *ctx, uint32_t x, const uint32_t *rest, size_t len) {
    *(uint64_t *)ctx += x;
    return (uint64_t)x + rest[len - 1] + len;
}

static void handles(void) {
    uint32_t items[8];
    size_t len = next() % 8;
    for (size_t i = 0; i < len; i++) items[i] = (uint32_t)next();
    Bag *a = exports_bag(items, len);
    printf("%" PRIu64 "\\n", exports_sum(a, 9));
    Bag *b = exports_bag_if(items, len / 2, next() % 2 == 1);
    printf("%d %" PRIu64 "\\n", b != NULL, exports_sum(b, 9));
    uint64_t now = 0, total = 0;
    exports_push(a, (uint32_t)next(), &now);
    uint64_t seen = exports_visit(a, visit, &total);
    printf("%" PRIu64 " %" PRIu64 " %" PRIu64 "\\n", now, seen, total);
    a = exports_joined(a, b);
    printf("%" PRIu64 " %" PRIu64 "\\n", exports_sum(a, 9), exports_drops());
    exports_free(a);
    exports_free(NULL);
    printf("%" PRIu64 "\\n", exports_drops());
    char text[24];
    uint8_t out[10] = {0};
    len = next() % 25;
    for (size_t i = 0; i < len; i++) text[i] = (char)next();
    uint64_t h = exports_text(text, len, (int8_t)next(), out, sizeof out);
    for (size_t i = 0; i < sizeof out; i++) h = mix(h, out[i]);
    printf("%" PRIu64 "\\n", h);
}
"""


def exports(seed=1989):
    """A C host that calls a library: arguments and results of every class, slices, text, a callback, and handles whose
    drops C counts (docs/c-abi.md "Exports"). The host's own C makes the values and digests what it gets back."""
    rng = random.Random(seed)
    records = random_records(rng, 10, (1, 2, 2, 3, 5, 9), arrays=False)  # An `export c struct` holds none.
    calls = [Call.random(rng, i, records) for i in range(30)]
    body = []
    for t in records:
        made_by = f'fn (s: mut Stream)->{t.name.lower()}()'  # Here C makes them all.
        lines = record_functions(t)
        start = next(n for n, line in enumerate(lines) if line.startswith(made_by))
        body += ['export c ' + lines[0], *lines[1:start], *lines[lines.index('}', start) + 2:]]
    host = ['#include <inttypes.h>', '#include <stdbool.h>', '#include <stdint.h>', '#include <stdio.h>', '#include <string.h>', '', '#include "exports.h"', '',
            *C_HELPERS.splitlines(), *HOST.splitlines(), *c_records(records, declared=False)]
    for t in records:
        host += [f'static {t.name} next_{t.name}(void) {{', f'    {t.name} r;', '    memset(&r, 0, sizeof r);']
        host += [*(f'    r.{name} = {c_next(f)};' for name, f in t.fields), '    return r;', '}']
    host.append('static void calls(void) {')
    for call in calls:
        body += call.kova(f'exports_call{call.number}', '')
        t = call.result.name
        host += ['    {', *(f'        {c_name(p)} p{n} = {c_next(p)};' for n, p in enumerate(call.params)), f'        {t} r = next_{t}();',
                 f'        {t} q = exports_call{call.number}({call.c_names()});',
                 f'        printf("%" PRIu64 " %" PRIu64 "\\n", digest_{t}(q), digest_{t}(r));', '    }']
    body += [*HANDLES.splitlines(), '', '#c(never_blocks)', 'export c fn exports_drops() u64 {', '    return c::drops()', '}']
    source = 'import c\n' + IMPORTS + 'import std::ptr\n' + MIX + '\n' + '\n'.join(body) + '\n'
    refused = {'items': ('exports_bag', '[]u32', 'exports_bag(NULL, 1)'), 'b': ('exports_push', 'mut Bag', 'exports_push(NULL, 1, &n)'),
               'len': ('exports_push', 'mut u64', 'exports_push(exports_bag(NULL, 0), 1, NULL)'),
               'a': ('exports_joined', 'own Bag', 'exports_joined(NULL, NULL)'),
               'text': ('exports_text', 'String', 'exports_text(NULL, 1, 0, NULL, 0)')}
    host += ['}', 'int main(int argc, char **argv) {', '    uint64_t n = 0;', '    if (argc > 1) {',
             *(f'        if (!strcmp(argv[1], "{name}")) {call};' for name, (_, _, call) in refused.items()), '        return 0;', '    }',
             '    while (scanf("%" SCNu64, &state) == 1) {', '        calls();', '        handles();', '    }', '    return (int)n;', '}']

    def model(seed):
        s, rows = Stream(seed), []
        for call in calls:
            args, r = [filled(t, s) for t in call.params], filled(call.result, s)
            rows.append((f'{digest(call.result, call.model(args, r))} {digest(call.result, r)}', f'call {call.number}: {call.c_params(False)}'))
        u32 = lambda: s.next() & 0xffffffff

        def total(items, h=2):
            for x in items:
                h = mix(h, x)
            return h
        a = [u32() for _ in range(s.next() % 8)]
        rows.append((str(total(a)), 'a new handle'))
        b = a[:len(a) // 2] if s.next() % 2 else None
        rows.append((f'{int(b is not None)} {9 if b is None else total(b)}', 'a handle or NULL'))
        a.append(u32())
        seen = total([x + a[-1] + len(a) - i for i, x in enumerate(a)], 3)
        rows.append((f'{len(a)} {seen} {sum(a)}', 'a callback'))
        a += b or []
        drops = [len(b)] if b is not None else []
        rows.append((f'{total(a)} {total(drops, 0)}', 'a handle given up'))
        rows.append((str(total([len(a)], 0)), 'a handle freed'))
        text = [s.next() & 0xff for _ in range(s.next() % 25)]
        h = total(text, Int(8, True).wrap(s.next()) & WORD.high)
        rows.append((str(total([*(x ^ 0x20 for x in text[:10]), *[0] * (10 - len(text))], h)), 'text and a writable slice'))
        return rows
    seeds, expected, labels = range(12), [], []
    for n in seeds:
        rows = model(n)
        expected += [f'{text}\n' for text, _ in rows]
        labels += [f'seed {n}: {label}' for _, label in rows]
    launches = [Launch(''.join(f'{n}\n' for n in seeds).encode(), ''.join(expected).encode(), labels=tuple(labels))]
    lines = source.splitlines()
    for name, (function, taken, _) in refused.items():
        (line, column), = [(n, text.index(f'{name}: ') + 1) for n, text in enumerate(lines, 1) if text.startswith(f'export c fn {function}(')]
        counted = f' and a length `{name}_len` other than 0' if taken in ('[]u32', 'String') else ''
        launches.append(Launch(b'', args=(name,), panic=f'NULL for `{name}`{counted}, where `{function}` takes '
                               f'a{"n" if taken[0] == "o" else ""} `{taken}` at src/exports.kova:{line}:{column}'))
    counter = '#include "c.h"\n\nstatic uint64_t total;\n\nvoid note_drop(uint64_t n) { total = (total ^ n) * UINT64_C(0x100000001b3); }\n' \
              'uint64_t drops(void) {\n    uint64_t n = total;\n    total = 0;\n    return n;\n}\n'
    files = package('exports', ('c.h', '#include <stdint.h>\n\nvoid note_drop(uint64_t n);\nuint64_t drops(void);\n'),
                    ('drops.c', counter), c_sources=['drops.c'])
    return Program('exports', source, tuple(launches), ('u64.wrap(bias)', 'u64(u8.wrap(bias))'),
                   files=(('src/exports.kova', ''), *files[1:]), host='\n'.join(host) + '\n')


def c_next(t):
    return f'next_{t.name}()' if isinstance(t, Record) else c_made(t, 'next()')


def located(lines, function, text):
    """The line and column of `text` in a function's body, one-based."""
    start = next(n for n, line in enumerate(lines) if re.match(rf'(?:(?:export )?c )?fn (?:\(.*?\)(?:->|\.))?{re.escape(function)}\(', line))
    end = lines.index('}', start)
    (line, column), = [(n + 1, lines[n].index(text) + 1) for n in range(start, end + 1) if text in lines[n]]
    return line, column


def number_argument(at):
    return f'number(args[{at}])'


NUMBER = """
fn number(text: String) u64 {
    let n: ?u64 = u64.parse(text)
    if n == null {
        panic("bad number")
    }
    return n
}
"""
FAULTS = """struct Guard implements std::Cleanup {
    n: u64,
}

fn (g: mut Guard)->cleanup() {
    if g.n < 1000 {
        panic("dropped ${g.n}")
    }
}

struct Cell {
    xs: List<u64>,
}

fn (c: Cell).at(n: u64) u64 {
    return c.xs[usize(n)]
}

fn overflow(n: u64) u64 {
    let k: u64 = n + 7
    return (u64.MAX - 5) + k
}

fn division(n: u64) u64 {
    return 100 / (n - n)
}

fn narrowed(n: u64) u64 {
    return u64(u8(n + 256))
}

fn stated(n: u64) u64 {
    if n < 1000 {
        panic("stated ${n}")
    }
    return n
}

fn indexed(n: u64) u64 {
    let c = Cell{ xs: List<u64>.filled(3, n) }
    return c.at(n + 3)
}

fn guarded(n: u64) {
    let g = Guard{ n: n }
    if g.n > 1000 {
        panic("large")
    }
}

fn dropped(n: u64) u64 {
    guarded(n)
    return n
}
"""


def traces(seed=1952):
    """A panic ends the program at its line. A development build then names each caller and the line of the call it is in
    (design/errors.md "Panics"), innermost first. A drop is where its block ends."""
    rng = random.Random(seed)
    count, body = 8, FAULTS.splitlines()
    ends = {  # Each fault's message, and the frames it adds: the function and what stands at the place.
        'overflow': (lambda n: 'integer overflow', [('overflow', '+ k')]),
        'division': (lambda n: 'division by zero', [('division', '/ (n')]),
        'narrowed': (lambda n: 'conversion out of range', [('narrowed', 'u8(')]),
        'stated': (lambda n: f'stated {n}', [('stated', 'panic(')]),
        'indexed': (lambda n: f'index {n + 3} is out of range for a length of 3', [('Cell.at', '[usize'), ('indexed', 'c.at(')]),
        'dropped': (lambda n: f'dropped {n}', [('Guard.cleanup', 'panic('), ('guarded', '}'), ('dropped', 'guarded(')])}
    calls = []
    for i in range(count):
        a, b, c = (rng.choice([n for n in range(count) if n != i]) for _ in range(3))
        calls.append((a, b, c))
        body += ['', f'fn walk{i}(way: u64, left: u64, end: u64) u64 {{', '    if left == 0 {', '        match end {',
                 *(f'            {n if n < len(ends) - 1 else "_"} => return {name}(way)' for n, name in enumerate(ends)), '        }', '    }',
                 '    let next: u64 = way / 3', '    if way % 3 == 0 {', f'        return walk{a}(next, left - 1, end) ^ 1', '    }', '    for k in 0..<way {',
                 '        if k == 1 {', f'            let got: u64 = 3 +% walk{b}(next, left - 1, end)', '            return got', '        }', '    }',
                 f'    return u64(walk{c}(next, left - 1, end) > 9)', '}']
    # `way % 3` of 1 can leave the loop before its call, when `way` is 1.
    body += [*NUMBER.splitlines(), '', 'fn main(args: []String) {', f'    let way: u64 = {number_argument(1)}',
             f'    if walk0(way, {number_argument(2)}, {number_argument(3)}) == 1 {{', '        panic("came back")', '    }', '}']
    source = IMPORTS + '\n' + '\n'.join(body) + '\n'
    lines = source.splitlines()
    launches = []
    for n in range(36):
        depth, end = n % 12, list(ends)[n % len(ends)]
        way = start = rng.randrange(3 ** depth * 3)
        frames, at = [('main', *located(lines, 'main', 'walk0('))], 0
        for _ in range(depth):
            site = 0 if way % 3 == 0 else 1 if way > 1 else 2
            to = calls[at][site]
            text = (f'walk{to}(next, left - 1, end) ^ 1', f'walk{to}(next, left - 1, end)\0', f'walk{to}(next, left - 1, end) > 9')[site]
            frames.append((f'walk{at}', *located([line + '\0' if line.lstrip().startswith('let got') else line for line in lines], f'walk{at}', text)))
            at, way = to, way // 3
        frames.append((f'walk{at}', *located(lines, f'walk{at}', f'{end}(')))
        message, inner = ends[end]
        for name, text in reversed(inner):
            line, column = located(lines, name.rpartition('.')[2], text) if text != '}' else (lines.index('}', lines.index('fn guarded(n: u64) {')) + 1, 1)
            frames.append((name, line, column))
        room = max(len(name) for name, _, _ in frames)
        trace = ''.join(f'  in {name:<{room}} main.kova:{line}:{column}\n' for name, line, column in reversed(frames))
        line, column = frames[-1][1:]
        launches.append(Launch(b'', args=(str(start), str(depth), str(list(ends).index(end))), trace=trace.encode(),
                               panic=f'{message(way)} at main.kova:{line}:{column}'))
    return Program('traces', source, tuple(launches),
                   # The same faults and calls, one of them a line further down.
                   ('    return (u64.MAX - 5) + k', '    let big: u64 = u64.MAX - 5\n    return big + k'))


ROUTES = """enum Cause implements std::Error {
    Missing,
    Denied {
        tries: u64,
    },
}

enum Failure implements std::Error {
    Quiet,
    Coded {
        n: u64,
    },
    Wrapped {
        cause: Cause,
        at: u64,
    },
}

fn caused(n: u64) u64!Cause {
    if n % 2 == 0 {
        return Cause.Missing
    }
    return Cause.Denied{ tries: n / 2 }
}

fn coded(n: u64) u64!Failure {
    return Failure.Coded{ n: n }
}

fn wrapped(n: u64) u64!Failure {
    let r: u64!Cause = caused(n)
    if r.error != null {
        return Failure.Wrapped{ cause: r.error, at: n }
    }
    return r
}

fn fine(n: u64) u64!Failure {
    return n * 3 + 1
}
"""


def routes(seed=1953):
    """Arguments reach `main` as they were given, and its result is the exit status (docs/io.md "Main"). An error prints
    as `${err}`, with status 1. In a development build its route follows, by the rules of design/errors.md: the place that made the
    error, then each `try` that returned it; a wrapper keeps its cause's places and adds its own; handling an error
    or passing on the result that holds it adds nothing; 16 places are kept, and the rest counted."""
    rng = random.Random(seed)
    count, body, calls = 8, ROUTES.splitlines(), []
    ends = ('coded', 'wrapped', 'fine')
    for i in range(count):
        a, b, c, d = (rng.choice([n for n in range(count) if n != i]) for _ in range(4))
        calls.append((a, b, c, d))
        body += ['', f'fn step{i}(way: u64, left: u64, end: u64) u64!Failure {{', '    if left == 0 {', '        match end {',
                 *(f'            {n if n < len(ends) - 1 else "_"} => return try {name}(way)' for n, name in enumerate(ends)), '        }', '    }',
                 '    let next: u64 = way / 4', '    match way % 4 {', f'        0 => return (try step{a}(next, left - 1, end)) ^ 1', '        1 => {',
                 f'            let got: u64 = try step{b}(next, left - 1, end)', '            return got +% 5', '        }',
                 '        2 => {', f'            let r: u64!Failure = step{c}(next, left - 1, end)',
                 '            if coded(way).error == null {', '                return 0', '            }', '            if r.error != null {',
                 '                return r.error', '            }', '            return r', '        }',
                 '        _ => {', f'            let r: u64!Failure = step{d}(next, left - 1, end)',
                 '            if r.error != null {', '                return Failure.Quiet', '            }', '            return r +% 7', '        }',
                 '    }', '}']
    body += [*NUMBER.splitlines(), '', 'fn main(args: []String, io: std::Io) u8!Failure {', '    for arg in args[4..] {',
             '        if stdout::print("${arg.len()} ${arg:?}\\n", io).error != null {', '            return 99', '        }', '    }',
             f'    let n: u64 = try step0({number_argument(1)}, {number_argument(2)}, {number_argument(3)})',
             '    return u8.wrap(n)', '}']
    source = IMPORTS + 'import std::stdout\n\n' + '\n'.join(body) + '\n'
    lines, launches = source.splitlines(), []

    def walked(at, way, left, end):
        """What a step gives: a value and no places, or an error's text and its places."""
        def place(text, kind, function=f'step{at}'):
            line, column = located(lines, function, text)
            return f'main.kova:{line}:{column} in {function} ({kind})'
        if left == 0:
            tried = place(f'try {end}(', 'try')
            if end == 'coded':
                return f'Failure.Coded{{ n: {way} }}', [place('Failure.Coded', 'returned', 'coded'), tried]
            if end == 'wrapped':
                cause = f'Cause.Denied{{ tries: {way // 2} }}' if way % 2 else 'Cause.Missing'
                made = place(cause.partition('{')[0], 'returned', 'caused')
                return f'Failure.Wrapped{{ cause: {cause}, at: {way} }}', [made, place('Failure.Wrapped', 'wrapped', 'wrapped'), tried]
            return way * 3 + 1, None
        value, places = walked(calls[at][way % 4], way // 4, left - 1, end)
        if places is None:
            return (value ^ 1, value + 5, value, value + 7)[way % 4] % 2 ** 64, None
        if way % 4 < 2:
            return value, [*places, tried_at(at, way % 4)]
        return (value, places) if way % 4 == 2 else ('Failure.Quiet', [place('Failure.Quiet', 'returned')])

    def tried_at(at, site):
        line, column = located(lines, f'step{at}', ('(try step', '= try step')[site])
        return f'main.kova:{line}:{column + (1, 2)[site]} in step{at} (try)'

    words = ['', ' ', 'two words', '--flag=1', "it's", 'a "quote"', 'back\\slash', 'tab\there', 'line\nbreak', 'été', '山田', '$HOME', '*', 'x' * 300]
    for n in range(48):
        depth, end = (n // 3 * 5) % 24, ends[n % 3]
        # A route's steps, mostly those that add a place.
        way = rng.randrange(3)
        for _ in range(depth):
            way = way * 4 + rng.choice((0, 0, 0, 1, 1, 1, 1, 2, 3 if n % 4 == 0 else 2))
        given = words if n == 0 else [rng.choice(words) for _ in range(rng.randrange(4))]
        value, places = walked(0, way, depth, end)
        args = (str(way), str(depth), str(ends.index(end)), *given)
        out = [f'{len(word.encode())} "{quoted(word.encode()).decode()}"\n' for word in given]
        launch = Launch(b'', ''.join(out).encode(), labels=tuple(f'args[{i + 4}]' for i in range(len(out))) if n == 0 else (), args=args)
        if places is None:
            launch = replace(launch, status=value & 255)
        else:
            line, column = located(lines, 'main', 'try step0(')
            places.append(f'main.kova:{line}:{column} in main (try)')
            more = len(places) - 16
            places[16:] = [f'... {more} site{"s" if more > 1 else ""} omitted'] if more > 0 else []
            launch = replace(launch, status=1, stderr=f'{value}\n'.encode(), trace=''.join(f'  {x}\n' for x in ['error trace:', *places]).encode()[2:])
        launches.append(launch)
    return Program('routes', source, tuple(launches), ('            return got +% 5', '            return got +% 6'))


REPORTS = """enum Fault implements std::Error {
    Odd {
        n: u64,
    },
}

fn halved(n: u64) u64!Fault {
    if n % 2 != 0 {
        return Fault.Odd{ n: n }
    }
    return n / 2
}

fn quartered(n: u64) u64!Fault {
    return try halved(try halved(n))
}

fn third(n: u64) u64 {
    if n % 3 != 0 {
        panic("${n} is not a multiple of 3")
    }
    return n / 3
}
"""


def reports(seed=1954):
    """`kova test` runs every test, in the order written, and says how each ended (docs/tests.md "Test Output",
    "Panic Tests"): a comparison that doesn't hold with its value, an error with its route, a panic with its trace."""
    rng = random.Random(seed)
    body, report, passed, total = REPORTS.splitlines(), [], 0, 60
    prelude = IMPORTS + 'import std::testing\n\n'
    first = prelude.count('\n')
    lines = (prelude + '\n'.join(body)).splitlines()
    odd, inner, outer, thrown = (located(lines, *x) for x in (('halved', 'Fault.Odd'), ('quartered', 'try halved(n)'), ('quartered', 'try halved(try'),
                                                             ('third', 'panic(')))

    def at(place):
        return f'main.test.kova:{place[0]}:{place[1]}'

    for i in range(total):
        kind, n = ('sum', 'error', 'panic', 'expected')[i % 4], rng.randrange(1, 500)
        name = f'{kind} {i} of {n}'
        body += ['', '']
        line = first + len(body) + 1
        detail, header = [], ''
        if kind == 'sum':
            right = rng.random() < .5
            want = n * 3 + (0 if right else rng.randrange(1, 9))
            statement = f'testing::expect(third({n * 9}) == {want})'
            if not right:
                detail = [f'panic: expect failed: third({n * 9}) == {want}', f'  third({n * 9}): {n * 3} at {at((line, 5))}',
                          f'  in test "{name}" {at((line, 5))}']
        elif kind == 'error':
            statement = f'testing::expect(try quartered({n}) == {n // 4})'
            if n % 4:
                tried = (line, 21)
                detail = [f'an error left the test through the `try` at {at(tried)}: Fault.Odd{{ n: {n if n % 2 else n // 2} }}', 'error trace:',
                          f'  {at(odd)} in halved (returned)', f'  {at(inner if n % 2 else outer)} in quartered (try)', f'  {at(tried)} in {name} (try)']
        else:
            panics, call = n % 3 != 0, (line, 21)
            statement = f'testing::expect(third({n}) == {n // 3})'
            if panics:
                room = len(f'test "{name}"')
                detail = [f'panic: {n} is not a multiple of 3 at {at(thrown)}', f'  in {"third":<{room}} {at(thrown)}', f'  in test "{name}" {at(call)}']
            if kind == 'expected':
                start = rng.choice((f'{n} is', f'{n} is not a multiple of 3', 'is not a multiple'))
                header = f' panics "{start}"'
                if not panics:
                    detail = [f'wanted a panic whose message starts with "{start}"; it ended with no panic']
                elif start[0] == 'i':
                    detail.insert(0, f'wanted a panic whose message starts with "{start}"; its panic\'s message doesn\'t start with that')
                else:
                    detail = []
        body[-1:] = [f'test "{name}"{header} {{', f'    {statement}', '}']
        passed += not detail
        report += [f'{"FAIL" if detail else "pass"}  main.test.kova "{name}"', *(f'      {x}' for x in detail)]
    report.append(f'{total} tests: {passed} passed, {total - passed} failed')
    return Program('reports', prelude + '\n'.join(body) + '\n', (Launch(b'', '\n'.join([*report, '']).encode(), labels=tuple(report), status=1),),
                   ('    return n / 3', '    return n / 3 + n / 1000'), tests=True)


FILES = """import std
import std::fs

fn mix(h: u64, n: u64) u64 {
    return (h ^ n) *% 0x100000001b3
}

fn sum(bytes: []u8) u64 {
    var h: u64 = u64(bytes.len())
    for b in bytes {
        h = mix(h, u64(b))
    }
    return h
}

// Lower-case letters in lines whose length comes from `seed`.
fn pattern(n: u64, seed: u64) List<u8> {
    var out = List<u8>.new()
    for i in 0..<n {
        if (seed + i) % (seed % 61 + 2) == 0 {
            out->push(10)
        } else {
            out->push(u8(97 + (seed ^ i) % 26))
        }
    }
    return out
}

fn write(
    path: String,
    if_exists: fs::IfExists,
    n: u64,
    k: u64,
    seed: u64,
    io: std::Io,
) !std::IoError {
    var to = try fs::FileWriter.open_mode(path, if_exists, 0o600, io)
    for i in 0..<k {
        try to->write(pattern(n, seed + i), io)
    }
}

fn buffered(path: String, n: u64, k: u64, seed: u64, io: std::Io) !std::IoError {
    var out = std::BufferedWriter<fs::FileWriter>.new(
        try fs::FileWriter.open_mode(path, fs::IfExists.Truncate, 0o600, io),
    )
    for i in 0..<k {
        try out->write(pattern(n, seed + i), io)
    }
    try (own out).finish(io)
}

fn whole(path: String, limit: usize, io: std::Io) String!std::IoError {
    var from = try fs::FileReader.open(path, io)
    let text: String = try from->read_all(limit, io)
    return "${text.len()} ${sum(text)}"
}

fn pieces(path: String, size: usize, io: std::Io) String!std::IoError {
    var from = try fs::FileReader.open(path, io)
    var buf = List<u8>.filled(size, 0)
    var h: u64 = 0
    var n: u64 = 0
    for let piece = try from->read(mut buf, io) {
        if piece.len() == 0 {
            panic("an empty piece")
        }
        for b in piece {
            h = mix(h, u64(b))
        }
        n += u64(piece.len())
    }
    return "${n} ${h}"
}

fn part(path: String, at: u64, size: usize, io: std::Io) String!std::IoError {
    let from: fs::FileReader = try fs::FileReader.open(path, io)
    var buf = List<u8>.filled(size, 0)
    try from.read_exact_at(at, mut buf, io)
    return "${sum(buf)}"
}

fn patched(
    path: String,
    if_missing: fs::IfMissing,
    at: u64,
    n: u64,
    seed: u64,
    io: std::Io,
) String!std::IoError {
    var f = try fs::RandomAccessFile.open_mode(path, if_missing, 0o600, io)
    try f->write_at(at, pattern(n, seed), io)
    return "${(try f.stat(io)).size}"
}

fn resized(path: String, n: u64, io: std::Io) !std::IoError {
    var f = try fs::RandomAccessFile.open(path, fs::IfMissing.Fail, io)
    try f->set_size(n, io)
}

fn drafted(path: String, n: u64, seed: u64, kept: bool, io: std::Io) !std::IoError {
    var draft = try fs::Draft.open_mode(path, 0o600, io)
    try draft->write(pattern(n, seed), io)
    if kept {
        try (own draft).finish(io)
    } else {
        (own draft).discard()
    }
}

fn rows(path: String, longest: usize, io: std::Io) String!std::IoError {
    var input = std::BufferedReader<fs::FileReader>.new(try fs::FileReader.open(path, io))
    var h: u64 = 0
    var n: u64 = 0
    for let line = try input->read_line(longest, io) {
        h = mix(h, sum(line))
        n += 1
    }
    return "${n} ${h}"
}

fn told(path: String, io: std::Io) String!std::IoError {
    let s: ?fs::Stat = try fs::stat(path, io)
    if s == null {
        return "nothing"
    }
    if s.kind == fs::Kind.Dir {
        return "dir"
    }
    return "${s.size} ${s.mode}"
}

fn listed(path: String, io: std::Io) String!std::IoError {
    let entries: ?List<fs::DirEntry> = try fs::readdir(path, io)
    if entries == null {
        return "nothing"
    }
    var out: String = "has"
    for e in entries {
        out->append(" ${e.name}:${e.kind:?}")
    }
    return out
}

fn walked(path: String, io: std::Io) String!std::IoError {
    var walk = try fs::Walk.open(path, io)
    var out: String = "walk"
    for let e = try walk->next(io) {
        out->append(" ${e.path}:${e.depth}")
    }
    return out
}

fn step(op: u64, a: String, b: String, n: u64, k: u64, seed: u64, io: std::Io) String!std::IoError {
    match op {
        0 => try write(a, fs::IfExists.Truncate, n, k, seed, io)
        1 => try write(a, fs::IfExists.Append, n, k, seed, io)
        2 => try write(a, fs::IfExists.Fail, n, k, seed, io)
        3 => return try whole(a, usize(n), io)
        4 => return try pieces(a, usize(k), io)
        5 => return try part(a, n, usize(k), io)
        6 => return try patched(a, fs::IfMissing.Create, n, k, seed, io)
        7 => return try patched(a, fs::IfMissing.Fail, n, k, seed, io)
        8 => try resized(a, n, io)
        9 => try fs::rename(a, b, io)
        10 => try fs::remove(a, io)
        11 => return try told(a, io)
        12 => return try listed(a, io)
        13 => try drafted(a, n, seed, true, io)
        14 => try drafted(a, n, seed, false, io)
        15 => try buffered(a, n, k, seed, io)
        16 => return try rows(a, usize(k), io)
        17 => try fs::mkdir(a, io)
        18 => try fs::chmod(a, u32(n), io)
        _ => return try walked("work", io)
    }
    return "done"
}

fn run(io: std::Io) !std::IoError {
    let names: [NAMES]String = [
PATHS
    ]
    var input = std::BufferedReader<fs::FileReader>.new(fs::FileReader.stdin(io))
    var out = std::BufferedWriter<fs::FileWriter>.new(fs::FileWriter.stdout(io))
    for let line = try input->read_line(80, io) {
        var xs = List<u64>.new()
        for word in line.split(" ") {
            xs->push(u64.parse(word) ?? 0)
        }
        let got: String!std::IoError = step(
            xs[0],
            names[usize(xs[1])],
            names[usize(xs[2])],
            xs[3],
            xs[4],
            xs[5],
            io,
        )
        if got.error != null {
            try out->write("error: ${got.error}\\n", io)
        } else {
            try out->write("${got}\\n", io)
        }
    }
    try (own out).finish(io)
}

fn main(io: std::Io) !std::IoError {
    try fs::mkdir("work", io)
    try run(io)
    try fs::remove_tree("work", io)
}
"""
# docs/io.md "IoError".
IO_ERRORS = {'exists': 'the file already exists', 'dir': 'it is a directory', 'long': 'the line is longer than the longest the reader takes',
             'part': 'a part of the path is not a directory', 'full': 'the directory is not empty', 'none': 'no such file or directory',
             'large': 'longer than the limit of the read', 'end': 'unexpected end of file or stream'}


class Disk:
    """Names and bytes as docs/files-and-os.md and each function's own documentation describe them. `None` is a directory."""
    def __init__(self):
        self.at, self.modes = {'work': None}, {}

    def pattern(self, n, seed):
        return bytes(10 if (seed + i) % (seed % 61 + 2) == 0 else 97 + (seed ^ i) % 26 for i in range(n))

    def sum(self, data, h=None):
        h = len(data) if h is None else h
        for b in data:
            h = mix(h, b)
        return h

    def parent(self, path):
        """What stops a call that needs the directory of `path`."""
        parts = path.split('/')
        for n in range(1, len(parts)):
            above = '/'.join(parts[:n])
            if above not in self.at:
                return 'none'
            if self.at[above] is not None:
                return 'part'

    def below(self, path):
        return sorted((p for p in self.at if p.startswith(path + '/')), key=lambda p: p.encode().split(b'/'))

    def opened(self, path):
        """What stops a call that opens the file at `path`."""
        return self.parent(path) or ('none' if path not in self.at else 'dir' if self.at[path] is None else None)

    def put(self, path, data):
        if path not in self.at:
            self.modes[path] = 0o600  # As each call that makes one asks; no usual umask takes any of it away.
        self.at[path] = data

    def step(self, op, a, b, n, k, seed):
        """The text a step gives; `(name,)` for an error; None where the rules don't say what comes of it."""
        stopped, old = self.opened(a), self.at.get(a)
        written = b''.join(self.pattern(n, seed + i) for i in range(k)) if op in (0, 1, 2, 15) else b''
        if op == 2 and stopped in ('dir', None):
            return ('exists',)
        if op in (0, 1, 2, 6, 13, 14, 15) and stopped == 'none' and not self.parent(a):
            stopped = None  # These make the file.
        if op in (13, 14) and stopped == 'dir':
            return None
        if stopped and op not in (9, 10, 11, 12, 17, 18, 19):
            return (stopped,)
        match op:
            case 0 | 2 | 15:
                self.put(a, written)
            case 1:
                self.put(a, (old or b'') + written)
            case 3:
                return ('large',) if len(old) > n else f'{len(old)} {self.sum(old)}'
            case 4:
                return f'{len(old)} {self.sum(old, 0)}'
            case 5:
                return ('end',) if n + k > len(old) else str(self.sum(old[n:n + k]))
            case 6 | 7:
                old = (old or b'').ljust(n, b'\0')
                self.put(a, old[:n] + self.pattern(k, seed) + old[n + k:])
                return str(len(self.at[a]))
            case 8:
                self.put(a, old[:n].ljust(n, b'\0'))
            case 9:
                return self.rename(a, b)
            case 10:
                if self.parent(a) == 'part':
                    return None
                if a in self.at and self.below(a):
                    return ('full',)
                self.at.pop(a, None)
            case 11:
                return 'nothing' if a not in self.at else 'dir' if old is None else f'{len(old)} {self.modes[a]}'
            case 12:
                if stopped in ('none', 'part'):
                    return 'nothing' if stopped == 'none' else None
                if stopped != 'dir':
                    return ('part',)
                return ' '.join(['has', *(f'{p.rpartition("/")[2]}:fs::Kind.{"Dir" if self.at[p] is None else "File"}' for p in self.below(a)
                                          if '/' not in p[len(a) + 1:])])
            case 13:
                self.put(a, self.pattern(n, seed))
            case 16:
                if not old:
                    return '0 0'
                lines, h = old.removesuffix(b'\n').split(b'\n'), 0
                if any(len(line) > k for line in lines):
                    return ('long',)
                for line in lines:
                    h = mix(h, self.sum(line))
                return f'{len(lines)} {h}'
            case 17:
                parts = a.split('/')
                for i in range(1, len(parts) + 1):
                    if self.at.setdefault('/'.join(parts[:i])) is not None:
                        return ('exists',)
            case 18:
                if stopped in ('none', 'part'):
                    return (stopped,)
                if stopped == 'dir':
                    return None
                self.modes[a] = n
            case 19:
                return ' '.join(['walk', *(f'{p}:{p.count("/")}' for p in self.below('work'))])
        return 'done'

    def rename(self, a, b):
        """POSIX's `rename`."""
        missing = self.parent(a) or ('none' if a not in self.at else None)
        if missing or self.parent(b):
            return None if missing and self.parent(b) else (missing or self.parent(b),)
        if a == b:
            return 'done'
        if (a + '/').startswith(b + '/') or (b + '/').startswith(a + '/'):
            return None
        if b in self.at and (self.at[a] is None) != (self.at[b] is None):
            return ('dir',) if self.at[b] is None else ('part',)
        if self.below(b):
            return None if self.at[a] is not None else ('full',)
        for p in [a, *self.below(a)]:
            to = b + p[len(a):]
            self.at[to] = self.at.pop(p)
            if p in self.modes:
                self.modes[to] = self.modes[p]
        return 'done'


def files(seed=1969):
    """Files and directories beside a model of their names and bytes: every way to open, read, write, replace, move and list them, and
    the error each gives where it can't."""
    rng, disk = random.Random(seed), Disk()
    paths = ('work/a', 'work/b', 'work/B.txt', 'work/sub', 'work/sub/d', 'work/sub/e', 'work/none/f', 'work/a/g')
    sizes = (0, 1, 7, 80, 500, 4095, 4096, 4097, 9000)
    script, expected, labels = [], [], []
    while len(script) < 1500:
        op, a, b = rng.randrange(20), rng.randrange(len(paths)), rng.randrange(len(paths))
        size = len(disk.at.get(paths[a]) or b'')
        near = [x for x in (size - 1, size, size + 1, size // 2) if x >= 0]
        n, k = rng.choice((*sizes, *near, *near)), rng.choice((1, 2, 3))
        if op == 4:
            k = rng.choice((1, 3, 64, 4096, 5000))
        elif op == 5:
            k = rng.choice((1, 2, 100))
        elif op in (6, 7):
            k = rng.choice((1, 90, 5000))  # An empty write past the end is no write.
        elif op == 16:
            k = rng.choice((5, 40, 61, 62, 4096))
        elif op == 18:
            n = rng.choice((0o600, 0o644, 0o755, 0o640))
        if op in (10, 17) and rng.random() < .5:
            continue  # Fewer of the steps that clear the disk or fill it with directories.
        mark = rng.randrange(1000)
        text = disk.step(op, paths[a], paths[b], n, k, mark)
        if text is None:
            continue
        script.append(f'{op} {a} {b} {n} {k} {mark}\n')
        expected.append((f'error: {IO_ERRORS[text[0]]}' if isinstance(text, tuple) else text) + '\n')
        labels.append(f'step {len(script)}, {script[-1].strip()} at {paths[a]}')
    source = FILES.replace('NAMES', str(len(paths))).replace('PATHS', '\n'.join(f'        "{p}",' for p in paths))
    return Program('files', source, (Launch(''.join(script).encode(), ''.join(expected).encode(), labels=tuple(labels)),),
                   ('try from.read_exact_at(at, mut buf, io)', 'try from.read_exact_at(at / 2, mut buf, io)'))


# What each core section computes, beside core_computed.SECTIONS.
SECTIONS = {
    'text': (strings, literals),
    'bulk-memory': (moves,),
    'asan-lifetimes': (lifetimes,),
    'c-calls': (callees,),
    'c-hosts': (exports,),
    'entries': (routes, reports),
    'io-traces': (traces, files),
    'discovery': (graph,),
}
