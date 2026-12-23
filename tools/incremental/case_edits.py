"""Small edits of the test cases, for reuse.py: each changes one property of one declaration.

The cases have every feature of the language, most of them alone, where the programs that the other lanes edit have the common
ones. A case is mostly one file, and what an edit does to a body of the same file is easy to find. So each case is also
taken apart: every declaration gets a file of its own in the same module, and only one of those is edited.
"""
import re

import mutate

IMPORT = re.compile(r'^import (\S+?)(?: as (\w+))?\n', re.M)
FIELD = re.compile(r'^    (pub )?(\w+): (.+?),( //.*)?\n', re.M)
VARIANT = re.compile(r'^    ([A-Z]\w*)( \{.*\})?( = .*)?,\n', re.M)
TYPES = ('u8', 'u32', 'i64', 'usize', 'bool', 'f64', 'String', 'List<u32>', '?u32', '[4]u8', '?Ptr<u8>', 'fn(u32) u32')
VALUES = {'String': '"m"', 'List<u32>': 'List<u32>.new()', '?u32': 'null', '?Ptr<u8>': 'null', 'bool': 'false', 'f64': '0.5'}
CONSTRAINTS = ('std::Equality', 'std::Order', 'std::Hash', 'std::Clone', 'std::Integer', 'std::Number', 'std::AnyThread')


def apart(files):
    """The program with each declaration of a module in a file of its own; None if it isn't one that can be."""
    out, some = {}, False
    package = 'kova.toml' in files
    tests = [path for path in files if path.endswith('.test.kova')]
    for path, text in files.items():
        whole = not path.endswith('.kova') or path in tests or (package and not path.startswith(('src/', 'cmd/')))
        if whole:
            if package or path.endswith('.test.kova'):
                out[path if package else 'src/' + path] = text
            continue
        lines, found = mutate.scan(path, text)
        folder, _, name = (path if package else 'src/' + path).rpartition('/')
        if len(found) < 2:
            out[f'{folder}/{name}'] = text
            continue
        head = ''.join(lines[:found[0].start])
        imports = [(m[0], (m[2] or m[1].split('::')[-1])) for m in IMPORT.finditer(head)]
        ends, left = 0, []
        for i, d in enumerate(found):
            start = found[i - 1].end if i else found[0].start
            body = ''.join(lines[start:d.end]).strip('\n') + '\n'
            uses = ''.join(line for line, bind in imports if re.search(rf'\b{re.escape(bind)}::', body))
            is_main = d.kind == 'fn' and d.name == 'main' and not d.receiver
            if is_main or i == 0 and not any(e.name == 'main' for e in found):
                left.append((uses, body))
            else:
                out[f'{folder}/{name[:-5]}_{i}.kova'] = (uses + '\n' if uses else '') + body
                some = True
            ends = d.end
        rest = ''.join(lines[ends:]).strip('\n')
        used = sorted({line for uses, _ in left for line in uses.splitlines(True)})
        out[f'{folder}/{name}'] = ''.join(used) + '\n' * bool(used) + '\n'.join(body for _, body in left) + (rest + '\n' if rest else '')
    if not some:
        return None
    if not package:
        out['kova.toml'] = 'name = "app"\nversion = "0.1.0"\n'
    return out


def sub(text, m, new, group=0):
    return text[:m.start(group)] + new + text[m.end(group):]


def cut_list(text):
    """The spans of what `text` lists between commas outside of brackets."""
    spans, depth, start = [], 0, 0
    for i, c in enumerate(text):
        if c in '([{<':
            depth += 1
        elif c in ')]}' or (c == '>' and text[i - 1] not in '-='):
            depth -= 1
        elif c == ',' and depth == 0:
            spans.append((start, i))
            start = i + 1
    return spans + [(start, len(text))] if text[start:].strip() else spans


def head_of(d):
    head, body = mutate.body_split(d)
    return head, body


def parameters(head):
    """Where the last list of parameters of a function's head is."""
    at = head.find('fn')
    depth, start, found = 0, None, []
    for i in range(max(at, 0), len(head)):
        if head[i] == '(':
            if depth == 0:
                start = i + 1
            depth += 1
        elif head[i] == ')':
            depth -= 1
            if depth == 0:
                found.append((start, i))
    named = [span for span in found if ':' in head[span[0]:span[1]] or not head[span[0]:span[1]].strip()]
    return named[-1] if named else None


