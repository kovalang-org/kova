"""Check the names dump against identifier bytes, independently of the checker.

KOVA_INTERNAL_NAMES=rows kova check --no-cache .
python3 tools/incremental/name_census.py src rows
For lib/std use `check --no-cache --std=lib/std lib/std` and `lib/std rows`.
--show GROUP prints every gap of that shape. Groups are spelling clues, not a resolver.
Every identifier must resolve, including unfamiliar shapes. The --check-* options also verify destinations.
"""

import argparse
from collections import Counter, defaultdict
from pathlib import Path
import re
import os
import subprocess
from tempfile import TemporaryDirectory
import sys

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
    previous = None
    while pos < len(text):
        m = (STRING if fence else TOKEN).search(text, pos)
        if not m:
            return
        part, pos = m[0], m.end()
        if fence:
            if part == b'${' and previous not in (b'test', b'panics'):
                stack.append(fence)
                fence = 0
            elif part.startswith(b'"') and len(part) >= fence:
                if fence == 1:
                    pos = m.start() + fence
                fence = 0
        elif part.startswith(b'"'):
            fence = len(part)
        elif part.startswith(b'//'):
            continue
        elif stack and stack[-1] and part == b':':
            end = text.find(b'}', pos)
            if end < 0:
                return
            for count in re.finditer(WORD + rb'(?=\$)', text[pos:end]):
                yield pos + count.start(), count[0]
            pos = end
        else:
            if part in (b'{', b'(', b'['):
                stack.append(0)
            elif part in (b'}', b')', b']') and stack:
                fence = stack.pop()
                if fence:
                    continue
            previous = part
            yield m.start(), part


def syntax(parts, i, line, enclosing):
    """Exclude vocabulary by its grammatical position, never by a name's shape."""
    prev, word, after = parts[i - 1][1], parts[i][1], parts[i + 1][1]
    # After c:: even a Kova keyword can be a C name. And `import c` before
    # a function declaration isn't the ABI marker of `c fn`.
    if prev in (b'::', b'.', b'->') or line.startswith(b'import '):
        return False
    if prev == b'#':  # name of a mark
        return True
    if word in (b'c', b'js') and after in (b'fn', b'struct', b'const'):
        return True  # foreign ABI
    if word == b'type' and re.match(rb'(?:pub )?type \w+ =', line) and parts[i + 2][1] == b'=':
        return True  # alias introducer, not a field or variable named type
    if word == b'builtin' and prev == b'pub' and line.startswith(b'pub builtin '):
        return True  # implements clause on a built-in type
    if word == b'panics' and prev in (b'test', b')'):  # title and expected panic text are strings
        return True
    if enclosing is not None and parts[enclosing][1] == b'(':
        before = parts[enclosing - 1][1]
        if before == b'taskgroup' and word == b'limit' and after == b':' and prev == b',':
            return True  # taskgroup (io, limit: n)
        if parts[enclosing - 2][1] == b'#':
            if before == b'key' and word == b'omit_null':
                return True
            if before in (b'c', b'needs'):
                return True  # blocking mode or capability, not a user reference
            if before == b'used_up' and after == b':':
                return True  # text keys only; bare arguments name methods
    return False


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
        if after == b'(' or (after == b'<' and re.match(rb'(?:pub )?fn ', line)):
            return 'method'
        if word in (b'MIN', b'MAX', b'INF', b'NAN', b'EPSILON'):
            return 'numeric'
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


def heads(text):
    # Documentation prototypes, removed before declarations are collected (expand_twins).
    for m in re.finditer(rb'(?m)^#compiler\npub fn [^{\n]+$', text):
        yield m.start(), m.end(), 'compiler-header'
    # An empty struct ends on its opening line. Never include the following function.
    for m in re.finditer(rb'(?ms)^(?:(?:pub|c|export|packed) )*(struct|enum) [^{]+\{(?!})(.*?)^}', text):
        indent = b'        ' if m[1] == b'enum' else b'    '
        for field in re.finditer(rb'(?m)^' + indent + rb'(?:(?:pub|indirect) )*(\w+):(?!:)', m[2]):
            yield m.start(2) + field.start(1), m.start(2) + field.end(1), 'field-head'
        if m[1] != b'enum':
            continue
        # Only commas outside payloads and mark arguments start another variant.
        depth = 0
        at_head = True
        for offset, part in tokens(m[2]):
            if at_head and re.fullmatch(WORD, part):
                start = m.start(2) + offset
                yield start, start + len(part), 'variant-head'
            if part in (b'{', b'(', b'['):
                depth += 1
            elif part in (b'}', b')', b']'):
                depth -= 1
            at_head = depth == 0 and part == b','


