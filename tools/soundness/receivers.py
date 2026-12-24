"""A call's receiver beside a later argument that reads or changes what it lies in.

    receivers.py OUT --kova KOVA --against KOVA     write the package, check it with both compilers, compare

The place of every receiver and argument is written down here, so the verdict a row must have
isn't inferred from a run: a change of a list that holds the receiver as an item, or of
anything above that list, can free it before the call uses it. The check fails if such a row
is accepted, or if a harmless one that the reference accepts is refused.
"""

import argparse
import os
import re
import subprocess
from collections import defaultdict
from pathlib import Path

import state_fuzz

PRELUDE = '''import std::testing

pub struct Cell {
    count: u32,
    tags: List<String>,
}

pub struct Board {
    cells: List<Cell>,
    side: Cell,
    name: String,
}

pub struct Shelf {
    boards: List<Board>,
    front: Board,
    other: List<Cell>,
}

pub fn (s: mut Shelf)->board(i: usize) mut Board in s {
    return s.boards[i]
}

pub fn (s: mut Shelf)->first() mut Board in s {
    return s.front
}

pub fn (b: mut Board)->at(i: usize) mut Cell in b {
    return b.cells[i]
}

pub fn (b: mut Board)->edge() mut Cell in b {
    return b.side
}

fn cell_of(_: u32, b: mut Board) mut Cell in b {
    return b.cells[0]
}

fn same(_: u32, c: mut Cell) mut Cell in c {
    return c
}

pub fn (b: mut Board)->grown() u32 {
    b.cells->clear()
    return 7
}

pub fn (s: mut Shelf)->emptied() u32 {
    s.boards->clear()
    return 7
}

pub fn (c: mut Cell)->bumped() u32 {
    c.count += 1
    return 7
}

fn wipe(xs: mut List<Cell>) u32 {
    xs->clear()
    return 7
}

fn wipe_b(xs: mut List<Board>) u32 {
    xs->clear()
    return 7
}

fn wipe_t(xs: mut List<String>) u32 {
    xs->clear()
    return 7
}

fn wipe_n(x: mut String) u32 {
    x.* = "other"
    return 7
}

pub fn (c: mut Cell)->counted(n: u32) {
    c.count = n
}

pub fn (c: Cell).over(n: u32) bool {
    return c.count > n
}

fn put(_: u32, c: mut Cell, n: u32) {
    c.count = n
}

'''

# How the receiver is written, and where it lies: `[]` is any item of a list.
RECEIVERS = {
    'item': ('s.boards[0].cells[0]', 'boards [] cells []'),
    'field': ('s.front.side', 'front side'),
    'itemfield': ('s.boards[0].side', 'boards [] side'),
    'fielditem': ('s.front.cells[0]', 'front cells []'),
    'call': ('s.boards[0]->at(0)', 'boards [] cells []'),
    'callfield': ('s.front->edge()', 'front side'),
    'calledge': ('s.boards[0]->edge()', 'boards [] side'),
    'callcall': ('s->board(0)->at(0)', 'boards [] cells []'),
    'callcalledge': ('s->board(0)->edge()', 'boards [] side'),
    'callfront': ('s->first()->at(0)', 'front cells []'),
    'callthenfield': ('s->board(0).side', 'boards [] side'),
    'callthenitem': ('s->board(0).cells[0]', 'boards [] cells []'),
    'freecall': ('cell_of(z, mut s.boards[0])', 'boards [] cells []'),
    'freecallcall': ('cell_of(z, mut s->board(0))', 'boards [] cells []'),
    'samecall': ('same(z, mut s.boards[0].cells[0])', 'boards [] cells []'),
    'samecallcall': ('same(z, mut s->board(0)->at(0))', 'boards [] cells []'),
    'let': ('l', 'boards [] cells []'),
    'letcall': ('l', 'boards [] cells []'),
    'letboard': ('l.cells[0]', 'boards [] cells []'),
    'letboardcall': ('l->at(0)', 'boards [] cells []'),
}

# What `l` is bound to before the call.
LETS = {
    'let': 'let l: mut Cell = mut s.boards[0].cells[0]',
    'letcall': 'let l: mut Cell = mut s->board(0)->at(0)',
    'letboard': 'let l: mut Board = mut s.boards[0]',
    'letboardcall': 'let l: mut Board = mut s.boards[0]',
}

# How the argument is written, the place it uses, and whether it changes it.
ARGUMENTS = {
    'read_same': ('s.boards[0].cells[0].count', 'boards [] cells [] count', 0),
    'read_len': ('u32(s.boards.len())', 'boards', 0),
    'read_cells': ('u32(s.boards[0].cells.len())', 'boards [] cells', 0),
    'read_sib': ('u32(s.other.len())', 'other', 0),
    'mut_same': ('same(z, mut s.boards[0].cells[0])->bumped()', 'boards [] cells []', 1),
    'arr_same': ('s.boards[0].cells[0]->bumped()', 'boards [] cells []', 1),
    'mut_list': ('wipe(mut s.boards[0].cells)', 'boards [] cells', 1),
    'arr_board': ('s.boards[0]->grown()', 'boards []', 1),
    'arr_bcall': ('s->board(0)->grown()', 'boards []', 1),
    'mut_boards': ('wipe_b(mut s.boards)', 'boards', 1),
    'arr_shelf': ('s->emptied()', '', 1),
    'mut_inner': ('wipe_t(mut s.boards[0].cells[0].tags)', 'boards [] cells [] tags', 1),
    'mut_front': ('wipe(mut s.front.cells)', 'front cells', 1),
    'arr_front': ('s.front->grown()', 'front', 1),
    'mut_other': ('wipe(mut s.other)', 'other', 1),
    'mut_name': ('wipe_n(mut s.boards[0].name)', 'boards [] name', 1),
    'arr_side': ('s.boards[0].side->bumped()', 'boards [] side', 1),
}