def of_function(d, rng):
    head, body = head_of(d)
    if not body:
        return
    span = parameters(head)
    if span:
        a, b = span
        inside = head[a:b]
        parts = [inside[i:j].strip() for i, j in cut_list(inside)]
        is_receiver = re.search(r'fn \($', head[:a]) is not None

        def with_(parts):
            return head[:a] + ', '.join(parts) + head[b:] + body
        if parts and not is_receiver:
            i = rng.randrange(len(parts))
            yield 'a parameter less', with_(parts[:i] + parts[i + 1:])
            yield 'the parameters turned', with_(parts[::-1])
            name, _, kind = parts[i].partition(': ')
            for word in ('own ', 'mut '):
                if kind.startswith(word):
                    yield f'a parameter without {word}', with_(parts[:i] + [f'{name}: {kind[4:]}'] + parts[i + 1:])
                elif not kind.startswith(('own ', 'mut ')):
                    yield f'a parameter with {word}', with_(parts[:i] + [f'{name}: {word}{kind}'] + parts[i + 1:])
            yield 'a parameter may be null', with_(parts[:i] + [re.sub(r': (own |mut )?\??', lambda m: f': {m[1] or ""}?', parts[i], count=1)] + parts[i + 1:])
            yield 'a parameter of another type', with_(parts[:i] + [f'{name}: {rng.choice(TYPES)}'] + parts[i + 1:])
        if not is_receiver:
            yield 'a parameter more', with_(parts + [f'mx: {rng.choice(TYPES)}'])
        result = head[b + 1:].rstrip()[:-1].strip()
        after = head[b + 1:]
        if not is_receiver and '\n' not in after.rstrip():
            for what, new in (('no result', ''), ('a result that may be null', '?' + result), ('another result', rng.choice(TYPES)),
                              ('a result that is an error', (result + '!std::Error')), ('a result in the first parameter', f'{result} in {parts[0].split(":")[0]}' if parts else result)):
                if new.strip() != result:
                    yield what, head[:b + 1] + (' ' + new if new else '') + ' {\n' + body
    if m := re.search(r'(?:fn|iterator) \((\w+): (mut |own )?', head):
        yield 'another receiver', sub(head, m, rng.choice([w for w in ('mut ', 'own ', '') if w != (m[2] or '')]), 2) + body if m[2] else head[:m.end()] + rng.choice(('mut ', 'own ')) + head[m.end():] + body
    lines = body.splitlines(True)
    inner = [i for i, line in enumerate(lines) if re.match(r'    \S', line) and not line.startswith('    }')]
    if inner:
        i = rng.choice(inner)
        yield 'a line less', head + ''.join(lines[:i] + lines[i + 1:])
        yield 'an unknown name', head + ''.join(lines[:i] + ['    mx_unknown(1)\n'] + lines[i:])
        yield 'a body that only stops', head + '    panic("mx")\n}\n'
        yield 'a value unused', head + ''.join(lines[:i] + ['    let mx_n: u32 = 1\n'] + lines[i:])


def of_type(d, rng):
    text = d.text
    fields = list(FIELD.finditer(text)) if d.kind == 'struct' else []
    if fields:
        m = rng.choice(fields)
        yield 'a field less', sub(text, m, '')
        yield 'a field is pub or not', sub(text, m, m[0].replace('pub ', '', 1) if m[1] else '    pub ' + m[0][4:])
        kind = rng.choice(TYPES)
        yield f'a field of {kind}', sub(text, m, kind + (f' = {VALUES.get(kind, "0")}' if ' = ' in m[3] and kind in VALUES else ''), 3)
        yield 'a field may be null', sub(text, m, '?' + m[3].split(' = ')[0], 3)
        yield 'a field with or without a default', sub(text, m, m[3].split(' = ')[0] if ' = ' in m[3] else m[3] + ' = ' + VALUES.get(m[3], '0'), 3)
        if len(fields) > 1:
            yield 'the first field last', sub(text[:fields[-1].end()] + fields[0][0] + text[fields[-1].end():], fields[0], '')
    if d.kind == 'struct' and '{\n' in text:
        at = text.rfind('}')
        for kind in rng.sample(('String', 'List<u32>', '?Ptr<u8>', 'u32', '?std::Mutex<u32>', 'std::Duration', 'fn(u32) u32', '[2097152]u64'), 3):
            value = VALUES.get(kind, 'null' if kind[0] == '?' else '0')
            yield f'a field more, {kind}', text[:at] + f'    mx: {kind} = {value},\n' + text[at:]
            yield f'a pub field without default more, {kind}', text[:at] + f'    pub mx: {kind},\n' + text[at:]
    variants = list(VARIANT.finditer(text)) if d.kind == 'enum' else []
    if variants:
        m = rng.choice(variants)
        yield 'a variant less', sub(text, m, '')
        yield 'a variant more', text[:m.start()] + '    Mx,\n' + text[m.start():]
        yield 'a variant with a field', sub(text, m, f'    {m[1]} {{ mx: String }},\n')
        yield 'a variant alone', sub(text, m, f'    {m[1]},\n')
        if len(variants) > 1:
            yield 'the first variant last', sub(text[:variants[-1].end()] + variants[0][0] + text[variants[-1].end():], variants[0], '')