def scan(path, text, table, counts, exceptions=(), show=None, std=False, complete=None):
    exceptions = list(exceptions)
    parts = list(tokens(text)) + [(len(text), b'')] * 3
    delimiters = []
    for i, (at, word) in enumerate(parts):
        if word in (b'{', b'(', b'['):
            delimiters.append(i)
        elif word in (b'}', b')', b']') and delimiters:
            delimiters.pop()
        if not re.fullmatch(WORD, word) or (at not in table and word in SKIP and parts[i - 1][1] not in (b'::', b'.', b'->')):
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
        enclosing = delimiters[-1] if delimiters else None
        if syntax(parts, i, line, enclosing):
            continue
        kind = group(parts, i, line)
        if kind == 'label' and (parts[i - 1][1] not in (b'{', b',') or enclosing is None or parts[enclosing][1] != b'{'):
            kind = 'binding'
        while exceptions and exceptions[-1][1] <= at:
            exceptions.pop()
        if exceptions and exceptions[-1][0] <= at:
            kind = exceptions[-1][2]
            if kind == 'compiler-header' and std:
                continue
        gap = 'absent' if end is None else 'unresolved'
        if complete:
            raise ValueError(f'{path}:{at} {gap} {word!r} in {line!r}')
        counts[kind][gap] += 1
        counts['total'][gap] += 1
        if show in (kind, 'all'):
            print(f'{path}:{at} {gap} {word.decode()} {line.decode()}')
    for at, (end, unknown, target) in table.items():
        # Only a stopped walk can have broken quoting. Recovery may resume
        # where our scanner still sees string contents. Check the bytes anyway.
        word = text[at:end]
        if complete is not False or not re.fullmatch(WORD, word):
            raise ValueError(f'{path}: row outside an identifier at {at}')
        if target and target != word and word != b'Self':
            raise ValueError(f'{path}:{at} {word!r} names {target!r}')
        counts['total']['unresolved' if unknown else 'resolved'] += 1


def census(root, dump, show, checks):
    rows = defaultdict(dict)
    counts = defaultdict(Counter)
    targets = defaultdict(set)
    declared = defaultdict(dict)
    checks = checks | {b'local', b'fn', b'type-parameter'}
    declarations = tuple(role + kind for kind in checks for role in (b'uses ', b'declares '))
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
        if meaning.startswith(declarations):
            role, kind, name = meaning.partition(b' : ')[0].split(maxsplit=2)
            name, place = name.rsplit(b' ', 1)
            # A method can include a qualified owner and its constraints.
            target = name.removesuffix(b' std').rsplit(b'.', 1)[-1].rsplit(b'::', 1)[-1]
            path, at = place.rsplit(b':', 1)
            if role == b'declares':
                if (path, at) != (file, str(start).encode()):
                    raise ValueError(f'declaration points elsewhere: {line!r}')
                declared[file.decode()][start] = kind
            if at != b'made' and path.startswith(root.name.encode() + b'/'):
                targets[path.decode()].add((int(at), kind, target))
        table[start] = end, meaning.startswith(b'unresolved '), target
    if not rows:
        raise ValueError('no rows for this tree')
    for path in sorted(root.rglob('*.kova')):
        key = path.relative_to(root.parent).as_posix()
        table = rows.pop(key, {})
        text = path.read_bytes()
        exceptions = sorted(heads(text), reverse=True)
        sites = {start: group for start, _, group in exceptions if group.endswith('-head')}
        for at, kind, target in targets.pop(key, ()):
            if declared[key].get(at) != kind:
                raise ValueError(f'{path}:{at} missing {kind.decode()} declaration row for {target!r}')
            found = re.match(WORD, text[at:at + len(target) + 1])
            if not found or found[0] != target:
                raise ValueError(f'{path}:{at} does not declare {target!r}')
            if kind in (b'field', b'variant') and sites.get(at) != kind.decode() + '-head':
                raise ValueError(f'{path}:{at} is not a {kind.decode()} declaration: {target!r}')
        scan(path, text, table, counts, exceptions, show, root.name == 'std')
    if targets:
        raise ValueError(f'no source for target {next(iter(targets))}')
    if rows:
        raise ValueError(f'no source for {next(iter(rows))}')
    for name, count in sorted(counts.items()):
        print(name, dict(count))
    gaps = counts.keys() - {'total'}
    if gaps:
        raise SystemExit(f'unexplained gaps: {sorted(gaps)}; run with --show all')


def trees(compiler, checks, show):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import compiler_package

    # The package includes tests with warnings, which --release rejects. A
    # development check can write sources, so check an isolated copy.
    with TemporaryDirectory() as tmp:
        dump = Path(tmp).resolve() / 'rows'
        package = dump.parent / 'compiler'
        compiler_package.copy(Path.cwd(), package)
        for root, args in [(Path('lib/std'), ['--release', '--std=lib/std', 'lib/std']),
                           (package / 'src', [package])]:
            subprocess.run([compiler, 'check', '--no-cache', *args], check=True,
                           env=os.environ | {'KOVA_INTERNAL_NAMES': str(dump)})
            print(root.name)
            with dump.open('rb') as rows:
                census(root, rows, show, checks)
            dump.unlink()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compiler', type=Path, help='check both trees, including std formatting')
    parser.add_argument('root', type=Path, nargs='?')
    parser.add_argument('dump', type=argparse.FileType('rb'), nargs='?')
    parser.add_argument('--show')
    parser.add_argument('--check-modules', action='store_true')
    parser.add_argument('--check-constants', action='store_true')
    parser.add_argument('--check-types', action='store_true')
    parser.add_argument('--check-fields', action='store_true')
    parser.add_argument('--check-variants', action='store_true')
    args = parser.parse_args()
    checks = set()
    if args.check_modules:
        checks.add(b'module')
    if args.check_constants:
        checks.add(b'constant')
    if args.check_types:
        checks.add(b'type')
    if args.check_fields:
        checks.add(b'field')
    if args.check_variants:
        checks.add(b'variant')
    if args.compiler:
        trees(args.compiler, checks, args.show)
    elif args.root and args.dump:
        census(args.root, args.dump, args.show, checks)
    else:
        parser.error('give --compiler KOVA or ROOT DUMP')
