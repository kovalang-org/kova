"""Edits of real programs that mostly make an error or a warning, for reuse.py: in the edited body, or in one that uses
what the edit changed. mutate.py's edits are of declarations and mostly change what is fine to what is fine."""
import re

import mutate

CALL = re.compile(r'(?<=[\s(!.>:])([a-z_]\w*)\(')
WORDS = {'if', 'for', 'match', 'return', 'fn', 'in', 'own', 'mut', 'try', 'panic'}


def arguments(text, at):
    """The spans of the arguments of the call whose `(` is at `at`; None if its end isn't found."""
    depth, spans, start, i = 0, [], at + 1, at
    while i < len(text):
        c = text[i]
        if c == '"':
            i += 1
            while i < len(text) and text[i] != '"':
                i += 2 if text[i] == '\\' else 1
        elif c == "'" and (char := re.compile(r"'(?:\\.[^']*|[^'\\])'").match(text, i)):
            i = char.end() - 1
        elif c in '([{':
            depth += 1
        elif c in ')]}':
            depth -= 1
            if depth == 0:
                return spans + [(start, i)] if text[start:i].strip() else spans
        elif c == ',' and depth == 1:
            spans.append((start, i))
            start = i + 1
        i += 1
    return None


def is_code(text, at):
    """Whether `at` is neither in a comment nor in a string of its line."""
    line = text[text.rfind('\n', 0, at) + 1:at]
    return '//' not in line and line.count('"') % 2 == 0


def spots(pattern, body):
    return [m for m in re.finditer(pattern, body, re.M) if is_code(body, m.start())]


def calls(body):
    found = [(m, arguments(body, m.end() - 1)) for m in CALL.finditer(body) if m[1] not in WORDS and is_code(body, m.start())]
    return [(m, spans) for m, spans in found if spans]


# Each makes one change to a function's body, or gives None.
def another_type(body, rng):
    if found := calls(body):
        start, end = rng.choice(rng.choice(found)[1])
        return body[:start] + re.match(r'\s*', body[start:end])[0] + rng.choice(('true', '"planted"', '0.5')) + body[end:]


def one_argument_less(body, rng):
    if found := calls(body):
        spans = rng.choice(found)[1]
        start, end = spans[-1]
        return body[:start - (len(spans) > 1)] + body[end:]


def moved_twice(body, rng):
    if found := spots(r'^( +)(?:let|var) [^\n]*\bown ([a-z_]\w*)[^\n]*\)\n', body):
        m = rng.choice(found)
        return body[:m.end()] + f'{m[1]}let planted = own {m[2]}\n' + body[m.end():]


def an_arm_less(body, rng):
    if found := spots(r'^ +[A-Za-z_:]*[A-Z]\w*\.[A-Z]\w*(?: as \w+)? => [^{\n]*\n', body):
        m = rng.choice(found)
        return body[:m.start()] + body[m.end():]


def no_try(body, rng):
    if found := spots(r'\btry ', body):
        m = rng.choice(found)
        return body[:m.start()] + body[m.end():]


def a_local_unused(body, rng):
    return '    let planted: u32 = 1\n' + body


def a_var_unchanged(body, rng):
    if found := spots(r'^ +let (?=\w+ =)', body):
        m = rng.choice(found)
        return body[:m.end() - 4] + 'var ' + body[m.end():]


def a_statement_less(body, rng):
    if found := spots(r'^ +(?!let |var |return|if |for |match |\}|//|break|continue|panic|try )[a-z_][\w.]*(?:->| = |\()[^\n{]*\)\n', body):
        m = rng.choice(found)
        return body[:m.start()] + body[m.end():]


def returned_twice(body, rng):
    if found := spots(r'^( +)return(?: [^\n{(]*)?\n', body):
        m = rng.choice(found)
        return body[:m.end()] + m[0] + body[m.end():]


def emptied(body, rng):
    """All that it alone used is unused now: functions, types, constants, imports."""
    return '    panic("planted")\n}\n'


