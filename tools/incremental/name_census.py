"""Check the names dump against identifier bytes, independently of the checker.

KOVA_INTERNAL_NAMES=rows kova check --no-cache .
python3 tools/incremental/name_census.py src rows
For lib/std use `check --no-cache --std=lib/std lib/std` and `lib/std rows`.
--show GROUP prints every gap of that shape. Groups are spelling clues, not a resolver.
--check-types rejects type-shaped gaps outside the separately counted heads and initializers.
"""

import argparse
from collections import Counter, defaultdict
from pathlib import Path
import re

WORD = rb'[A-Za-z_]\w*'
SKIP = set(b'''_ fn let var const struct enum interface implements extends import pub export packed
indirect unsafe test if else match for in break continue return try lock as become unreachable mut
own null true false panic debug_print taskgroup spawn hold iterator yield'''.split())
TOKEN = re.compile(rb'''//[^\n]*|r(\#*)("{3,}|").*?\2\1|'(?:\\.|[^'\\])*'|"{3,}|"|\d\w*|::|->|'''
                   + WORD + rb'|[^\s]', re.S)
STRING = re.compile(rb'\\.|\$\{|"+', re.S)


def tokens(text):
    """Include expressions inside strings, and only the named counts in format specs."""
    pos, stack, fence = 0, [], 0
    while pos < len(text):
        m = (STRING if fence else TOKEN).search(text, pos)
        if not m:
            return
        part, pos = m[0], m.end()
        if fence:
            if part == b'${':
                stack.append(fence)
                fence = 0
            elif part.startswith(b'"') and len(part) >= fence:
                pos = m.start() + fence
                fence = 0
        elif part.startswith(b'"'):
            fence = len(part)
        elif part.startswith(b'//'):
            continue
        elif stack and stack[-1] and part == b':':
            end = text.index(b'}', pos)
            for count in re.finditer(WORD + rb'(?=\$)', text[pos:end]):
                yield pos + count.start(), count[0]
            pos = end
        else:
            if part == b'{':
                stack.append(0)
            elif part == b'}' and stack:
                fence = stack.pop()
                if fence:
                    continue
            yield m.start(), part


def type_word(word):
    # As in ast.is_constant_name: U2 is a type name, TWO and T_2 are constants.
    return (word[:1].isupper() and not (word.isupper() and re.search(rb'[A-Z][A-Z]|_', word))
            or re.fullmatch(rb'(?:[uif]|mask)\d+(?:x\d+)?|[ui]size|bool|void', word))


def group(parts, i, line):
    prev, word, after = parts[i - 1][1], parts[i][1], parts[i + 1][1]
    if line.startswith(b'import '):
        return 'import'
    if after == b'::':
        member = parts[i + 2][1]
        if word == b'c':
            return 'type' if foreign_type(prev, member, parts[i + 3][1]) else 'prefix'
        return 'type' if type_word(member) else 'prefix'
    if prev == b'::' and parts[i - 2][1] == b'c':
        return 'type' if foreign_type(parts[i - 3][1], word, after) else 'foreign'
    if prev in (b'.', b'->'):
        if after == b'(':
            return 'method'
        return 'variant' if word[:1].isupper() else 'selector'
    if prev in (b'struct', b'enum', b'interface', b'const', b'type') or (prev == b'fn' and after != b'.' and not word[:1].isupper()):
        return 'head'
    if after == b':' and not word[:1].isupper():
        return 'label'
    if type_word(word):
        return 'type'
    return 'constant' if word.isupper() else 'other'


def foreign_type(prev, word, after):
    # C record and typedef names need not start with a capital. Function calls
    # and macro constants have their own producer; .zero() names a type.
    return after != b'(' and (after == b'.' or not word.isupper() or prev in (b':', b'?', b'<', b']', b')'))