# How the call takes both.
CALLS = {
    'arrow': '{r}->counted({a})',
    'mut': 'put(z, mut {r}, {a})',
    'deep': '{r}->counted(1 + {a})',
    'read': 'let q = {r}.over({a})',
}

# Harmless rows refused on purpose: what a call hands out may lie anywhere in the call's
# argument, so a change of any part of that is refused, for these receivers as for `call`.
HANDED = {'callthenitem', 'callthenfield'}


def rows():
    for receiver, (text, place) in RECEIVERS.items():
        for argument, (value, written, change) in ARGUMENTS.items():
            held, path = place.split(), written.split()
            freed = bool(change) and held[:len(path)] == path and '[]' in held[len(path):]
            for how, call in CALLS.items():
                yield f'{receiver}_{argument}_{how}', receiver, call.format(r=text, a=value), freed


def write(out, only=None):
    (out / 'src').mkdir(parents=True, exist_ok=True)
    (out / 'kova.toml').write_text('name = "receivers"\nversion = "0.1.0"\n')
    text = [PRELUDE]
    for name, receiver, call, _ in rows():
        if only is not None and name not in only:
            continue
        body = [LETS[receiver]] if receiver in LETS else []
        body.append(call)
        if call.startswith('let q'):
            body.append('testing::expect(q || !q)')
        body.append('testing::expect(z == z + 0)')
        text.append(f'pub fn {name}(z: u32, s: mut Shelf) {{\n')
        text.extend(f'    {line}\n' for line in body)
        text.append('}\n\n')
    (out / 'src/receivers.test.kova').write_text(''.join(text))


class NothingSaid(Exception):
    pass


def check_once(out, kova):
    """The codes each row gets, and whatever is reported outside of the rows."""
    env = {**os.environ, 'KOVA_CACHE': '0'}
    run = subprocess.run([kova, 'check', '.'], cwd=out, env=env, capture_output=True, text=True)
    owner, current = {}, None
    for i, line in enumerate((out / 'src/receivers.test.kova').read_text().split('\n'), 1):
        head = re.match(r'pub fn (\w+)\(z: u32, s: mut Shelf\)', line)
        current = head[1] if head else current if line else None
        owner[i] = current
    codes, stray = defaultdict(list), []
    for line, code in re.findall(r'receivers\.test\.kova:(\d+):\d+: (?:error|warning)\[([a-z-]+)\]',
                                 run.stdout + run.stderr):
        name = owner.get(int(line))
        if name is None:
            stray.append(f'line {line}: {code}')
        else:
            codes[name].append(code)
    # A run that reports nothing at all has checked nothing.
    if run.returncode == 0 and not codes and not stray:
        raise NothingSaid(f'{kova}: no row has an error')
    if not codes or stray:
        raise SystemExit(f'{kova}: exit {run.returncode}, not a verdict: {stray or run.stderr[-500:]}')
    return codes


def check(out, kova):
    """The codes of every row. What the checker can't check it leaves unsaid beside an error: ask again without the rows that
    have one, until none has."""
    write(out)
    codes = check_once(out, kova)
    try:
        while True:
            write(out, {name for name, *_ in rows()} - set(codes))
            codes.update(check_once(out, kova))
    except NothingSaid:  # all that are left are accepted
        return codes


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('out', type=Path)
    p.add_argument('--kova', required=True, type=lambda path: str(Path(path).resolve()))
    p.add_argument('--against', metavar='KOVA', required=True, help='the reference, another compiler')
    args = p.parse_args()
    args.against = state_fuzz.another(args.kova, args.against)
    old, new = check(args.out, args.against), check(args.out, args.kova)
    holes, strict, known, total = [], [], 0, 0
    for name, receiver, _, freed in rows():
        total += 1
        if freed:
            known += name not in old
            if name not in new:
                holes.append(name)
        elif 'cannot-check' in new.get(name, ()):
            pass
        elif name in new and name not in old and receiver not in HANDED:
            strict.append(name)
    unsure = sum('cannot-check' in codes for codes in new.values())
    print(f'{total} rows; {unsure} not checked (`cannot-check`); {known} that must be refused are accepted by the reference')
    for title, names in (('HOLE, must be refused', holes), ('STRICT, valid and accepted before', strict)):
        print(f'{title}: {len(names)}', *names[:40], sep='\n  ')
    raise SystemExit(bool(holes or strict or unsure == total))  # one that decides no row proves nothing


if __name__ == '__main__':
    main()