# Each makes one change to a declaration's head: what is said is said of others.
def one_parameter_more(head, rng):
    if m := re.search(r'\b[a-z_]\w*(?:<[^(]*>)?\((?=[^()\n]*\)[^\n]*\{\n$)', head):
        return head[:m.end()] + ('_: bool' if head[m.end()] == ')' else '_: bool, ') + head[m.end():]


def private(head, rng):
    return re.sub(r'^pub ', '', head, count=1, flags=re.M) if re.search(r'^pub ', head, re.M) else None


def another_result(head, rng):
    if m := re.search(r'\) ([\w:]+) \{\n$', head):
        return head[:m.start(1)] + rng.choice([t for t in ('bool', 'String', 'u8') if t != m[1]]) + ' {\n'


def changes_its_value(head, rng):
    if m := re.search(r'^((?:pub )?fn \(\w+: )mut (.*?\))->', head, re.M):
        return head[:m.start()] + m[1] + m[2] + '.' + head[m.end():]
    if m := re.search(r'^((?:pub )?fn \(\w+: )(?!mut |own )(\w.*?\))\.', head, re.M):
        return head[:m.start()] + m[1] + 'mut ' + m[2] + '->' + head[m.end():]


# Each makes one change to a type.
def a_member_less(text, rng):
    if found := re.findall(r'^    (?:pub )?[A-Za-z_]\w*(?:: .*)?,\n', text, re.M):
        return text.replace(rng.choice(found), '', 1)


def a_variant_more(text, rng):
    return text[:text.rindex('}')] + '    Planted,\n' + text[text.rindex('}'):] if re.search(r'^(?:pub )?enum ', text, re.M) else None


def an_owner_more(text, rng):
    if re.search(r'^(?:pub )?struct [^\n]*\{\n', text, re.M):
        return text[:text.rindex('}')] + '    planted: List<String> = List<String>.new(),\n' + text[text.rindex('}'):]


def no_interface(text, rng):
    if m := re.search(r' implements (std::\w+)(?:, )?', text):
        return text[:m.start()] + (' implements ' if m[0].endswith(', ') else '') + text[m.end():]


def a_field_more(text, rng):
    """Without a default: whoever writes one, a constant and a field's default too, must give it."""
    if re.search(r'^(?:pub )?struct [^\n]*\{\n', text, re.M):
        return text[:text.rindex('}')] + '    planted: u32,\n' + text[text.rindex('}'):]


def a_default_less(text, rng):
    if found := re.findall(r'^    (?:pub )?\w+: [^\n=]+ = [^\n]+,\n', text, re.M):
        line = rng.choice(found)
        return text.replace(line, line.split(' = ')[0] + ',\n', 1)


BODIES = (another_type, one_argument_less, moved_twice, an_arm_less, no_try, a_local_unused, a_var_unchanged, a_statement_less,
          returned_twice, emptied)
HEADS = (one_parameter_more, private, another_result, changes_its_value)
TYPES = (a_member_less, a_variant_more, an_owner_more, no_interface, a_field_more, a_default_less)

PLAIN = {'bool': 'false', 'String': '"a"'} | {f'{sign}{bits}': '1' for sign in 'iu' for bits in (8, 16, 32, 64, 'size')}


# Types that no body makes one of or reads: an edit of one has its message outside of all bodies. Where a body has
# one too, all heads are checked again, and none that was forgotten is missed.
OWN = """struct PlantedItem {
    n: u32 = 1,
    on: bool = false,
}

enum PlantedKind {
    Blue,
    Red,
}

struct PlantedHolder {
    item: PlantedItem = PlantedItem{ .. },
    kind: PlantedKind = PlantedKind.Blue,
}
"""


def is_own(path):
    return path.endswith('/planted_types.kova')


