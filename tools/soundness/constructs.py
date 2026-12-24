"""Which constructs, and which pairs of them, the judged random functions hold: what a clean run says nothing about.

A generator loses a construct silently: the programs still look right, and no run fails. So each run counts them in the bodies
that the checker decided to the end, those it accepts and those it refuses apart, and names the pairs it (nearly) never saw.
"""
import collections
import itertools
import re

NAME = r'[a-z]{1,2}\d+'
PATTERNS = {
    'late let': rf'(?m)^ *let {NAME}: [^=\n]+$',
    'writable name': rf'let {NAME}: mut ',
    'view': rf'let {NAME}: (?!mut )[^=\n]+ = {NAME}(?:\.\w+|\[\w+\])*\n',
    'mut argument': r'\w\([^\n]*\bmut [a-z]',
    '->': r'->(?!clear)\w+\(',
    'assignment': rf'(?m)^ *{NAME}(?:\.[\w*]+|\[\w+\])* = ',
    'own': r'\bown [a-z]',
    'swap or replace': r'mem::',
    'null test': r'[!=]= null',
    '??': r' \?\? ',
    'if else': r'\} else ',
    'match': r'\bmatch ',
    'for in range': r'\bfor \w+ in [^\n]*\.\.',
    'for each': r'\bfor [\w, ]+ in (?![^\n]*\.\.[<=])',
    'for let': r'\bfor let ',
    'for with a condition': r'\bfor (?!let |[\w, ]+ in |\{)',
    'endless for': r'\bfor \{',
    'break': r'\bbreak\n',
    'continue': r'\bcontinue\n',
    'early return': r'(?m)^ {8,}return\b',
    'try': r'\btry ',
    'lock': r'\block ',
    'taskgroup': r'\btaskgroup ',
    'spawned result': r'= spawn ',
    'channel': r'\.receiver|\.sender',
    'hold': r'\bhold ',
    'anonymous function': r'fn\([^)\n]*\)[^\n{]*\{ return',
    'view or error': r'= tried(?:_s)?\(',
    'iterator': r'\byield ',
    'type parameter': r'walk\w*<T',
    'late let through a writable name': None,
    'view beside a change of its owner': None,
}
_FOUND = {k: re.compile(p) for k, p in PATTERNS.items() if p}
# These can't be in one function: a kind of function is one or none of them, and only a plain one gets a `std::Cpu`.
# An iterator can't fail (`iterator-try`).
APART = [{'iterator', 'type parameter'}, {'iterator', 'try'}] + [{kind, task} for kind in ('iterator', 'type parameter') for task in ('taskgroup', 'spawned result', 'channel', 'hold')]


def constructs_of(text):
    found = {k for k, p in _FOUND.items() if p.search(text)}
    written = {n for n in re.findall(rf'let ({NAME}): mut ', text)}
    # A name of a place, and the owner it ends at.
    owner = {}
    for name, source in re.findall(rf'(?m)^ *(?:let )?({NAME})(?:: [^=\n]+)? = (?:mut )?({NAME})(?:\.\w+|\[\w+\])*$', text):
        owner.setdefault(name, set()).add(source)
    if 'late let' in found and any(owner.get(n, set()) & written for n in re.findall(_FOUND['late let'].pattern.replace(NAME, f'({NAME})'), text)):
        found.add('late let through a writable name')

    def ends(name, seen=()):
        up = {o for o in owner.get(name, ()) if o not in seen}
        return set().union(*(ends(o, (*seen, name)) for o in up)) if up else {name}
    for line in text.split('\n'):
        for changed in re.findall(rf'\bmut ({NAME})|\b({NAME})[^\s(]*->', line):
            root = ends(changed[0] or changed[1])
            if any(n in owner and n not in written and n not in changed and ends(n) & root for n in re.findall(NAME, line)):
                found.add('view beside a change of its owner')
    return found


def cover(count, side, text):
    """One more decided body in `count`: `side` is `valid` or `refused`."""
    found = sorted(constructs_of(text))
    count[side, '', ''] += 1
    for a in found:
        count[side, a, a] += 1
    for pair in itertools.combinations(found, 2):
        count[side, *pair] += 1


def report(count, out, floor=30, sides=('valid', 'refused')):
    """The table in `coverage.tsv`; what stays under the floor is printed."""
    names = sorted(PATTERNS)
    pairs = [(a, a) for a in names] + [p for p in itertools.combinations(names, 2) if not any(set(p) == apart for apart in APART)]
    (out / 'coverage.tsv').write_text('\t'.join(('construct', 'with', *sides)) + '\n' + ''.join(
        '\t'.join((a, '' if a == b else b, *(str(count[s, a, b]) for s in sides))) + '\n' for a, b in pairs))
    show = lambda p: p[0] if p[0] == p[1] else f'{p[0]} x {p[1]}'
    for side in sides:
        few = sorted((count[side, a, b], show((a, b))) for a, b in pairs if count[side, a, b] < floor)
        empty = [p for n, p in few if not n]
        print(f'constructs in the {count[side, "", ""]} decided bodies, {side}: ' + ', '.join(f'{a} {count[side, a, a]}' for a in names))
        print(f'{side}: {len(empty)} of {len(pairs)} constructs and pairs NEVER decided, {len(few) - len(empty)} more under {floor}' + (':' if few else ''))
        for title, some in (('never', empty), ('few', [f'{p} {n}' for n, p in few if n])):
            if some:
                print(f'  {title}: ' + '; '.join(some[:60]) + (f'; and {len(some) - 60} more in coverage.tsv' if len(some) > 60 else ''))
    print(end='', flush=True)