def of_interface(d, rng):
    lines = d.text.splitlines(True)
    inner = [i for i, line in enumerate(lines) if line.startswith('    fn ')]
    if inner:
        i = rng.choice(inner)
        yield 'a function less', ''.join(lines[:i] + lines[i + 1:])
        yield 'a function more', ''.join(lines[:i] + ['    fn (x: Self).mx() u32\n'] + lines[i:])
        yield 'the functions turned', ''.join(line for k, line in enumerate(lines) if k not in inner[1:])[:-2] + ''.join(lines[k] for k in inner[:0:-1]) + '}\n'
        yield 'a function changes what it is of', ''.join(lines[:i] + [lines[i].replace(': Self)', ': mut Self)', 1).replace(').', ')->', 1) if ': Self)' in lines[i] else lines[i].replace(': mut Self)', ': Self)', 1).replace(')->', ').', 1)] + lines[i + 1:])
        yield 'a function gives something else', ''.join(lines[:i] + [re.sub(r'\)( [^()]*)?\n$', f') {rng.choice(TYPES)}\n', lines[i])] + lines[i + 1:])
    if m := re.search(r' extends ([^{]+) \{', d.header):
        yield 'it extends nothing', d.text.replace(m[0], ' {', 1)


def of_any(d, rng, found):
    text, header = d.text, d.header
    if d.pub:
        yield 'not pub', text.replace(header, header[4:], 1)
    elif d.kind != 'test':
        yield 'pub', text.replace(header, 'pub ' + header, 1)
    if header.startswith('export '):
        yield 'not exported', text.replace(header, header[7:], 1)
    if m := re.search(r'<(\w+)(: [^,>]+)?', header):
        yield 'a constraint less' if m[2] else 'a constraint', text.replace(header, sub(header, m, f'<{m[1]}' + ('' if m[2] else ': ' + rng.choice(CONSTRAINTS))), 1)
        if m[2]:
            yield 'a constraint more', text.replace(header, sub(header, m, m[0] + ' & ' + rng.choice(CONSTRAINTS)), 1)
    if d.kind in ('struct', 'enum'):
        if m := re.search(r' if ([^{]+)(?= \{)', header):
            yield 'no condition', text.replace(header, sub(header, m, ''), 1)
        if d.kind == 'struct' and '<' not in header and d.name:
            name = d.name
            yield 'an alias of a number instead', f'{"pub " * d.pub}type {name} = u32\n'
            yield 'an alias of a list instead', f'{"pub " * d.pub}type {name} = List<u8>\n'
            yield 'an enum instead', f'{"pub " * d.pub}enum {name} {{\n    One,\n    Two,\n}}\n'
    for mark in re.finditer(r'^( *)#\w+(\(.*\))?\n', text, re.M):
        yield 'a mark less', sub(text, mark, '')
    if d.kind == 'const':
        if m := re.search(r': ([^=]+) = (.*)$', header.rstrip('\n')):
            yield 'another value', text.replace(header, sub(header, m, rng.choice(('0', '1', '255', '256', '70000', '-1', '"m"', 'true', '1.5')), 2), 1)
            yield 'another type', text.replace(header, sub(header, m, rng.choice(TYPES), 1), 1)
    if d.kind == 'type':
        if m := re.search(r'= (.*)$', header.rstrip('\n')):
            yield 'an alias of another type', text.replace(header, sub(header, m, rng.choice(TYPES), 1), 1)
    if d.name and len(d.name) > 1 and re.match(r'\w', d.name):
        # The name of another one of its kind: a second of one name, and one that is gone.
        others = [e.name for e in found if e.kind == d.kind and e.name and e.name != d.name and re.match(r'\w', e.name)]
        if others:
            yield 'the name of another', text.replace(header, mutate.word_sub(header, d.name, rng.choice(others)), 1)
        yield 'another name', text.replace(header, mutate.word_sub(header, d.name, d.name + '_mx' if d.kind != 'struct' else d.name + 'mx'), 1)
    if m := re.search(r'"([^"\\$\n]+)"', text):
        yield 'another text', sub(text, m, m[1] + 'mx', 1)
    numbers = list(re.finditer(r'(?<![\w.])\d+(?![\w.])', text))
    if numbers:
        yield 'another number', sub(text, rng.choice(numbers), str(rng.choice((0, 1, 7, 255, 256, 65536, 1 << 25))))