def with_values(files):
    """`files` and, for each module, a file that names its types outside of any body: in constants and in fields' defaults.
    Programs have few of either, so an edit of a type that only those must be checked again for would hardly be met."""
    out = files | {f'{path.rpartition("/")[0]}/planted_types.kova': OWN for path in files if path.startswith('src/') and path.endswith('.kova')}
    types = {}
    for path, text in sorted(out.items()):
        if path.endswith('.kova') and path.startswith('src/') and not path.endswith('.test.kova'):
            for d in mutate.scan(path, text)[1]:
                if d.kind in ('struct', 'enum') and '<' not in d.header:
                    types.setdefault(path.rpartition('/')[0], {})[d.name] = d

    def value(of, name, within=()):
        """What makes one of type `name`, and whether a constant can hold it; None if that isn't known."""
        if name in PLAIN or name.startswith('?'):
            return PLAIN.get(name, 'null'), name in PLAIN and name != 'String'
        if name not in of or name in within:
            return None
        text = of[name].text
        if of[name].kind == 'enum':
            first = re.search(r'^    (\w+),\n', text, re.M)
            return first and (f'{name}.{first[1]}', not re.search(r'^    \w+ \{', text, re.M))
        text = re.sub(r' *//[^\n]*', '', text)
        given, plain, rest = [], ' implements ' not in of[name].header, ''
        for field, typed, default in re.findall(r'^    (?:pub )?(\w+): ([^\n=]+?)( = [^\n]+)?,\n', text, re.M):
            made = value(of, typed, (*within, name))
            plain = plain and bool(made and made[1])
            if default:
                rest = '..'
            elif made is None:
                return None
            else:
                given.append(f'{field}: {made[0]}')
        return (f'{name}{{ {", ".join(given + [rest] * bool(rest))} }}', plain) if given or rest else None

    for module, of in types.items():
        lines, calls = [], []
        for name in sorted(of):
            made = value(of, name)
            if made:
                lines += [f'struct Has{name} {{\n    it: {name} = {made[0]},\n}}\n', f'fn has_{name.lower()}(_: u32, _: Has{name}) {{}}\n']
                calls.append(f'    has_{name.lower()}(1, Has{name}{{ .. }})\n')
                if made[1]:
                    lines += [f'const ONE_{name.upper()}: {name} = {made[0]}\n', f'fn one_{name.lower()}(_: u32, _: {name}) {{}}\n']
                    calls.append(f'    one_{name.lower()}(1, ONE_{name.upper()})\n')
        if lines:
            # All of it is used: a check that has messages before the edit leaves less out after it.
            out[f'{module}/planted_values.kova'] = '\n'.join(lines) + '\npub fn planted_values() {\n' + ''.join(calls) + '}\n'
    return out
def edits(files, rng, n, kinds=BODIES + HEADS + TYPES):
    """`n` edits, each kind in turn: what it does, and the changed file by its path."""
    declared = []
    for path, text in sorted(files.items()):
        if path.endswith('.kova') and path.startswith('src/') and not path.endswith('.test.kova'):
            lines, found = mutate.scan(path, text)
            declared += [(lines, d) for d in found]
    made, seen, dry = 0, set(), 0
    while made < n and dry < len(kinds):
        kind = kinds[(made + dry) % len(kinds)]
        # Now and then one of the types that no body uses.
        own = kind in TYPES and rng.random() < 0.3
        for lines, d in sorted(rng.sample(declared, len(declared)), key=lambda one: own and not is_own(one[1].path)):
            text = d.text
            if kind in TYPES:
                new = kind(text, rng) if d.kind in ('struct', 'enum') else None
            elif d.kind not in ('fn', 'iterator') or not mutate.body_split(d)[1]:
                continue
            else:
                head, body = mutate.body_split(d)
                changed = kind(head if kind in HEADS else body, rng)
                new = changed and (changed + body if kind in HEADS else head + changed)
            if new and new != text and (d.path, d.start, new) not in seen:
                break
        else:
            dry += 1
            continue
        seen.add((d.path, d.start, new))
        dry, made = 0, made + 1
        yield f'{kind.__name__.replace("_", " ")}: {d.path}: {d.name}', {d.path: ''.join(lines[:d.start]) + new + ''.join(lines[d.end:])}