# Restrict the exceptions to the source regions whose names have a different producer.
# Use the indentation of formatted files so a missing annotation before `=` is still a gap.
def deferred(text):
    for m in re.finditer(rb'(?m)^(?:pub )?const [^=\n]+ = |^    (?:pub )?\w+: [^=\n]+ = ', text):
        end = text.find(b'\n', m.end())
        while end >= 0 and text.startswith(b'        ' if m[0].startswith(b' ') else b'    ', end + 1):
            end = text.find(b'\n', end + 1)
        yield m.end(), end, 'initializer'
    for m in re.finditer(rb'(?m)^#compiler[^\n]*\npub fn [^\n]+', text):
        yield m.start(), m.end(), 'compiler-header'
    for m in re.finditer(rb'(?ms)^(?:pub )?enum [^{]+\{(.*?)^}', text):
        for arm in re.finditer(rb'(?m)^    (\w+)(?:,| \{)', m[1]):
            yield m.start(1) + arm.start(1), m.start(1) + arm.end(1), 'variant-head'


def census(root, dump, show, check_types):
    rows = defaultdict(dict)
    counts = defaultdict(Counter)
    targets = defaultdict(dict)
    for line in dump:
        place, meaning = line.split(b' ', 1)
        file, span = place.rsplit(b':', 1)
        if not file.startswith(root.name.encode() + b'/'):
            continue
        start, end = map(int, span.split(b'-'))
        table = rows[file.decode()]
        if table and start < table[next(reversed(table))][0]:
            raise ValueError(f'overlap or disorder: {line!r}')
        target = None
        if check_types and meaning.startswith((b'uses type', b'declares type')):
            role, _, target, *place = meaning.partition(b' : ')[0].split()
            path, at = place[-1].rsplit(b':', 1)
            if role == b'declares' and (path, int(at)) != (file, start):
                raise ValueError(f'declaration points elsewhere: {line!r}')
            if path.startswith(root.name.encode() + b'/'):
                targets[path.decode()][int(at)] = target
        table[start] = end, meaning.startswith(b'unresolved '), target
    if not rows:
        raise ValueError('no rows for this tree')
    for path in sorted(root.rglob('*.kova')):
        key = path.relative_to(root.parent).as_posix()
        table = rows.pop(key, {})
        text = path.read_bytes()
        for at, target in targets.pop(key, {}).items():
            found = re.match(WORD, text[at:at + len(target) + 1])
            if not found or found[0] != target:
                raise ValueError(f'{path}:{at} does not declare {target!r}')
        exceptions = sorted(deferred(text), reverse=True)
        parts = list(tokens(text)) + [(len(text), b'')] * 3
        for i, (at, word) in enumerate(parts):
            if not re.fullmatch(WORD, word) or word in SKIP:
                continue
            end, unknown, target = table.pop(at, (None, True, None))
            if target and target != word and word != b'Self':
                raise ValueError(f'{path}:{at} {word!r} names {target!r}')
            if end is not None and end != at + len(word):
                raise ValueError(f'{path}:{at}-{end} is not {word!r}')
            if not unknown:
                counts['total']['resolved'] += 1
                continue
            line = text[text.rfind(b'\n', 0, at) + 1:text.find(b'\n', at)].strip()
            if parts[i - 1][1] == b'#' or (line.startswith(b'#') and not line.startswith(b'#used_up')):
                continue
            kind = group(parts, i, line)
            if kind == 'type':
                while exceptions and exceptions[-1][1] <= at:
                    exceptions.pop()
                if exceptions and exceptions[-1][0] <= at:
                    kind = exceptions[-1][2]
            gap = 'absent' if end is None else 'unresolved'
            counts[kind][gap] += 1
            counts['total'][gap] += 1
            if show in (kind, 'all'):
                print(f'{path}:{at} {gap} {word.decode()} {line.decode()}')
        if table:
            raise ValueError(f'{path}: row outside an identifier at {next(iter(table))}')
    if targets:
        raise ValueError(f'no source for target {next(iter(targets))}')
    if rows:
        raise ValueError(f'no source for {next(iter(rows))}')
    for name, count in sorted(counts.items()):
        print(name, dict(count))
    if check_types and counts['type']:
        raise SystemExit('unexplained type gaps; run with --show type')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('dump', type=argparse.FileType('rb'))
    parser.add_argument('--show')
    parser.add_argument('--check-types', action='store_true')
    args = parser.parse_args()
    census(args.root, args.dump, args.show, args.check_types)