def edits(files, rng):
    """All edits of one declaration, as (what, {path: text})."""
    out, scanned = [], {path: mutate.scan(path, text) for path, text in files.items() if path.endswith('.kova')}
    every = [d for _, found in scanned.values() for d in found]
    for path, (lines, found) in scanned.items():
        for d in found:
            makes = [of_any(d, rng, every)]
            if d.kind in ('fn', 'iterator'):
                makes.append(of_function(d, rng))
            elif d.kind in ('struct', 'enum'):
                makes.append(of_type(d, rng))
            elif d.kind == 'interface':
                makes.append(of_interface(d, rng))

            def put(text):
                return ''.join(lines[:d.start]) + text + ''.join(lines[d.end:])
            of = f'{path}: {d.kind} {d.receiver + "." if d.receiver else ""}{d.name}'
            for make in makes:
                for what, text in make:
                    if text is None or text == d.text:
                        continue
                    new = put(text)
                    if 'std::' in text and not re.search(r'^import std$', new, re.M):
                        new = 'import std\n' + ('' if new.startswith('import') else '\n') + new
                    out.append((f'{of}: {what}', {path: new}))
            out.append((f'{of}: gone', {path: put('')}))
            others = [other for other in scanned if other != path and other.rpartition('/')[0] == path.rpartition('/')[0]
                      and not other.endswith('.test.kova') and d.kind != 'test']
            if others:
                to = rng.choice(others)
                moved = IMPORT.findall(files[path])
                have = IMPORT.findall(files[to])
                need = ''.join(f'import {what}{" as " + name if name else ""}\n' for what, name in moved if (what, name) not in have)
                out.append((f'{of}: moves to {to}', {path: put(''), to: need + files[to].rstrip('\n') + '\n\n' + d.text}))
                out.append((f'{of}: twice, also in {to}', {to: need + files[to].rstrip('\n') + '\n\n' + d.text}))
        for m in IMPORT.finditer(files[path]):
            out.append((f'{path}: no {m[0].strip()}', {path: sub(files[path], m, '')}))
        if not path.endswith('main.kova'):
            out.append((f'{path}: gone', {path: None}))
        out.append((f'{path}: a comment above', {path: '// mx\n\n' + files[path]}))
    return out


def chains(files, rng, count):
    """`count` programs in turn, as (what, files), each one or two edits from `files` or from the one before."""
    singles = edits(files, rng)
    if not singles:
        return
    now, said = dict(files), []
    for i in range(count):
        if i % 6 == 5:
            now, said = dict(files), []
            yield 'all as it was', now
            continue
        if i % 3 == 0:
            now, said = dict(files), []
        for _ in range(rng.choice((1, 1, 1, 2, 3))):
            of = [one for one in (singles if not said else edits({p: t for p, t in now.items() if t is not None}, rng))]
            if not of:
                break
            # A declaration that many others follow has more edits than one that none does.
            groups = {}
            for what, change in of:
                groups.setdefault(what.rpartition(': ')[2].split(' to ')[0].split(' in ')[0], []).append((what, change))
            what, change = rng.choice(groups[rng.choice(sorted(groups))])
            now = now | change
            said = said + [what]
        yield ' and '.join(said), {path: text for path, text in now.items() if text is not None}
