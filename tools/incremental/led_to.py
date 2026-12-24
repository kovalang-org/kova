"""A `main` and a test for the small programs of the lanes, which lead to the functions that a program declares.

Without one a build makes no code, so nothing says whether the code that it keeps is right. The calls are compiled and
never run: `given()` has every type, and gives none."""
import re

EVERY, PROGRAM, MAIN, TEST = 'src/every.kova', 'cmd/every', 'cmd/every/main.kova', 'src/every.test.kova'
FUNCTION = re.compile(r'^pub (fn|iterator) (?:\((\w+): ([^()]*)\)(\.|->| (?:==|[-+*/<]) ))?([\w.]*)(<.*?>)?\(((?:[^()]|\([^()]*\))*)\)(?: (.*?))? \{', re.M)


def parts(text):
    """What commas divide, but for those in brackets."""
    out, depth = [''], 0
    for c in text.replace('->', '\0'):
        depth += (c in '(<[{') - (c in ')>]}')
        if c == ',' and not depth:
            out.append('')
        else:
            out[-1] += c
    return [p.replace('\0', '->').strip() for p in out if p.strip()]


def call(found, module):
    """The lines that call one function; none for one that others must choose the types of."""
    kind, _, on, how, name, generic, params, result = found.groups()
    if generic or name == 'main' or name.endswith('cleanup') or (on and re.search(r'<\w+(: [^>]*)?>', on) and re.search(r'\b[A-Z]\w?\b', on)):
        return []
    lines, handed = [], []

    def spelled(type_):  # a type of a module below by its module
        return re.sub(r'(?<![\w:])([A-Z]\w*)(?!\w*::)', lambda m: m[1] if m[1] in ('List', 'String', 'Map', 'Set', 'Ptr') else f'{module}::{m[1]}', type_) if module else type_

    for i, param in enumerate(parts(params)):
        type_ = param.partition(': ')[2]
        if type_.startswith('mut '):
            lines.append(f'var p{i} = given<{spelled(type_[4:])}>()')
            handed.append(f'mut p{i}')
        else:
            type_ = type_.removeprefix('own ')
            handed.append('io' if type_ == 'std::Io' else f'given<List<{spelled(type_[2:])}>>()[0..]' if type_.startswith('[]') else f'given<{spelled(type_)}>()')
    if on is None:
        called = (f'{module}::' if module else '') + f'{name}({", ".join(handed)})'
    else:
        mutable = on.startswith('mut ')
        lines.append(f'{"var" if mutable else "let"} on = given<{spelled(on.removeprefix("mut ").removeprefix("own "))}>()')
        if how.strip() in ('.', '->'):
            called = f'{"(own on)" if on.startswith("own ") else "on"}{how}{name}({", ".join(handed)})'
        else:
            lines.append(f'let by = given<{spelled(parts(params)[0].partition(": ")[2])}>()')
            called = f'on{how}by'
    if kind == 'iterator':
        lines.append(f'for _ in {called} {{}}')
    elif how and how.strip() not in ('.', '->'):
        lines += [f'let gives = {called}', 'given_up(own gives)' if result != 'bool' else 'if gives {}']
    else:
        lines.append(called)
    return lines


def led_to(files, said):
    """`files` with a `main` and a test that lead to each function, but for those whose call can't be written so. None where
    the program has its own `main`, or nothing can be called. `said` gives what a build of `PROGRAM` says."""
    if any(re.search(r'^(pub )?fn main\(', text, re.M) for path, text in files.items() if path.endswith('.kova')):
        return None
    out = set()
    for _ in range(4):
        made, calls = calling(files, out)
        if not calls:
            return None
        text = said(made)
        wrong = {int(line) for line in re.findall(rf'^{EVERY}:(\d+):', text, re.M)}
        more = {key for key, first, end in calls if any(first <= line <= end for line in wrong)}
        if not more:
            return None if re.search(r'^\S+: error\[', text, re.M) else made  # led to, an error is one
        out |= more
    return None


def calling(files, without):
    """The program, and of each call its function and its lines."""
    blocks, imports = [], set()
    for path, text in sorted(files.items()):
        folders = path.split('/')
        if folders[0] != 'src' or not path.endswith('.kova') or path.endswith('.test.kova') or len(folders) > 3:
            continue
        module = folders[1] if len(folders) == 3 else ''
        for found in FUNCTION.finditer(text):
            made = [] if (path, found[0]) in without else call(found, module)
            if made:
                blocks.append(((path, found[0]), made))
                imports |= {line for line in re.findall(r'^import .*$', text, re.M) if re.search(rf'\b{re.split("::| ", line)[-1]}::', '\n'.join(made))}
                if module:
                    imports.add(f'import app::{module}')
    io = any(re.search(r'\bio\b', line) for _, made in blocks for line in made)
    has, gives, std = (', io: std::Io', ', io', 'import std\n') if io else ('', '', '')
    imports |= {'import std'} if io else set()
    text = '\n'.join(sorted(imports, key=lambda line: (not line.startswith('import std'), line)))
    text += '\n\nfn given<T>() T {\n    panic("none")\n}\n\nfn given_up<T>(_: own T) {}\n\npub fn every(n: usize' + has + ') {\n    if n == 0 {\n        given_up(given<List<u8>>())\n    }\n'
    calls = []
    for key, made in blocks:
        first = text.count('\n') + 1
        text += f'    if n == {len(calls) + 1} {{\n' + ''.join(f'        {line}\n' for line in made) + '    }\n'
        calls.append((key, first, text.count('\n')))
    return files | {
        EVERY: text + '}\n',
        MAIN: std + f'import app\n\nfn main({has[2:]}) {{\n    app::every(1000{gives})\n}}\n',
        TEST: (std + '\n' if io else '') + f'test "every" {"(io: std::Io) " if io else ""}{{\n    every(1000{gives})\n}}\n'}, calls
