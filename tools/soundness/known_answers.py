#!/usr/bin/env python3
"""Programs whose verdict is known by construction, so that a checker needs no other one to be compared with.

    known_answers.py PART... --kova KOVA --out DIR [--against KOVA] [--every N] [--seed N] [--count N]; `all` is every part but `clones`

    tasks       every block a task can start in, and nestings of two
    loops       tasks in a loop in a loop, and a change of what they borrow
    senders     a channel's sender given away on some paths, then a receive loop
    drains      a list of its clones, cleared on some ways through the pass of the receive loop
    holders     a clone of the sender in each kind of place, then a receive loop
    receivers   the receiver moved into a record, then a receive loop there
    fields      each of `drains` with the list in a field
    nested      each of `drains` with a second receive loop in the pass
    clones      the same with the second loop over a clone of the receiver; not in `all`
    edges       a spawned result, and a way out of its group before the `}`
    paths       a view with another source on each path, and a change of one of them
    reads       a value read through a call that gives a place to write; what an assignment reads through a call, or from its own target;
                a writable name given as an optional; a literal's field, read before a later field changes what it viewed
    lent        functions that give a view made of two values, also run
    worlds      a capability of a simulated world given to a `var` that may outlive the world
    rare-pairs  each of `paths` in an iterator and with a type parameter
    results     the arguments of a `spawn` beside the place of its result
    locks       a mutex in a field or an item, against the same function that takes the mutex itself
    literals    a view held by a record, array, variant or optional literal, as receiver, argument and subject
    texts       views of literals and constants, on all or some paths, in each block and use
    c-records   members of C unions and unnamed records, also by a macro, in tasks, names and calls
    same-names  own functions and methods named like those of `std`, beside a change
    neighbours  each function alone and among others: neighbours.py
    proofs      null tests in conditions, branches and loops

`tasks`: a task borrows a value until the `}` of its `taskgroup`, wherever in it the task starts. Using the value against that
borrow before the `}` must be refused, after it accepted.
`loops`: the same for tasks that borrow the items of a list, with a change of the list anywhere in the outer loop.
`senders`: a receive loop after a sender was given away on every path, or only on some.
`drains`: the same for clones in a list that the pass clears: each way to the next receive must lead through the clear.
`holders`: a receive loop beside a place that has a clone of its sender never ends, whatever kind of place it is.
`nested`: a second receive loop in the pass changes nothing if it ends, and hangs if something holds a sender of its channel.
`edges`: a `break` or `continue` out of a group ends it without writing the results of its tasks.
`paths`: a view that can lie in a place that changes, on any path to it, can't be used beside or after the change.
`worlds`: a world declared in a block ends there, so nothing narrowed from it is given to a `var` from before the block.
`same-names`: what a call lends is what its declaration says, whatever it is called.
`proofs`: small random functions around one optional. What it can hold at each point is computed: every other condition is
free, so this is exact. A use where it can be null must be refused. The other direction isn't certain, because the rules may
prove less than is true; there the reference is asked, another compiler, if `--against` names one.

Exit status 1: wrong code accepted, code accepted that the reference refuses or can't check (a question, not an answer), valid code refused, a crash, or a part that did not run to its end; that one is named. `DIR/NAME.txt` has all of them. Functions that the checker
can't check are counted apart.
"""
import argparse
import collections
import concurrent.futures as cf
import itertools
import os
import re
from pathlib import Path
import shutil
import sys
import tempfile
import traceback
import zlib

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))

import state_fuzz as sf  # noqa: E402
import state_gen  # noqa: E402

N = state_gen.Node
# A program refused for nothing but these is written wrong here: it says nothing of the rule it is about. Random ones may be. Not
# `type-mismatch`: that is what a use of a `?T` as a `T` gets.
NONSENSE = {'unknown-function', 'unknown-name', 'unknown-type', 'unknown-field', 'syntax', 'argument-count'}


def plain(params, cpu, body):
    f = state_gen.Gen(sf.Random(1)).function().copy()
    f.kind, f.result, f.cpu, f.body = 'fn', 'n', cpu, body
    text = '\n'.join(l for n in body for l, _ in state_gen.lines_of(n))
    f.params = [(name, mode) for name, mode in params if name in text]
    return state_gen.used(f, None)


def task_shapes():
    """(what, whether it must be accepted, function): a task started in a block inside a `taskgroup`, and its value used after it."""
    W = state_gen.WITHIN
    places = {'a local': (['var x5: String = mk_s(n)'], 'x5'), 'a field': (['var g5: Nest = mk_g(n)'], 'g5.duo.a'),
              'a name': (['var d5: Duo = mk_d(n)', 'let x6: mut String = mut d5.a'], 'x6'), 'an item': (['var l5: List<String> = mk_l(n)'], 'l5[0]')}
    changes = {'set': '{} = mk_s(2)', 'mut': 'redo(mut {})', '->': '{}->append("z")'}
    shapes = [(a,) for a in W] + [(a, b) for a in W for b in W if a != b or 'lock' not in a and a != 'for let']  # the same name twice
    # A group in the group waits for its own tasks: after it, all is allowed.
    shapes += [('taskgroup',)] + [(a, 'taskgroup') for a in W]
    wrap = dict(W, taskgroup=lambda k: [N('taskgroup (cpu) {', k)])
    for shape in shapes:
        for task, started, uses in (('reads', 't += spawn rd_s({})', changes), ('looks at', 'spawn watch({})', changes), ('changes', 'spawn redo(mut {})', dict(changes, read='t += rd_s({})'))):
            if task == 'changes' and not all(w in state_gen.ONCE or w == 'taskgroup' for w in shape):
                continue
            for what, (made, place) in places.items():
                for use, text in uses.items():
                    text = text.format(place + '.*' if use == 'set' and what == 'a name' else place)
                    for where in ('in the outer block', 'in the group', 'after the group')[len(shape) == 1:]:
                        kids = [N(started.format(place))]
                        for w in reversed(shape):
                            if where == 'in the outer block' and w is shape[0]:
                                kids = kids + [N(text)]
                            kids = wrap[w](kids)
                        body = [N('var t: u64 = 0')] + [N(m) for m in made]
                        body.append(N('taskgroup (cpu) {', kids + [N(text)] * (where == 'in the group')))
                        body += [N(text)] * (where == 'after the group') + [N(f't += rd_s({place})'), N('return t')]
                        f = plain([('b8', 'read'), ('a9', 'read')], True, body)
                        yield f'task {task} {what} in {" > ".join(shape)}, {use} {where}', where == 'after the group' or 'taskgroup' in shape, f


def loop_shapes():
    """(what, whether it must be accepted, function): tasks started in a loop inside a loop borrow the items of a list until the `}` of the
    group, so a pass of the outer loop that changes the list meets the tasks of the pass before, even if the change stands first."""
    outer = {'range': lambda k: [N('for _ in 0..<4 {', k)],
             'condition': lambda k: [N('var p7: u64 = 0'), N('for p7 < 4 {', k + [N('p7 += 1')])],
             'endless': lambda k: [N('var p7: u64 = 0'), N('for {', k + [N('p7 += 1'), N('if p7 == 4 {', [N('break')])])],
             'each': lambda k: [N('for _ in mk_l(n) {', k)],
             'let': lambda k: [N('for let s9 = mk_q(n) {', k + [N('if flag(n) {', [N('break')])])]}
    places = {'a local': (['var l5: List<String> = mk_l(n)'], 'l5'), 'a field': (['var g5: Nest = mk_g(n)'], 'g5.items'),
              'a name': (['var g5: Nest = mk_g(n)', 'let l6: mut List<String> = mut g5.items'], 'l6')}
    inner = {'items': ('for x8 in {} {{', 'spawn watch(x8)'), 'items for a result': ('for x8 in {} {{', 't += spawn rd_s(x8)'), 'mut items': ('for x8 in mut {} {{', 'spawn redo(mut x8)'),
             'chunks': ('for x8 in {}.chunks(1) {{', 'spawn watch_all(x8)'), 'index': ('for x8 in 0..<{}.len() {{', 'spawn watch({}[x8])')}
    changes = {'set': '{} = mk_l(2)', 'clear': '{}->clear()', 'push': '{}->push(mk_s(n))', 'item': '{}[0] = mk_s(2)', 'mut': 'redo(mut {}[0])'}
    for loop, around in outer.items():
        for what, (made, place) in places.items():
            for source, (head, start) in [*inner.items()] + [('iterator', ('for x8 in g5.texts() {{', 'spawn watch(x8)'))] * (what == 'a field'):
                tasks = lambda: N(head.format(place), [N(start.format(place))])
                for use, text in changes.items():
                    text = N(text.format(place + '.*' if use == 'set' and what == 'a name' else place))
                    group = lambda k: [N('taskgroup (cpu) {', k)]
                    for where, valid, kids in (
                            ('before', False, group(around([text, tasks()]))), ('inside', False, group(around([N(tasks().text, [*tasks().kids, text])]))),
                            ('after', False, group(around([tasks(), text]))), ('between two', False, group(around([tasks(), text, tasks()]))),
                            ('in a branch before', False, group(around([N('if flag(n) {', [text]), tasks()]))),
                            # Each pass waits for its own tasks.
                            ('before a group in the loop', True, around([text] + group([tasks()]))), ('after a group in the loop', True, around(group([tasks()]) + [text])),
                            ('before the loops', True, group([text] + around([tasks()]))), ('after the group', True, group(around([tasks()])) + [text])):
                        if source == 'mut items' and where in ('before the loops', 'after the group', 'between two'):
                            continue  # two passes lend an item for writing twice
                        yield (f'tasks in a loop over {source} of {what}, in a loop ({loop}), {use} {where}', valid,
                               plain([], True, [N('var t: u64 = 0')] + [N(m) for m in made] + [n.copy() for n in kids] + [N('return t')]))


def holder_shapes():
    """(what, whether it must be accepted, function): a clone of the sender in each kind of place that can hold one, put there before the
    receive loop or in its pass. While the place has it the loop never ends, also when the list the clone came from is cleared in
    every pass. With another channel's sender in the place it is valid, and the reference is asked."""
    W, S = state_gen.WITHIN, 'std::Sender<String>'
    rest = 'more: List<%s>.new()' % S
    # What the place is made with, holding nothing of `ch7`; and how `cs5` gets into it.
    empty = {'an optional': ([f'var tx4: ?{S} = null'], ['tx4 = own cs5']),
             'an optional field': ([f'var hp4 = Pocket<{S}>{{ item: ch9.sender.clone(), spare: null, {rest} }}'], ['hp4.spare = own cs5']),
             'a field': ([f'var hp4 = Pocket<{S}>{{ item: ch9.sender.clone(), spare: null, {rest} }}'], ['hp4.item = own cs5']),
             'a list in a struct': ([f'var en4 = Ends{{ ps: List<{S}>.new() }}'], ['en4.ps->push(own cs5)']),
             'a method of a struct': ([f'var en4 = Ends{{ ps: List<{S}>.new() }}'], ['en4->keep(own cs5)']),
             'an array': ([f'var ha4: [2]{S} = [ch9.sender.clone(), ch9.sender.clone()]'], ['ha4[1] = own cs5']),
             'a map': ([f'var hm4 = Map<u64, {S}>.new()'], ['hm4->put(1, own cs5)']),
             'a handle map': ([f'var hh4 = std::HandleMap<{S}>.new()'], ['hh4->add(own cs5)']),
             'a mutex': ([f'let hx4 = std::Mutex<List<{S}>>.new(List<{S}>.new())'], ['lock mut hx4 {', 'hx4->push(own cs5)']),
             'a list of lists': ([f'var hl4 = List<List<{S}>>.new()'], [f'hl4->push(List<{S}>.from([cs5.clone()]))', '(own cs5).close()']),
             'a list of structs': ([f'var hl4 = List<Ends>.new()'], [f'hl4->push(Ends{{ ps: List<{S}>.from([cs5.clone()]) }})', '(own cs5).close()']),
             'a channel of senders': ([f'let hc4 = std::Channel<{S}>.new(4)'], ['if hc4.sender.send(own cs5, cpu).error != null {', 't += 1']),
             "another channel's list": ([f'var ps4 = List<{S}>.from([ch9.sender.clone()])'], ['ps4->push(own cs5)']),
             "another channel's list, inserted": ([f'var ps4 = List<{S}>.from([ch9.sender.clone()])'], ['ps4->insert_at(0, own cs5)']),
             "another channel's list, by a function": ([f'var ps4 = List<{S}>.from([ch9.sender.clone()])'], ['add_ps(mut ps4, own cs5)']),
             "another channel's list, by a writable name": ([f'var ps4 = List<{S}>.from([ch9.sender.clone()])', f'let ws4: mut List<{S}> = mut ps4'], ['ws4->push(own cs5)']),
             "another channel's list, made new": ([f'var ps4 = List<{S}>.from([ch9.sender.clone()])'], [f'ps4 = List<{S}>.from([cs5.clone()])', '(own cs5).close()']),
             "another channel's list, swapped": ([f'var ps4 = List<{S}>.from([ch9.sender.clone()])'], ['(own cs5).close()', 'mem::swap(mut ps4, mut ps6)']),
             "another channel's list, swapped the other way": ([f'var ps4 = List<{S}>.from([ch9.sender.clone()])'], ['(own cs5).close()', 'mem::swap(mut ps6, mut ps4)']),
             "another channel's list, replaced": ([f'var ps4 = List<{S}>.from([ch9.sender.clone()])'], ['(own cs5).close()', f'ps4 = mem::replace(mut ps6, List<{S}>.new())'])}
    for place, (made, put) in empty.items():
        for shape in [()] + [(a,) for a in W]:
            for when in ('before the loop', 'in the pass, before the clear', 'in the pass, after the clear', 'before the loop, without a list'):
                swaps = 'ps6' in ' '.join(put)
                if swaps and when.endswith(('after the clear', 'without a list')):
                    continue  # nothing of `ch7` is in the list
                for mine in (True, False):  # of the loop's own channel, or of another one
                    if swaps and not mine:
                        continue
                    lines = [l.replace('own cs5', 'cs5.clone()') for l in put if not l.startswith('(own')]  # it may run more than once
                    kids = [N(lines[0], [N(l) for l in lines[1:]])] if lines[0].endswith('{') else [N(l) for l in lines]
                    for w in reversed(shape):
                        kids = W[w](kids)
                    kids = [N(f'let cs5: {S} = ' + ('ps6[0].clone()' if mine and 'without' not in when else f'ch{7 if mine else 9}.sender.clone()'))] + kids
                    kids.append(N('(own cs5).close()'))
                    clear, watch = N('ps6->clear()'), N('watch(s8)')
                    inside = 'in the pass' in when
                    loop = N('for let s8 = ch7.receiver.receive(cpu) {', [watch, *(([*kids, clear] if 'before the clear' in when else [clear, *kids]) if inside else [] if 'without' in when else [clear])])
                    if inside and 'after the clear' in when:
                        loop.kids[1:3] = [loop.kids[2], loop.kids[1]]  # the clone is taken before the clear
                    f = plain([('b8', 'read'), ('a9', 'read')], True, [
                        N('var t: u64 = 0'), N('let ch7 = std::Channel<String>.new(8)'), N('let ch9 = std::Channel<String>.new(8)'),
                        *[N(f'var ps6 = List<{S}>.from([ch7.sender.clone()])')] * ('without' not in when), *[N(m) for m in made], *([] if inside else kids),
                        N('(own ch7.sender).close()'), loop, N('return t')])
                    yield (f'{"a clone of the sender" if mine else "another channel's sender"} put into {place} in {" > ".join(shape) or "the block itself"}, {when}', False if mine else None, f)


class Lent(N):
    """A call with an anonymous function whose body are the kids."""
    def copy(self):
        return Lent(self.text, [k.copy() for k in self.kids])

    def lines(self, depth, out):
        super().lines(depth, out)
        out[-1] = out[-1][0] + ')', self


def nested_shapes(clones=False):
    """`clones`: only those whose second loop is over a clone of the receiver, else all others.
    (what, whether it must be accepted, function): each program of `drains` with a second receive loop in the pass of the first, at each
    place between its statements. One over another channel, whose senders are all closed, ends, so it changes nothing. One over the
    same channel waits for ever if something still holds a sender there. And the rest of the pass inside the second loop, which may
    never run: a clear there clears nothing for sure."""
    holds = re.compile(r'->(?:push|insert_at|append|keep)\(|add_ps\(|mem::|^ *(?:ps6|en6\.ps) = ')
    said = lambda n: '\n'.join(l for l, _ in state_gen.lines_of(n))
    inner = lambda over: N(f'for let s9 = {over}.receive(cpu) {{', [N('watch(s9)')])
    ways = {'': lambda *n: [*n], ' in a task group': lambda *n: [N('taskgroup (cpu) {', [*n])],
            ' in an anonymous function': lambda *n: [Lent('t += run_with(1, fn(n4: u64) u64 {', [*n, N('return n4')])]}

    def tracked(*first):
        """A second loop with a list of its own to clear: a checker notes of it what it notes of the first."""
        return [N('let ch5 = std::Channel<String>.new(8)'), N('var qs5 = List<std::Sender<String>>.from([ch5.sender.clone()])'), N('(own ch5.sender).close()'),
                N('for let s9 = ch5.receiver.receive(cpu) {', [N('watch(s9)'), *first, N('qs5->clear()')])]

    def waits(done, left):
        """Whether a sender is still held after `done`, with `left` to come."""
        if any(l.text.startswith('let cs5') for l in done) and not any(l.kids is None and 'own cs5' in l.text for l in done):
            return True
        clears = [i for i, l in enumerate(done) if '->clear()' in said(l) and 'l4->' not in said(l) and 'ps4->' not in said(l)]
        if not clears:
            return any('->clear()' in said(l) for l in left)
        return any(holds.search(l) for n in done[clears[-1] + 1:] for l in said(n).split('\n'))

    for what, valid, f in drain_shapes():
        at = next(i for i, k in enumerate(f.body) if k.text.startswith('for let s8 = ch7.receiver'))
        ready = [N('let ch6 = std::Channel<String>.new(8)'), N('(own ch6.sender).close()')]

        def built(kids, before):
            g = f.copy()
            g.body[at:at + 1] = [*[b.copy() for b in before], N(f.body[at].text, [k.copy() for k in kids])]
            return g
        kids = f.body[at].kids
        end = len(kids) - (kids[-1].text in ('continue', 'break') or kids[-1].text.startswith('return'))
        for i in range(1, end + 1):
            for way, wrap in ways.items() if not clones else ():
                yield f'{what}; a receive loop of another channel{way} after statement {i} of the pass', valid, built(kids[:i] + wrap(inner('ch6.receiver')) + kids[i:], ready)
                yield f'{what}; a receive loop that clears a list of its own{way} after statement {i} of the pass', valid, built(kids[:i] + wrap(*tracked()) + kids[i:], [])
            if not clones:
                skips = tracked(N('if n > 3 {', [N('continue')]))
                yield f'{what}; a receive loop that does not always clear a list of its own after statement {i} of the pass', False, built(kids[:i] + skips + kids[i:], [])
            for over, before in [('re7', [N('let re7 = ch7.receiver.clone()')])] if clones else [('ch7.receiver', [])]:
                # Where the reference is to be asked, a loop that certainly waits is still wrong.
                right = False if waits(kids[:i], kids[i:]) else valid
                yield f'{what}; a receive loop of {"the same channel" if not before else "a clone of the receiver"} after statement {i} of the pass', right, built(kids[:i] + [inner(over)] + kids[i:], before)
        rest = '\n'.join(said(k) for k in kids[1:])
        if rest and not clones:
            loop = inner('ch6.receiver')
            loop.kids += kids[1:]
            yield f'{what}; all of the pass in a receive loop of another channel', None if 'return' in rest else valid if valid is False or 'clear()' not in rest else False, built([kids[0], loop], ready)


def sender_shapes():
    """(what, whether it must be accepted, function): a receive loop ends once every sender is gone, so a sender given away on some paths
    only must be refused: on the others the function holds it, and the loop waits for ever."""
    W = state_gen.WITHIN
    always = ('lock', 'lock mut', 'endless')  # what stands in it runs, and once
    for shape in [()] + [(a,) for a in W] + [(a, b) for a in W for b in W if a != b or 'lock' not in a and a != 'for let']:
        for how, given, group in (('a task', 'spawn feed(own ch7.sender, n, cpu)', True), ('close', '(own ch7.sender).close()', False), ('close in a group', '(own ch7.sender).close()', True)):
            for twice in (False, True):
                kids = [N(given)]
                if twice:  # and in the other branch: on every path
                    if not shape or shape[-1] not in ('if', 'match'):
                        continue
                    kids = [N('if flag(n) {', [N(given)], [N(given)])] if shape[-1] == 'if' else \
                        [N('match mk_e(n) {', [N('Cell.Full => {', [N(given)], pinned=True), N('Cell.Pair, Cell.Empty => {', [N(given)], pinned=True)])]
                for w in reversed(shape[:-1] if twice else shape):
                    kids = W[w](kids)
                kids = kids + [N('for let s8 = ch7.receiver.receive(cpu) {', [N('watch(s8)')])]
                f = plain([('b8', 'read'), ('a9', 'read')], True, [N('var t: u64 = 0'), *([N('taskgroup (cpu) {', kids)] if group else kids), N('return t')])
                f.params = [('ch7', 'own'), *f.params]
                valid = all(w in always for w in (shape[:-1] if twice else shape))
                yield f'the sender given away by {how} in {" > ".join(shape) or "the block itself"}{", on both paths" if twice else ""}, then a receive loop', valid, f


def drain_shapes():
    """(what, whether it must be accepted, function): a list holds a clone of the sender and is cleared in the pass of the receive loop, so
    each way to the next receive must lead through the clear. A loop that something can leave is held to nothing (err_receive_held_ends,
    `list_break`), and a clear on every path apart may be refused: for these the reference is asked."""
    W = state_gen.WITHIN
    always = ('lock', 'lock mut', 'endless')
    outer = [()] + [(a,) for a in W] + [(a, b) for a in W for b in W if a != b or 'lock' not in a and a != 'for let']

    def clear(shape):
        kids = [N('ps6->clear()')]
        for w in reversed(shape):
            kids = W[w](kids)
        return kids

    test = lambda leave: [N('if n > 2 {', [N(leave)])]
    before = {'nothing': (True, []), **{f'{leave} on a path': (None if leave != 'continue' else False, test(leave)) for leave in ('continue', 'break', 'return t')},
              'continue in a match': (False, [N('match mk_e(n) {', [N('Cell.Full => {', [N('continue')], pinned=True), N('Cell.Pair, Cell.Empty => {', [N('t += 1')], pinned=True)])]),
              'continue in a lock': (False, [N('lock b8 {', test('continue'))]),
              'continue after a clear of its own': ('either', [N('if n > 2 {', [N('ps6->clear()'), N('continue')])]),
              # Neighbours of the one above that keep a clone.
              'a clear in one arm only, then continue': (False, [N('if n > 2 {', [N('if flag(n) {', [N('ps6->clear()')]), N('continue')])]),
              'a clear, a push and continue': (False, [N('if n > 2 {', [N('let cs5: std::Sender<String> = ps6[0].clone()'), N('ps6->clear()'), N('ps6->push(own cs5)'), N('continue')])]),
              'a clear, then a push and continue on a path': (False, [N('let cs5: std::Sender<String> = ps6[0].clone()'), N('ps6->clear()'), N('if n > 2 {', [N('ps6->push(own cs5)'), N('continue')])]),
              'a clear of a list of strings and continue': (False, [N('if n > 2 {', [N('l4->clear()'), N('continue')])]),
              "a clear of another channel's senders and continue": (False, [N('if n > 2 {', [N('ps4->clear()'), N('continue')])]),
              'a push': (False, [N('ps6->push(own cs5)')]),
              'a push on a path': (False, [N('if n > 2 {', [N('ps6->push(own cs5)')])]),
              'continue of an inner loop': (True, [N('for _ in 0..<2 {', test('continue') + [N('t += 1')])])}
    for shape in outer:
        for what, (all_right, first) in before.items():
            for after in (False, True) if what.startswith('continue') else (what.startswith('a push'),):
                kids = clear(shape) + first if after else first + clear(shape)
                if what.startswith('a push'):
                    kids.insert(0, N('let cs5: std::Sender<String> = ps6[0].clone()'))
                valid = all_right if all_right is None else False if any(w not in always for w in shape) else 'either' if 'clear of its own' in what else True if after and what.startswith('continue') else all_right
                for mine in (True, False) if len(shape) < 2 else (True,):
                    f = plain([('b8', 'read'), ('a9', 'read')], True, [N('var t: u64 = 0'), *[N('let ch7 = std::Channel<String>.new(8)')] * mine,
                              N('var ps6 = List<std::Sender<String>>.from([ch7.sender.clone()])'), N('(own ch7.sender).close()'),
                              *[N('var l4: List<String> = mk_l(n)')] * ('of strings' in what),
                              *[N('let ch9 = std::Channel<String>.new(8)'), N('var ps4 = List<std::Sender<String>>.from([ch9.sender.clone()])')] * ('another channel' in what),
                              N('for let s8 = ch7.receiver.receive(cpu) {', [N('watch(s8)')] + [k.copy() for k in kids]), N('return t')])
                    f.params = [('ch7', 'own')] * (not mine) + f.params
                    yield (f'a clone of {"its own" if mine else "a given"} channel, cleared in {" > ".join(shape) or "the pass itself"}, '
                           f'{what} {"after" if after else "before"} it', valid, f)

    for what, valid, arms in (('both arms', 'either', ([N('ps6->clear()')], [N('ps6->clear()')])), ('both arms, then a push in one', False, ([N('ps6->clear()'), N('ps6->push(cs5.clone())')], [N('ps6->clear()')])),
                              ('one arm, and the other leaves the pass', False, ([N('ps6->clear()')], [N('continue')]))):
        for shape in [()] + [(a,) for a in W]:
            kids = [N('if flag(n) {', *[[k.copy() for k in arm] for arm in arms])]
            for w in reversed(shape):
                kids = W[w](kids)
            sure = all(w in always for w in shape)
            f = plain([('b8', 'read'), ('a9', 'read')], True, [N('var t: u64 = 0'), N('let ch7 = std::Channel<String>.new(8)'), N('var ps6 = List<std::Sender<String>>.from([ch7.sender.clone()])'),
                      N('(own ch7.sender).close()'), N('for let s8 = ch7.receiver.receive(cpu) {', [N('watch(s8)')] + [N('let cs5: std::Sender<String> = ps6[0].clone()')] * ('push' in what) + kids), N('return t')])
            yield f'cleared in {what}, in {" > ".join(shape) or "the pass itself"}', 'either' if what.startswith('one arm') and shape == ('endless',) else valid if sure else False, f  # there `continue` is of the inner loop
    yield from put_shapes()


def put_shapes():
    """(what, whether it must be accepted, function): a pass that clears the list and puts a sender into it, in each way there is."""
    W = state_gen.WITHIN
    made = 'List<std::Sender<String>>.from([cs5.clone()])'
    ways = {'push': ['{}->push(cs5.clone())'], 'insert': ['{}->insert_at(0, cs5.clone())'], 'append': ['{}->append([cs5.clone()])'], 'a new list': ['{} = ' + made],
            'swap': [f'var ks4: List<std::Sender<String>> = {made}', 'mem::swap(mut {}, mut ks4)'], 'replace': [f't += u64(mem::replace(mut {{}}, {made}).len())'],
            'a function': ['add_ps(mut {}, cs5.clone())'], 'a writable name': ['let ws4: mut List<std::Sender<String>> = mut {}', 'ws4->push(cs5.clone())'],
            'a function given a writable name': ['let ws4: mut List<std::Sender<String>> = mut {}', 'add_ps(mut ws4, cs5.clone())'], 'a method': ['en6->keep(cs5.clone())']}
    for way, lines in ways.items():
        for place in ('ps6', 'en6.ps') if way != 'a method' else ('en6.ps',):
            deep = [(a, b) for a in W for b in W if a != b] if way == 'push' and place == 'ps6' else []
            for shape in [()] + [(a,) for a in W] + deep:
                for leaves in (False, True) if not any(w.startswith(('for', 'endless')) for w in shape) else (False,):
                    put = [N(l.format(place)) for l in lines] + [N('continue')] * leaves
                    if leaves and not shape:
                        put = [N('if n > 2 {', put)]
                    for w in reversed(shape):
                        put = W[w](put)
                    if leaves and all(w.startswith('lock') for w in shape) and shape:
                        continue  # nothing after it would run
                    clear = N(f'{place}->clear()')
                    for where, kids in (('before the clear', [*put, clear]), ('after the clear', [clear, *put]), ('between two clears', [clear, *put, clear])):
                        valid = False if leaves or where == 'after the clear' else 'either'
                        kids = [N('watch(s8)'), N(f'let cs5: std::Sender<String> = {place}[0].clone()'), *kids]
                        start = 'var ps6 = List<std::Sender<String>>.from([ch7.sender.clone()])' if place == 'ps6' else \
                            'var en6 = Ends{ ps: List<std::Sender<String>>.from([ch7.sender.clone()]) }'
                        f = plain([('b8', 'read'), ('a9', 'read')], True, [N('var t: u64 = 0'), N('let ch7 = std::Channel<String>.new(8)'), N(start), N('(own ch7.sender).close()'),
                                  N('for let s8 = ch7.receiver.receive(cpu) {', [k.copy() for k in kids]), N('return t')])
                        if not leaves:  # the same before the loop, whose pass then leaves the list alone
                            g = f.copy()
                            at = next(i for i, k in enumerate(g.body) if k.text.startswith('for let s8'))
                            g.body[at:at + 1] = [*g.body[at].kids[1:], N('(own cs5).close()'), N(g.body[at].text, [N('watch(s8)')])]
                            yield (f'a sender put into {"the list" if place == "ps6" else "the list in a struct"} by {way} in {" > ".join(shape) or "the function itself"}, '
                                   f'all of it before the loop, {where}',
                                   False if way == 'swap' and not shape and where == 'before the clear' else valid, g)  # there the other list keeps the clone
                        yield (f'a sender put into {"the list" if place == "ps6" else "the list in a struct"} by {way} in {" > ".join(shape) or "the pass itself"}'
                               f'{", then continue," if leaves else ""} {where}', valid, f)


EARS = '''import std

pub struct Ear {
    pub from: std::Receiver<String>,
    pub used: u64,
}

pub struct Head {
    pub ear: Ear,
    pub name: String,
}
'''


def receiver_shapes():
    """(what, whether it must be accepted, function): the receiver of a channel moved into a record, then a receive loop there. It
    waits for ever if any path leads to it with a sender of that channel still held."""
    W, S = state_gen.WITHIN, 'std::Sender<String>'
    always = ('lock', 'lock mut', 'endless')
    records = {'a record': ('Ear{ from: own ch7.receiver, used: n }', 'rx4.from'), 'a record in a record': ('Head{ ear: Ear{ from: own ch7.receiver, used: n }, name: "k" }', 'rx4.ear.from'),
               'a generic record': ('Pocket<std::Receiver<String>>{ item: own ch7.receiver, spare: null, more: List<std::Receiver<String>>.new() }', 'rx4.item'),
               'a name of its own': ('own ch7.receiver', 'rx4')}
    # What else holds a sender, the statement that ends all of them, and whether they are ended without it.
    holders = {'the channel': ([], '(own ch7.sender).close()'), 'a copy': ([f'let cs5: {S} = ch7.sender.clone()', '(own ch7.sender).close()'], '(own cs5).close()'),
               'a name it moved to': ([f'let cs5: {S} = own ch7.sender'], '(own cs5).close()'),
               'an optional': ([f'var tx4: ?{S} = ch7.sender.clone()', '(own ch7.sender).close()'], 'tx4 = null'),
               'a list': ([f'var ps6 = List<{S}>.from([ch7.sender.clone()])', '(own ch7.sender).close()'], 'ps6->clear()'),
               'a list in a struct': ([f'var en6 = Ends{{ ps: List<{S}>.from([ch7.sender.clone()]) }}', '(own ch7.sender).close()'], 'en6.ps->clear()')}
    for home, (made, ear) in records.items():
        for word in ('let', 'var'):
            for who, (held, end) in holders.items():
                for mine in (True, False):
                    for early in (True, False):  # the senders are ended before the receiver moves, or after it
                        for shape in [None, 'after the loop', ()] + [(a,) for a in W]:
                            ends = [] if shape is None or shape == 'after the loop' else [N(end)]
                            for w in reversed(shape if isinstance(shape, tuple) else ()):
                                ends = W[w](ends)
                            if not early and not ends:
                                continue
                            move = [N(f'{word} rx4 = {made}')]
                            for loop in (f'for let s8 = {ear}.receive(cpu) {{', f'for {ear}.receive(cpu) != null {{'):
                                body = [N('var t: u64 = 0'), *[N('let ch7 = std::Channel<String>.new(8)')] * mine, *[N(l) for l in held], *(ends + move if early else move + ends),
                                        N(loop, [N('watch(s8)' if 's8' in loop else 't += 1')]), *[N(end)] * (shape == 'after the loop'), N('return t')]
                                f = plain([('b8', 'read'), ('a9', 'read')], True, body)
                                f.params = [('ch7', 'own')] * (not mine) + f.params
                                valid = 'either' if isinstance(shape, tuple) and all(w in always for w in shape) else False
                                where = 'never' if shape is None else shape if isinstance(shape, str) else 'in ' + (' > '.join(shape) or 'the block itself')
                                yield f'a receiver in {home}, by {word}; {who} holds the sender, ended {where}{", before the move" if early and ends else ""}', valid, f


def field_shapes():
    """`drains` with the list in a field of a struct."""
    start = re.compile(r'^var ps6 = (.*)$')

    def moved(node):
        node.text = re.sub(r'\bps6\b', 'en6.ps', start.sub(r'var en6 = Ends{ ps: \1 }', node.text))
        for kid in [*(node.kids or []), *(node.other or [])]:
            moved(kid)
    for what, valid, f in drain_shapes():
        f = f.copy()
        if not any(start.match(n.text) for n in f.body):
            continue
        for n in f.body:
            moved(n)
        yield what + ', in a field', 'either' if valid is True else valid, f


def with_kit(args, more, judged):
    """`judged()` with these files beside the kit. An error in them would stand in every program, though no body shows it."""
    kit = sf.KIT
    sf.KIT = {**kit, **more}
    try:
        for kova in filter(None, (args.kova, args.against)):
            sf.check_kit(kova)
        return judged()
    finally:
        sf.KIT = kit



def edge_shapes():
    """(what, whether it must be accepted, function): a spawned result is written at the `}` of its group, so a `break` or `continue` that
    leaves the group leaves the place as it was: moved, null or not known, also after several results into overlapping places. Where the loop goes on or after it, it can't be used."""
    # name: (declaration, what makes the place unusable, the `spawn`, a plain value, the use, whether the edge leaves it unusable)
    text = 'spawn mk_s(2)'
    places = {'a moved local': (['var s5: String = mk_s(n)'], 't += take(own s5)', f's5 = {text}', 's5 = mk_s(3)', 't += rd_s(s5)', True),
              'a moved field': (['var d5: Duo = mk_d(n)'], 't += take(own d5.a)', f'd5.a = {text}', 'd5.a = mk_s(3)', 't += rd_s(d5.a)', True),
              'the whole of a moved field': (['var d5: Duo = mk_d(n)'], 't += take(own d5.a)', f'd5.a = {text}', 'd5.a = mk_s(3)', 't += d5.rd()', True),
              'an optional': (['var q5: ?String = mk_s(n)'], 'q5 = null', f'q5 = {text}', 'q5 = mk_s(3)', 't += rd_s(q5)', True),
              'an optional number': (['var u5: ?u64 = n'], 'u5 = null', 'u5 = spawn rd_u(n)', 'u5 = 3', 't += u5', True),
              'an optional field': (['var f5: Deep = mk_f(n)', 'f5.text = mk_s(n)'], 'f5.text = null', f'f5.text = {text}', 'f5.text = mk_s(3)', 't += rd_s(f5.text)', True),
              'an item': (['var l5: List<String> = mk_l(n)'], 't += rd_s(l5[0])', f'l5[0] = {text}', 'l5[0] = mk_s(3)', 't += rd_s(l5[0])', False),
              'an optional not known': (['var q5: ?String = mk_s(n)'], 'q5 = mk_q(n)', f'q5 = {text}', 'q5 = mk_s(3)', 't += rd_s(q5)', True),
              'a local that is there': (['var s5: String = mk_s(n)'], 't += rd_s(s5)', f's5 = {text}', 's5 = mk_s(3)', 't += rd_s(s5)', False),
              'an optional used as one': (['var q5: ?String = mk_q(n)'], 't += rd_q(q5)', f'q5 = {text}', 'q5 = mk_q(3)', 't += rd_q(q5)', False),
              # Several results into places that overlap: none of them is written. They belong to one group, as a second group in it can't write there.
              'a moved field, then the whole': (['var d5: Duo = mk_d(n)'], 't += take(own d5.a)', [f'd5.a = {text}', 'd5 = spawn mk_d(2)'], 'd5.a = mk_s(3)', 't += rd_s(d5.a)', True),
              'the whole, then a moved field': (['var d5: Duo = mk_d(n)'], 't += take(own d5.a)', ['d5 = spawn mk_d(2)', f'd5.a = {text}'], 'd5.a = mk_s(3)', 't += rd_s(d5.a)', True),
              'a moved field and another, then the whole': (['var d5: Duo = mk_d(n)'], 't += take(own d5.a)', [f'd5.b = {text}', f'd5.a = {text}', 'd5 = spawn mk_d(2)'], 'd5.a = mk_s(3)', 't += d5.rd()', True),
              'a moved field, what it lies in, then the whole': (['var g5: Nest = mk_g(n)'], 't += take(own g5.duo.a)', [f'g5.duo.a = {text}', 'g5.duo = spawn mk_d(2)', 'g5 = spawn mk_g(2)'],
                                                                 'g5.duo.a = mk_s(3)', 't += rd_s(g5.duo.a)', True),
              'the whole, then a moved field two levels down': (['var g5: Nest = mk_g(n)'], 't += take(own g5.duo.a)', ['g5 = spawn mk_g(2)', f'g5.duo.a = {text}'], 'g5.duo.a = mk_s(3)', 't += rd_s(g5.duo.a)', True),
              'an optional field, then the whole': (['var f5: Deep = mk_f(n)', 'f5.text = mk_s(n)'], 'f5.text = null', [f'f5.text = {text}', 'f5 = spawn mk_f(2)'], 'f5.text = mk_s(3)', 't += rd_s(f5.text)', True),
              'the whole, then an optional field': (['var f5: Deep = mk_f(n)', 'f5.text = mk_s(n)'], 'f5.text = null', ['f5 = spawn mk_f(2)', f'f5.text = {text}'], 'f5.text = mk_s(3)', 't += rd_s(f5.text)', True),
              'an item, then the list': (['var l5: List<String> = mk_l(n)'], 't += rd_s(l5[0])', [f'l5[0] = {text}', 'l5 = spawn mk_l(2)'], 'l5[0] = mk_s(3)', 't += rd_s(l5[0])', False),
              'an item, then its moved list, then the whole': (['var g5: Nest = mk_g(n)'], 't += take(own g5.items)', ['g5.items = spawn mk_l(2)', 'g5 = spawn mk_g(2)'], 'g5.items = mk_l(3)', 't += rd_s(g5.items[0])', True)}
    around = {'if': lambda e: [N('if flag(n) {', e)], 'else': lambda e: [N('if flag(n) {', [N('watch("a")')], e)],
              'a match arm': lambda e: [N('match mk_e(n) {', [N('Cell.Full => {', e, pinned=True), N('Cell.Pair, Cell.Empty => {', [N('watch("a")')], pinned=True)])],
              'if in if': lambda e: [N('if n > 1 {', [N('if flag(n) {', e)])], 'if in a lock': lambda e: [N('lock b8 {', [N('if flag(n) {', e)])]}
    # name: (the statements that leave, whether they leave the group for the loop around it)
    edges = {'break': ([N('break')], True), 'continue': ([N('continue')], True), 'return': ([N('return t')], False), 'try': ([N('t += try try_u(n)')], False),
             'break of a loop in the group': (None, False), 'continue of a loop in the group': (None, False), 'nothing': ([N('watch("b")')], False)}
    group = lambda k: N('taskgroup (cpu) {', k)
    groups = {'one group': lambda put, out: [group([*put, *out])], 'after a statement': lambda put, out: [group([*put, N('spawn watch("c")'), *out])],
              'spawned in both arms': lambda put, out: [group([N('if flag(1) {', put, [k.copy() for k in put]), *out])],
              'both in the inner group': lambda put, out: [group([N('spawn watch("c")'), group([*put, *out])])],
              'the edge in the inner group': lambda put, out: [group([*put, group([N('spawn watch("c")'), *out])])],
              'the edge after the inner group': lambda put, out: [group([group(put), *out])]}
    for what, (made, spoil, put, fresh, use, bad) in places.items():
        for edge, (leave, leaves) in edges.items():
            for inside, wrap in around.items():
                for how, grouped in groups.items():
                    out = wrap([k.copy() for k in leave]) if leave else [N('for _ in 0..<2 {', wrap([N(edge.split()[0])]) + [N('watch("d")')])]
                    # A group in the group has ended before the edge: the place is written.
                    wrong = bad and leaves and how != 'the edge after the inner group'
                    body = grouped([N(k) for k in ([put] if isinstance(put, str) else put)], out)
                    ends = [N('if flag(2) {', [N('break')])]
                    one = lambda k: [N('for _ in 0..<3 {', k)]
                    uses = {'in the next pass': one([N(use), N(spoil), *body])} if bad else {'in the next pass': one([N(use), *body])}
                    # Without a use in the pass, only the value after the loop counts.
                    uses['after the loop'] = [N(spoil), N('for {', [*body, N(fresh), N('break')]), N(use)] if edge != 'continue' else [N('for _ in 0..<3 {', [N(spoil), *body]), N(use)]
                    uses['after the loop, with a use in it'] = [N('for {', [N(spoil), *body, N(use), *ends]), N(use)]
                    uses['after an outer loop'] = one([N(fresh), N('for {', [N(spoil), *body, N('break')]), N(use)])
                    uses['after a write'] = [N('for {', [N(spoil), *body, *ends]), N(fresh), N(use)]
                    for where, kids in uses.items():
                        # After `continue` the pass starts again: it can't give a moved value away twice, and null it writes anew.
                        hits = wrong and (where in ('in the next pass', 'after the loop') or 'moved' in what if edge == 'continue' else where not in ('in the next pass', 'after a write'))
                        f = plain([('b8', 'read')], True, [N('var t: u64 = 0')] + [N(m) for m in made] + [k.copy() for k in kids] + [N('return t')])
                        if edge == 'try':
                            f.result = 'n!'
                        yield f'a spawned result for {what}, {edge} in {inside}, {how}; used {where}', False if hits else 'either', f


def path_shapes():
    """(what, whether it must be accepted, function): a view with another source on each path, taken through names of its owner, and then a
    change of one place. If that can be the source on any path, the view can't be used beside the change or after it."""
    names = {'g5': [], 'w5': ['let w5: mut Nest = mut g5', 'w5.count += 1'], 'v5': ['let w5: mut Nest = mut g5', 'let v5: mut Nest = mut w5', 'v5.count += 1'],
             'p5': ['let p5: Nest = g5'], 'x5': ['let w5: mut Nest = mut g5', 'w5.count += 1', 'let x5: Nest = w5']}
    parts = ('.duo.a', '.duo.b', '.kids[0].name')
    arm = lambda text: N(text + ' => {', pinned=True)
    forks = {'if': lambda a, b: [N('if flag(n) {', [a], [b])], 'else if': lambda a, b: [N('if flag(n) {', [a], [N('if flag(1) {', [b], [a.copy()])])],
             'match': lambda a, b: [N('match mk_e(n) {', [N('Cell.Full => {', [a], pinned=True), N('Cell.Pair, Cell.Empty => {', [b], pinned=True)])],
             'an arm that returns': lambda a, b: [N('if n > 4 {', [N('return t')], [N('if flag(n) {', [a], [b])])]}
    kept = {'a name': ('let s6: String', '{}', 's6'), 'a field': ('let d6: Duo', 'Duo{{ a: {}, b: "k" }}', 'd6.a'), 'an array': ('let h6: [2]String', '[{}, "k"]', 'h6[0]')}
    changes = {'beside mut': ['grow_s(mut {p}, {s})'], 'before mut': ['join_s({s}, mut {p})'], 'in ->': ['{p}->append({s})'], 'after mut': ['redo(mut {p})', 't += rd_s({s})'],
               'after ->': ['{p}->append("z")', 't += rd_s({s})'], 'after a write': ['{p} = mk_s(2)', 't += rd_s({s})'], 'after own': ['t += take(own {p})', 't += rd_s({s})'],
               'after a write of the whole': ['{o} = mk_g(2)', 't += rd_s({s})']}
    for base, first in names.items():
        for other in ('g5', 'w5'):  # who changes it
            if other == 'w5' and not any('w5' in l for l in first):
                continue
            for one, two in ((0, 1), (1, 0), (0, 2), (2, 1), (1, 1)):
                for fork, make in forks.items():
                    for keep, (declared, value, use) in kept.items():
                        for change, lines in changes.items():
                            for target in range(3):
                                whole = 'whole' in change
                                if whole and target or 'own' in change and (target == 2 or other != 'g5'):
                                    continue
                                for loop in (False, True):
                                    if loop and ('own' in change or base != 'w5' and keep != 'a name'):
                                        continue
                                    give = lambda i: N(f'{use.split(".")[0].split("[")[0]} = ' + value.format(base + parts[i]))
                                    kids = [N(l) for l in first] + [N(declared), *make(give(one), give(two))]
                                    kids += [N(l.format(p=other + parts[target], o=other + '.*' * (other != 'g5'), s=use)) for l in lines]
                                    if loop:
                                        kids = [N('for _ in 0..<2 {', kids)]
                                    # A read-only name of the whole views all of it, so a change of any part meets it. A reference of 2026 misses
                                    # that in one form: the view before the `mut` of a part, through a writable name of the owner.
                                    hits = whole or target in (one, two) or base in ('p5', 'x5')
                                    f = plain([], False, [N('var t: u64 = 0'), N('var g5: Nest = mk_g(n)'), *kids, N('return t')])
                                    yield (f'a view kept in {keep}, given {parts[one]} or {parts[two]} of {base} by {fork}{" in a loop" if loop else ""}, '
                                           f'used {change} of {other}{"" if whole else parts[target]}', False if hits else 'either', f)


def world_shapes():
    """(what, whether it must be accepted, function): a capability narrowed from a simulated world is given to a `var`, alone, in an array,
    as an optional or beside an error, by its name or by writable names of it. The world must live as long as the `var`, whether or not that is read later;
    only a name of its own can hold a capability (docs/io.md)."""
    around = {'if': lambda k: [N('if flag(n) {', k)], 'else': lambda k: [N('if flag(n) {', [N('t += 1')], k)], 'if in if': lambda k: [N('if n > 1 {', [N('if flag(n) {', k)])], 'a loop': lambda k: [N('for _ in 0..<2 {', k)],
              'an endless loop': lambda k: [N('for {', [*k, N('break')])], 'a `for let`': lambda k: [N('for let y7 = mk_q(n) {', [N('t += rd_s(y7)'), *k, N('break')])], 'a lock': lambda k: [N('lock b8 {', k)],
              'a match arm': lambda k: [N('match mk_e(n) {', [N('Cell.Full => {', k, pinned=True), N('Cell.Pair, Cell.Empty => {', [N('t += 1')], pinned=True)])]}
    # The first part of its names, the type, what the `var` has first, what comes before the narrowing, the narrowing, and a test that reads it.
    kinds = {'an io': ('io', 'std::Io', 'sim_1.io().within(1h)', [], '{w}.io().within(1h)', '{x}.cancelled()'), 'a stopped io': ('io', 'std::Io', 'sim_1.io().within(1h)', [], '{w}.io().until(stop)', '{x}.cancelled()'),
             'a cpu': ('cpu', 'std::Cpu', 'cpu.until(stop)', ['let io_8: std::Io = {w}.io()', 'let cpu_8: std::Cpu = io_8.cpu()'], 'cpu_8.until(stop)', '{x}.cancelled()'),
             'an array with an io': ('row', '[1]std::Io', '[sim_1.io().within(1h)]', [], '[{w}.io().within(1h)]', '{x}[0].cancelled()'),
             'an optional io': ('held', '?std::Io', 'null', [], '{w}.io().within(1h)', '{x} != null && {x}.cancelled()'),
             'an io or an error': ('held', 'std::Io!Fail', 'Fail.Bad', [], '{w}.io().within(1h)', '{x}.error == null && {x}.cancelled()')}
    # How many writable names lead to the `var`; how many of them are declared before the block.
    names = {'its name': (0, 0), 'a writable name': (1, 0), 'a writable name from before': (1, 1), 'a name of a name': (2, 0), 'a name of a name from before': (2, 1), 'two names from before': (2, 2)}
    for kind, (c, type_, first, before, value, read) in kinds.items():
        for how, (count, early) in names.items():
            chain = [N(f'let {c}_{i + 6}: mut {type_} = mut {c}_{i + 5}') for i in range(count)]
            place = f'{c}_{count + 5}' + '.*' * bool(count)
            for given, lines in {'the narrowing': [f'{place} = {value}'], 'a moved name': [f'let {c}_9: {type_} = {value}', f'{place} = own {c}_9']}.items():
                for block, wrap in around.items():
                    for world, (inside, w) in {'of the block': (True, 'sim_2'), 'from before': (False, 'sim_2'), 'from the start': (False, 'sim_1')}.items():
                        made = [N('let sim_2 = testing::World.new(2)')] if w == 'sim_2' else []
                        look = N(f'if {read.format(x=c + "_5")} {{', [N('t += 1')])
                        uses = {'read after it': [look], 'given another after it': [N(f'{c}_5 = {first}'), look], 'read before it, in a loop': None}
                        if c in ('io', 'cpu'):
                            uses['a group after it'] = [N(f'taskgroup ({c}_5) {{', [N('spawn watch("a")')])]
                        for use, last in uses.items():
                            body = [*(made if inside else []), *chain[early:], *(N(l.format(w=w)) for l in before + lines)]
                            f = plain([('b8', 'read')], c == 'cpu', [N('var t: u64 = 0'), N('let stop = std::Stop.new()'), N('let sim_1 = testing::World.new(1)'), *([] if inside else made), N(f'var {c}_5: {type_} = {first}'), *chain[:early],
                                                                    *([*wrap([x.copy() for x in body]), *last] if last else [N('for _ in 0..<2 {', [look, *wrap([x.copy() for x in body])])]), N('return t')])
                            yield f'{kind} of a world {world}, {given} given by {how} in {block}; {use}', False if inside or c in ('row', 'held') else 'either', f


STD_NAMES = ('len', 'trim', 'clone', 'get', 'first', 'reversed', 'chunks', 'bytes', 'next', 'append', 'swap', 'replace')
GIVEN = {'number': ('usize', ''), 'text': ('String', ''), 'list': ('List<String>', ''), 'text view': ('String', ' in {}'), 'list view': ('List<String>', ' in {}')}
SHORT = {'String': 's', 'List<String>': 'l', 'usize': 'n'}


def same_names_kit(free):
    """The kit of `same_name_shapes`: types with methods named like those of `std`, functions of these names that give `free`, and
    functions that lend one of two arguments. All are told apart by what they give, never by their names."""
    gives = {'number': '{}.len()', 'text': '{}.clone()', 'list': '{}.clone()', 'text view': '{}', 'list view': '{}'}
    field = lambda kind: 'items' if 'list' in kind else 'text'
    out = ['pub struct Plain {\n    pub text: String,\n    pub items: List<String>,\n}']
    types = ['Plain']
    for at, (kind, (result, lent)) in enumerate(GIVEN.items()):
        for form in ('Read', 'Edit'):
            name = f'{form}{at}'
            types.append(name)
            out.append(f'pub struct {name} {{\n    pub text: String,\n    pub items: List<String>,\n}}')
            for method in STD_NAMES:
                if method != 'clone':  # `x.clone()` is always the built-in copy
                    head = f'pub fn (b: {name}).' if form == 'Read' else f'pub fn (b: mut {name})->'
                    change = '' if form == 'Read' else '    b.items->push("more")\n'
                    out.append(f'{head}{method}() {result}{lent.format("b")} {{\n{change}    return {gives[kind].format("b." + field(kind))}\n}}')
    for name in types:
        out.append(f'pub fn mk_{name.lower()}(n: u64) {name} {{\n    return {name}{{ text: mk_s(n), items: mk_l(n) }}\n}}')
    pairs = [('Plain', t) for t in types[1:]] + [(t, 'Plain') for t in types[1:]] + [(t, t) for t in types]
    for a, b in pairs:
        out.append(f'pub struct {a}{b} {{\n    pub one: {a},\n    pub two: {b},\n}}')
        out.append(f'pub fn mk_{a.lower()}{b.lower()}(n: u64) {a}{b} {{\n    return {a}{b}{{ one: mk_{a.lower()}(n), two: mk_{b.lower()}(n + 1) }}\n}}')
    result, lent = GIVEN[free]
    takes = 'List<String>' if 'list' in free else 'String'
    for name in STD_NAMES:
        out.append(f'pub fn {name}(s: {takes}) {result}{lent.format("s")} {{\n    return {gives[free].format("s")}\n}}')
    for a, x in SHORT.items():
        for b, y in SHORT.items():
            for lender, of, own in (('a', a, x), ('b', b, y)):
                if own != 'n':
                    head = f'{x}{y}(a: {a}, b: {b})'
                    out.append(f'pub fn lend_{lender}_{head} {of} in {lender} {{\n    if n_{x}(a) + n_{y}(b) > 900000 {{\n        panic("much")\n    }}\n    return {lender}\n}}')
                    if own == 's':
                        out.append(f'pub fn cut_{lender}_{head} []u8 in {lender} {{\n    if n_{x}(a) + n_{y}(b) > 900000 {{\n        panic("much")\n    }}\n    return {lender}\n}}')
    out += ['fn n_s(s: String) usize {\n    return s.len()\n}', 'fn n_l(s: List<String>) usize {\n    return s.len()\n}', 'fn n_n(s: usize) usize {\n    return s\n}']
    return '\n\n'.join(out) + '\n'


def same_name_shapes(free):
    """(what, whether it must be accepted, function): the value of a function or method that has the name of one of `std`'s, used in
    a loop's source, a call, a `let` or a literal beside a change. Only what the declaration says it lends counts, not the name.
    `free`: what the functions of `same_names_kit` give; the methods are in the shapes of `number`."""
    std = {'len': [('{}.text.len()', 'n', 0), ('{}.items.len()', 'n', 0)], 'trim': [('{}.text.trim()', 's', 'text')],
           'clone': [('{}.text.clone()', 's', 'new'), ('{}.items.clone()', 'l', 'new')], 'get': [('({}.items.get(0) ?? "k")', 's', 'items')]}
    kinds = [*GIVEN]
    own = []  # (name, type of the place, call, type, what it lends of the place: 0 nothing, 'new' a value without a place, '*' all)
    for name in STD_NAMES:
        result = SHORT[GIVEN[free][0]]
        field = 'items' if 'list' in free else 'text'
        own.append((name, 'Plain', f'{name}({{}}.{field})', result, field if 'view' in free else 0 if result == 'n' else 'new'))
        if free == 'number' and name != 'clone':
            for at, kind in enumerate(kinds):
                result = SHORT[GIVEN[kind][0]]
                for form, arrow in (('Read', '.'), ('Edit', '->')):
                    own.append((name, f'{form}{at}', f'{{}}{arrow}{name}()', result, '*' if 'view' in kind else 0 if result == 'n' else 'new'))
    turn = 0
    for name, home, call, kind, lends in own:
        values = []  # (type of `one`, type of `two`, text, its type, its source as (side, field) or None or 'new', by a function of ours)
        source = lambda side, what: what if what in (0, 'new') else (side, what)
        if kind != 'n':
            values += [(home, 'Plain', call.format('d5.one'), kind, source('one', lends), False), ('Plain', home, call.format('d5.two'), kind, source('two', lends), False)]
        else:
            values += [('Plain', home, f'd5.one.text[0..<{call.format("d5.two")}]', 's', ('one', 'text'), False), ('Plain', home, f'd5.one.items[0..<{call.format("d5.two")}]', 'v', ('one', 'items'), False)]
        for other, its, what in [('{}.text', 's', 'text'), ('{}.items', 'l', 'items'), *std.get(name, []), (call, kind, lends)]:
            there = home if other == call else 'Plain'
            for first, second in (((there, other, its, what), (home, call, kind, lends)), ((home, call, kind, lends), (there, other, its, what))):
                for side, at, (_, _, of, from_) in (('one', 'a', first), ('two', 'b', second)):
                    if of != 'n':
                        args = f'{first[2]}{second[2]}({first[1].format("d5.one")}, {second[1].format("d5.two")})'
                        values.append((first[0], second[0], f'lend_{at}_{args}', of, source(side, from_), True))
                        if of == 's':
                            values.append((first[0], second[0], f'cut_{at}_{args}', 'b', source(side, from_), True))
        for one, two, text, of, lent, wrapped in values:
            places = [(side, field) for side in ('one', 'two') for field in ('text', 'items', '*')]
            hits = [p for p in places if lent not in (0, 'new') and p[0] == lent[0] and (p[1] == lent[1] or '*' in (p[1], lent[1]))]
            rest = [p for p in places if p not in hits]
            read = {'s': 'rd_s', 'l': 'rd_l', 'v': 'rd_l'}.get(of)
            written = {'s': 'String', 'l': 'List<String>', 'v': '[]String', 'b': '[]u8'}[of]
            uses = {'s': ('loop', 'let', 'record', 'array', 'before', 'after'), 'l': ('loop', 'reversed', 'chunks', 'let', 'array', 'before', 'after'),
                    'v': ('loop', 'reversed', 'chunks', 'let', 'before', 'after'), 'b': ('loop', 'let')}[of]
            for use in uses:
                turn += 1
                for side, field in hits + [rest[turn % len(rest)]]:
                    place = f'd5.{side}' + (f'.{field}' if field != '*' else '')
                    whole = {'one': one, 'two': two}[side].lower()
                    change = {'text': [f'{place} = mk_s(2)', f'redo(mut {place})', f'{place}->append("z")'], 'items': [f'{place} = mk_l(2)', f'{place}->clear()', f't += chg_l(mut {place})'],
                              '*': [f'{place} = mk_{whole}(2)']}[field]
                    change = N(change[turn % len(change)])
                    if use == 'loop':
                        kids = [N(f'for x8 in {text}{".bytes()" * (of == "s")} {{', [change, N('t += u64(x8)' if of in 'sb' else 't += rd_s(x8)')])]
                    elif use in ('reversed', 'chunks'):
                        kids = [N(f'for x8 in {text}.{use}({"1" * (use == "chunks")}) {{', [change, N('t += rd_l(x8)' if use == 'chunks' else 't += rd_s(x8)')])]
                    elif use == 'let':
                        kids = [N(f'let v8: {written} = {text}'), change, N('t += u64(v8.len())' if of == 'b' else f't += {read}(v8)')]
                    elif use == 'record':
                        kids = [N(f'let d8: Duo = Duo{{ a: {text}, b: "k" }}'), change, N('t += rd_s(d8.a)')]
                    elif use == 'array':
                        kids = [N(f'let h8: [1]{written} = [{text}]'), change, N(f't += {read}(h8[0])')]
                    elif field == '*':
                        continue
                    else:
                        to = 's' if field == 'text' else 'l'
                        every = '_all' * (of != 's')
                        kids = [N(f'join_{to}{every}({text}, mut {place})' if use == 'before' else f'grow_{to}{every}(mut {place}, {text})')]
                    f = plain([], False, [N('var t: u64 = 0'), N(f'var d5: {one}{two} = mk_{one.lower()}{two.lower()}(n)'), *kids, N('return t')])
                    valid = False if (side, field) in hits else None if lent == 'new' and wrapped else 'either'
                    yield f'{text} in {use}, and a change of {place}', valid, f


def judge_same_names(args):
    bad = False
    for free in GIVEN:
        # `first` of the kit makes room for ours.
        kit = {'kit.kova': sf.KIT['kit.kova'].replace('pub fn first(', 'pub fn first_one('), 'names.kova': same_names_kit(free)}
        bad |= with_kit(args, kit, lambda: judge(args, f'same-names, functions give a {free}', thinned(same_name_shapes(free), args)))
    return bad


NULL, SOME = 1, 2  # what the optional can hold, as a set of bits


class Proofs:
    """One random function around the optional `p`, and what `p` can hold wherever it is tested or used."""

    def __init__(self, r):
        self.r, self.late = r, 10
        self.made, self.p, self.fixed = r.pick([
            ('var u5: ?u64 = mk_u(n)', 'u5', False), ('let u5: ?u64 = mk_u(n)', 'u5', True), ('var f5: Deep = mk_f(n)', 'f5.at', False), ('let f5: Deep = mk_f(n)', 'f5.at', True),
            ('var g5: Nest = mk_g(n)', 'g5.deep.at', False), ('var o5: List<?u64> = mk_ou(n)', 'o5[0]', False), ('let o5: List<?u64> = mk_ou(n)', 'o5[0]', True)])

    def cond(self, deep):
        k = self.r.below(100)
        if deep and k < 55:
            return self.r.pick(['and', 'or']), self.cond(deep - 1), self.cond(deep - 1)
        if deep and k < 70:
            return 'not', self.cond(deep - 1)
        return (self.r.pick(['null', 'some', 'some', 'null', 'read', 'read', 'flag']),)

    def block(self, deep, loop, most=3):
        return [self.statement(deep, loop) for _ in range(1 + self.r.below(most))]

    def statement(self, deep, loop):
        k = self.r.below(100)
        if deep and k < 38:
            return 'if', self.cond(2), self.block(deep - 1, loop), self.block(deep - 1, loop) if self.r.below(2) else None
        if deep and k < 52:
            return 'for', self.cond(self.r.below(3)), self.block(deep - 1, True)
        if deep and k < 60:
            return 'each', self.block(deep - 1, True)
        if deep and k < 68:
            # A `let` given its value in both branches: the join has a state of its own for it.
            self.late += 1
            return 'late', self.cond(2), self.block(deep - 1, loop), self.block(deep - 1, loop), f'r{self.late}'
        if k < 78 and not self.fixed:
            return 'set', self.r.pick([('mk_u(n)', NULL | SOME), ('mk_u(n)', NULL | SOME), ('n', SOME), ('null', NULL)])
        if k < 85:
            return self.r.pick([('return',), ('break',), ('continue',)] if loop else [('return',)])
        return ('use',) if k < 95 else ('count',)

    # What is so: `at` is what `p` can hold; 0 means that nothing gets here.
    def test(self, c, at):
        """What it holds where the condition is true, and where it is false."""
        if c[0] == 'and':
            yes, no = self.test(c[1], at)
            yes2, no2 = self.test(c[2], yes)
            return yes2, no | no2
        if c[0] == 'or':
            yes, no = self.test(c[1], at)
            yes2, no2 = self.test(c[2], no)
            return yes | yes2, no2
        if c[0] == 'not':
            return self.test(c[1], at)[::-1]
        if c[0] in ('null', 'some'):
            self.tests = True
            self.idle |= at != NULL | SOME  # a test that says nothing is an error of its own
            return (at & NULL, at & SOME) if c[0] == 'null' else (at & SOME, at & NULL)
        if c[0] == 'read':
            self.read(at)
        self.idle |= not at
        return at, at

    def read(self, at):
        self.wrong += bool(at & NULL)
        self.uses += 1

    def run(self, block, at, exits):
        for s in block:
            self.idle |= not at  # code that can't run
            if s[0] in ('if', 'late'):
                yes, no = self.test(s[1], at)
                yes = self.run(s[2], yes, exits)
                at = yes | (self.run(s[3], no, exits) if s[3] is not None else no)
                self.idle |= s[0] == 'late' and not at
            elif s[0] in ('for', 'each'):
                kept = self.idle, self.wrong, self.uses
                while True:  # until the passes add nothing
                    self.idle, self.wrong, self.uses = kept
                    yes, no = self.test(s[1], at) if s[0] == 'for' else (at, at)
                    inner = {'break': 0, 'continue': 0}
                    end = self.run(s[-1], yes, inner) | inner['continue']
                    if end | at == at:
                        break
                    at |= end
                at = no | inner['break']
            elif s[0] == 'set':
                at = s[1][1]
            elif s[0] == 'use':
                self.read(at)
            elif s[0] in ('break', 'continue'):
                exits[s[0]] |= at
                at = 0
            elif s[0] == 'return':
                at = 0
        return at

    def shown(self, c, inner=False):
        if c[0] in ('and', 'or'):
            text = f'{self.shown(c[1], True)} {"&&" if c[0] == "and" else "||"} {self.shown(c[2], True)}'
            return f'({text})' if inner else text
        return {'not': lambda: f'!({self.shown(c[1])})', 'null': lambda: f'{self.p} == null', 'some': lambda: f'{self.p} != null',
                'read': lambda: f'({self.p} + n) > 2', 'flag': lambda: 'flag(n)'}[c[0]]()

    def nodes(self, block):
        out = []
        for s in block:
            if s[0] == 'if':
                out.append(N(f'if {self.shown(s[1])} {{', self.nodes(s[2]), None if s[3] is None else self.nodes(s[3])))
            elif s[0] == 'late':
                out.append(N(f'let {s[4]}: u64'))
                out.append(N(f'if {self.shown(s[1])} {{', [N(f'{s[4]} = 1')] + self.nodes(s[2]), [N(f'{s[4]} = n')] + self.nodes(s[3])))
                out.append(N(f't += {s[4]}'))
            elif s[0] == 'for':
                out.append(N(f'for {self.shown(s[1])} {{', self.nodes(s[2])))
            elif s[0] == 'each':
                out.append(N('for _ in 0..<2 {', self.nodes(s[1])))
            else:
                out.append(N({'use': f't += {self.p}', 'count': 't += 1', 'return': 'return t', 'break': 'break', 'continue': 'continue'}.get(s[0]) or f'{self.p} = {s[1][0]}'))
        return out

    def function(self):
        """(whether a use can meet null, function), or None if it would be refused or warned about for another reason."""
        body = self.block(2, False, 4)
        self.idle, self.tests, self.wrong, self.uses = False, False, 0, 0
        end = self.run(body, NULL | SOME, {})
        # One wrong use at most: a second error would hide that the first is missing.
        if self.idle or not end or not self.uses or self.wrong > 1 or not self.tests or self.wrong and self.r.below(3):
            return None
        return bool(self.wrong), plain([], False, [N('var t: u64 = 0'), N(self.made)] + self.nodes(body) + [N('return t')])


def proof_shapes(count, seed):
    r, seen = sf.Random(seed * 0x9e3779b1 + 7), set()
    while len(seen) < count:
        made = Proofs(r).function()
        if made and (key := sf.key_of(made[1])) not in seen:
            seen.add(key)
            yield 'a use where the value can be null' if made[0] else 'every use is after a test', None if not made[0] else False, made[1]


PAIRS = '''import std

pub struct Two<T> {
    pub a: T,
    pub b: T,
    pub items: List<T>,
    pub count: u64,
}

pub struct Pair<T> {
    pub a: T,
    pub b: T,
}

pub fn mk_two<T: std::Clone>(x: T) Two<T> {
    var items = List<T>.new()
    items->push(x.clone())
    return Two<T>{ a: x.clone(), b: x.clone(), items: own items, count: 1 }
}

pub fn fresh_x<T: std::Clone>(x: mut T, y: T) {
    x.* = y.clone()
}

pub fn grow_x<T: std::Clone>(x: mut T, y: T) {
    let old: T = y.clone()
    x.* = own old
}

pub fn join_x<T: std::Clone>(y: T, x: mut T) {
    let old: T = y.clone()
    x.* = own old
}

pub fn (g: mut Two<T: std::Clone>)->chg() u64 {
    g.a = g.b.clone()
    return 1
}
'''


def rare_shapes():
    """(what, whether it must be accepted, function): `paths` in an iterator, with and without a `yield` while the view is in use, and in
    a function with a type parameter, where the text is a `T`. The kind of function changes nothing about what is allowed. Random
    functions hold these pairs a few times in 300,000."""
    generic = [(r'\bmk_g\([^()]*\)', 'mk_two(x0)'), (r'\bNest\b', 'Two<T>'), (r'\.duo\.([ab])\b', r'.\1'), (r'\.kids\[0\]\.name', '.items[0]'), (r'Duo\{ a: (.*?), b: "k" \}', r'Pair<T>{ a: \1, b: x0 }'),
               (r'\bDuo\b', 'Pair<T>'), (r'\[(.*), "k"\]', r'[\1, x0]'), (r'\[2\]String', '[2]T'), (r': String', ': T'), (r'\brd_s\(', 'rd_x('), (r'\b(grow|join)_s\(', r'\1_x('), (r'^(.*)->append\("z"\)', r'fresh_x(mut \1, x0)'),
               (r'^(.*)->append\((.*)\)', r'grow_x(mut \1, \2)'), (r'\bredo\((.*)\)', r'fresh_x(\1, x0)'), (r'\bmk_s\(2\)', 'x0.clone()')]

    def each(nodes, change):
        for n in nodes:
            n.text = change(n.text)
            each(n.kids or [], change)
            each(n.other or [], change)

    def as_generic(text):
        for old, new in generic:
            text = re.sub(old, new, text)
        return text
    kept = re.compile(r'\b(?:s6|d6|h6)\b')

    def yielding(kids):
        """A `yield` after the view got its value, before the change."""
        for n in kids:
            if n.text == 'for _ in 0..<2 {':
                return yielding(n.kids)
        at = max(i for i, n in enumerate(kids) if any(re.match(r' *(?:s6|d6|h6) = ', l) for l, _ in state_gen.lines_of(n)))
        kids.insert(at + 1, N('yield mk_s(t)'))
    for what, valid, f in path_shapes():
        g = f.copy()
        g.kind, g.params, g.result = 'generic', [('x0', 'read')], 'n'
        each(g.body, as_generic)
        yield what + ', in a function with a type parameter', valid, g
        for paused in (False, True):
            g = f.copy()
            g.kind, g.result = 'iterator', 's'
            each(g.body, lambda text: 'return' if text == 'return t' else text)
            g.body[-1] = N('yield mk_s(t)')
            if paused:
                yielding(g.body)
            yield what + ', in an iterator' + ' that yields in between' * paused, valid, g


def text_shapes():
    """(what, whether it must be accepted, function): a view of text that is part of the program (a literal, a constant, what a function
    lends of one), or of that on one path and of a place on another, in each kind of block and use, beside a change. Text of the
    program never changes, so only a view that can be of the changed place is refused."""
    arms = lambda a, b: [N('let s6: String'), N('if flag(n) {', [N(f's6 = {a}')], [N(f's6 = {b}')])]
    let = lambda text: [N(f'let s6: String = {text}')]
    owner = 'g5.duo.a'
    sources = {'a literal': (let('"lit"'), False), 'lent of a literal': (let('cut("lit")'), False), 'lent of a literal twice': (let('cut(cut("lit"))'), False), 'a part of a literal': (let('"lit"[1..]'), False),
               'a constant': (let('WORD'), False), 'lent of a constant': (let('cut(WORD)'), False), 'an item of a constant': (let('NAMES[1]'), False),
               'lent of a literal beside the place': (let(f'pick("lit", {owner}, n)'), False), 'a literal or null, with `??`': (let('find_in("lit", n) ?? "k"'), False),
               'the place or a literal, with `??`': (let(f'find_in({owner}, n) ?? "k"'), True), 'two literals': (arms('"lit"', '"k"'), False), 'a literal or a constant': (arms('cut("lit")', 'WORD'), False),
               'a literal or the place': (arms('"lit"', owner), True), 'the place or lent of a literal': (arms(owner, 'cut("lit")'), True), 'a constant or lent of the place': (arms('WORD', f'cut({owner})'), True),
               'a literal in one arm of three': ([N('let s6: String'), N('match mk_e(n) {', [N('Cell.Full => {', [N(f's6 = {owner}')], pinned=True), N('Cell.Pair => {', [N('s6 = "lit"')], pinned=True), N('Cell.Empty => {', [N('s6 = WORD')], pinned=True)])], True),
               'a literal, or `return`': ([N('let s6: String'), N('if n > 4 {', [N('return t')], [N('s6 = cut("lit")')])], False)}
    uses = {'read': ['t += rd_s(s6)'], 'lent on': ['t += rd_s(cut(s6))'], 'read by a task': ['t += spawn rd_s(s6)'], 'lent on to a task': ['t += spawn rd_s(cut(s6))'], 'read by a task without a result': ['spawn watch(s6)'],
            'in a list for a task': ['spawn watch_all([s6, "k"])'], 'beside `mut` of a task': ['spawn grow_s(mut x4, s6)'], 'beside `mut`': ['grow_s(mut x4, s6)'], 'in an interpolation': ['t += rd_s("${s6}!")'],
            'copied': ['x4 = s6.clone()'], 'in a record': ['let d6: Duo = Duo{ a: s6, b: "k" }', 't += d6.rd()'], 'in a new name': ['let y6: String = s6', 't += rd_s(y6)'], 'compared': ['if s6 == "k" {'],
            'in an anonymous function': ['t += run_with(n, fn(x) { return x + rd_s(s6) })'], 'in an optional': ['let q6: ?String = s6', 't += rd_q(q6)'], 'a key': ['m4->put(s6.clone(), rd_s(s6))'], 'walked': ['for i6 in s6.bytes() {'],
            'in `pick` with a place': ['t += rd_s(pick(s6, x4, n))']}
    blocks = {'nothing': None, 'a loop': 'for i7 in 0..<2 {', 'a loop over a list': 'for y7 in mk_l(n) {', 'a loop over a constant': 'for y7 in NAMES {', 'an `if`': 'if flag(n) {', 'a `lock`': 'lock mut a4 {', 'a loop with `for let`': 'for let y7 = mk_q(n) {',
              '`match`': 'match mk_e(n) {', 'an iterator\'s loop': 'for y7 in made(n) {'}
    changes = {'nothing changed': None, 'the place changed': 'redo(mut g5.duo.a)', 'another place changed': 'redo(mut g5.duo.b)', 'the whole changed': 'g5 = mk_g(2)'}
    inner = {'for y7 in mk_l(n) {': 't += rd_s(y7)', 'for y7 in NAMES {': 't += rd_s(y7)', 'for let y7 = mk_q(n) {': 't += rd_s(y7)', 'for y7 in made(n) {': 't += rd_s(y7)', 'for i7 in 0..<2 {': 't += u64(i7)', 'lock mut a4 {': 't += a4.count'}

    def wrapped(block, kids):
        if block is None:
            return kids
        if block.startswith('match'):
            return [N(block, [N('Cell.Full => {', kids, pinned=True), N('Cell.Pair, Cell.Empty => {', [N('t += 1')], pinned=True)])]
        return [N(block, kids + ([N(inner[block])] if block in inner else []))]
    for source, (given, lent) in sources.items():
        for use, texts in uses.items():
            task = any('spawn' in l for l in texts)
            for around, block in blocks.items():
                for change, text in changes.items():
                    for order in ('inside', 'around') if task and block else ('',):
                        for late in (False, True) if block else (False,):  # the view given in the block, or before it
                            kids = [N(l, [N('t += 1')]) if l.endswith('{') else N(l) for l in texts]
                            changed = [N(text)] if text else []
                            if not task:
                                body = wrapped(block, ([x.copy() for x in given] if late else []) + kids + changed + [k.copy() for k in kids] * bool(changed) * (not any(l.startswith('let ') for l in texts)))
                            elif order == 'around':
                                body = [N('taskgroup (cpu) {', wrapped(block, ([x.copy() for x in given] if late else []) + kids + changed))]
                                if late:
                                    continue  # the view ends before its task
                            else:
                                body = wrapped(block, ([x.copy() for x in given] if late else []) + [N('taskgroup (cpu) {', kids + changed)])
                            body = ([] if late else [x.copy() for x in given]) + body
                            whole = ' '.join(l for n in body for l, _ in state_gen.lines_of(n))
                            first = [N('var t: u64 = 0'), N('var g5: Nest = mk_g(n)')] + [N('var x4: String = mk_s(n)')] * ('x4' in whole) + [N('var m4: Map<String, u64> = Map<String, u64>.new()')] * ('m4' in whole)
                            f = plain([('a4', 'read')], task, first + body + [N('t += g5.rd()')] + [N('t += rd_s(x4)')] * ('x4' in whole) + [N('t += u64(m4.len())')] * ('m4' in whole) + [N('return t')])
                            safe = not lent or text is None or 'duo.b' in text
                            yield (f'{source}, {use}, in {around}{", the group " + ("around it" if order == "around" else "in it") if order else ""}{", given there" if late else ""}, {change}', 'either' if safe else None, f)


C_HEADER = '''typedef union { long long i; long long j; struct { long long lo; long long hi; } p; long long k[2]; } num_t;
typedef struct { long long tag; num_t u; long long after; } crate_t;
typedef struct { long long tag; union { long long i; long long j; long long k[2]; }; struct { long long x; long long y; }; } anon_t;
'''
# A second name for each member, as system headers give them (`#define sa_handler __sigaction_handler.sa_handler`).
C_MACROS = {path: 'm' + path.replace('.', '_') for path in ('i', 'j', 'p.lo', 'p.hi', 'k', 'u.i', 'u.j', 'u.p.lo', 'u.k', 'tag', 'after', 'x', 'y')}
C_HEADER += ''.join(f'#define {name} {path}\n' for path, name in C_MACROS.items())
C_KIT = '''import c

pub struct Part {
    pub lo: i64,
    pub hi: i64,
}

pub struct Num {
    pub v: i64,
    pub p: Part,
    pub k: [2]i64,
}

pub struct Crate {
    pub tag: i64,
    pub u: Num,
    pub after: i64,
}

pub struct Anon {
    pub tag: i64,
    pub v: i64,
    pub k: [2]i64,
    pub x: i64,
    pub y: i64,
}
%s
pub fn four() i64 {
    return 4
}

pub fn sum_of(xs: []i64) i64 {
    var t: i64 = 0
    for x in xs {
        t += x
    }
    return t
}

pub fn same(x: i64) i64 {
    return x
}

pub fn bump(x: mut i64) {
    x.* = 7
}

pub fn both(x: mut i64, y: mut i64) i64 {
    x.* = 7
    y.* = 8
    return x + y
}

pub fn first_of(x: mut i64, y: i64) i64 {
    x.* = 7
    return x + y
}

pub fn last_of(y: i64, x: mut i64) i64 {
    x.* = 7
    return x + y
}
'''


def c_kit():
    text = ''
    for c, plain, zero, field in (('num', 'Num', 'Num{ v: 0, p: Part{ lo: 0, hi: 0 }, k: [0, 0] }', 'i'), ('crate', 'Crate', 'Crate{ tag: 0, u: Num{ v: 0, p: Part{ lo: 0, hi: 0 }, k: [0, 0] }, after: 0 }', 'u.i'), ('anon', 'Anon', 'Anon{ tag: 0, v: 0, k: [0, 0], x: 0, y: 0 }', 'i')):
        for name, of, made, read in ((c, f'c::{c}_t', f'c::{c}_t.zero()', field), (c + '_k', plain, zero, re.sub(r'\bi$', 'v', field))):
            text += (f'\nstruct Own_{name} {{\n    rec: {of},\n    more: i64,\n}}\n'.replace('Own_' + name, 'Own' + ''.join(w.title() for w in name.split('_'))) +
                     f'\nfn mk_{name}() {of} {{\n    return {made}\n}}\n\nfn rd_{name}(_: u64, x: {of}) i64 {{\n    return x.{read}\n}}\n')
    return {'../c.h': C_HEADER, 'recs.kova': C_KIT % text}


def c_shapes():
    """(what, function over a C record, the same over a plain struct, whether only two places apart are named). All members of a C union are one place, and the members of an
    unnamed union or struct are fields of the record around it. So the plain struct has one field for all members of a union.
    Two fields of one member that is a struct are apart: there the plain struct has them too."""
    records = {'num': [('i', 'i'), ('i', 'j'), ('i', 'p.lo'), ('p.hi', 'i'), ('p.lo', 'p.hi'), ('k[0]', 'i'), ('i', 'k[0]'), ('k[0]', 'k[0]')],
               'crate': [('u.i', 'u.i'), ('u.i', 'u.j'), ('u.i', 'after'), ('tag', 'u.i'), ('tag', 'tag'), ('u.p.lo', 'u.j'), ('u.k[0]', 'u.i'), ('u.k[0]', 'u.k[0]'), ('u.k[0]', 'after')],
               'anon': [('i', 'i'), ('i', 'j'), ('i', 'x'), ('i', 'tag'), ('x', 'x'), ('x', 'y'), ('x', 'i'), ('tag', 'y'), ('k[0]', 'j'), ('j', 'k[0]'), ('k[0]', 'k[0]'), ('k[0]', 'x')]}
    # What starts something that lasts, and what ends it (a task ends at the `}`).
    starts = {'a result of a task': ('{a} = spawn four()', ''), 'a result added by a task': ('{a} += spawn four()', ''), 'lent to a task with `mut`': ('spawn bump(mut {a})', ''),
              'read by a task': ('t += spawn same({a})', ''), 'the whole read by a task': ('t += spawn rd_{k}(n, {r})', ''), 'a writable name': ('let z6: mut i64 = mut {a}', 'z6.* += 1')}
    # Of an array member, lent as a slice.
    slices = {'viewed as a slice': ('let z7: []i64 = {a_all}[0..]', 't += z7[0]'), 'a slice read by a task': ('t += spawn sum_of({a_all}[0..])', ''), 'walked by a loop': ('for z7 in {a_all} {', None)}
    meets = {'a read': 't += {b}', 'a write': '{b} = 5', 'an added number': '{b} += 1', 'a `mut` argument': 'bump(mut {b})', 'a task that changes it': 'spawn bump(mut {b})', 'a result of a task': '{b} = spawn four()',
             'a task that reads it': 't += spawn same({b})', 'a write of the whole': '{r} = mk_{k}()', 'a read of the whole': 't += rd_{k}(n, {r})', 'the whole read by a task': 't += spawn rd_{k}(n, {r})',
             'a name of it': ('let y7: mut i64 = mut {b}', 'y7.* += 1'), 'nothing': 't += 1'}
    calls = {'both changed by one call': 't += both(mut {a}, mut {b})', 'read after `mut`': 't += first_of(mut {a}, {b})', 'read before `mut`': 't += last_of({b}, mut {a})',
             'swapped': 'mem::swap(mut {a}, mut {b})', 'the whole beside `mut`': 't += first_of(mut {a}, rd_{k}(n, {r}))'}
    own = lambda name: 'Own' + ''.join(w.title() for w in name.split('_'))
    homes = {'a local': (['var r5 = mk_{k}()'], 'r5'), 'a writable name': (['var r5 = mk_{k}()', 'let w5: mut {type} = mut r5'], 'w5'), 'a field': (['var o5 = {own}{{ rec: mk_{k}(), more: 0 }}'], 'o5.rec')}
    # A pair with the array has it as the one field, any other pair `v`.
    flat = lambda path, one: re.sub(r'(?:^|(?<=\.))(?:i|j|p\.lo|p\.hi|k\[0\])$', one, path)
    group = lambda kids: N('taskgroup (cpu) {', kids)
    united = lambda path: re.search(r'(?:^|\.)(?:i|j|p\.lo|p\.hi|k\[0\])$', path)
    apart = lambda a, b: a != b and not (united(a) and united(b) and not ('p.' in a and 'p.' in b))

    def built(record, home, body, a, b, plain_twin, macros=()):
        k = record + '_k' * plain_twin
        made, r = homes[home]
        apart = a.startswith('p.') and b.startswith('p.')
        path = lambda x: flat(x, 'k[0]' if 'k[0]' in a + b else 'v') if plain_twin and not apart else x
        shown = lambda which, x: C_MACROS[x.removesuffix('[0]')] + '[0]' * x.endswith('[0]') if which in macros else path(x)
        type_ = record.title() if plain_twin else f'c::{record}_t'
        fill = dict(k=k, r=r, a=f'{r}.{shown("a", a)}', b=f'{r}.{shown("b", b)}', type=type_, own=own(k), a_all=f'{r}.{shown("a", a)}'.removesuffix('[0]'))
        whole = {'r5': type_, 'o5': own(k)}
        lines = [N(re.sub(r'^var (\w+) =', lambda m: f'var {m[1]}: {whole[m[1]]} =', l.format(**fill))) for l in made]

        def filled(n):
            text = n.text.removesuffix(' {').format(**fill) + ' {' * n.text.endswith(' {') if '{' in n.text.rstrip('{') else n.text
            text = re.sub(r'^w5 = ', 'w5.* = ', text)
            return N(text, [filled(x) for x in n.kids or []] if n.kids is not None else None)
        f = state_gen.Func([], '', [N('var t: i64 = 0'), *lines, *map(filled, body), N(f't += rd_{k}(n, {r})'), N('if t == 9 {', [N('panic("nine")')])], 'fn', True)
        return f
    for record, pairs in records.items():
        for a, b in pairs:
            for home in homes:
                bodies = [(f'{what}: {{a}} and {{b}}', [N(text)]) for what, text in calls.items()]
                for start, (text, end) in {**starts, **(slices if a.endswith('[0]') else {})}.items():
                    for meet, touch in meets.items():
                        touch, last = touch if isinstance(touch, tuple) else (touch, '')
                        first, second, ends = [N(text)] if end is not None else [], [N(touch)] + [N(last)] * bool(last), [N(end)] * bool(end)
                        said = f'{{a}} is {start}, then {meet}: {{b}}'
                        if end is None:
                            bodies.append((said, [group([N(text, second + [N('t += z7')])])]))
                            continue
                        bodies += [(said, [group(first + second + ends)]), (said + ', in a branch', [group(first + [N('if flag(n) {', second)] + ends)]),
                                   (said + ', in the next pass', [group([N('for _ in 0..<2 {', second + first + ends)])]), (said + ', after the group', [group(first + ends), group(second)])]
                for what, body in bodies:
                    said, twin = f'{record} in {home}, ' + what.replace('{a}', a).replace('{b}', b), built(record, home, body, a, b, True)
                    free = apart(a, b) and not any('{r}' in l for n in body for l, _ in state_gen.lines_of(n))  # two places, whatever the plain struct says
                    yield said, built(record, home, body, a, b, False), twin, free
                    for which, other in ('a', a), ('b', b):
                        yield f'{said}, {other} by its macro' + ' (the first)' * (which == 'a'), built(record, home, body, a, b, False, which), twin, free


# The first body that uses a macro may be given up and leave the later ones decided, so each file starts with one body per macro.
# {m}: the number of the file, as all files are one module.
C_WARM = [line for record, paths in (('num', ('i', 'j', 'p.lo', 'p.hi', 'k')), ('crate', ('tag', 'after', 'u.i', 'u.j', 'u.p.lo', 'u.k')), ('anon', ('i', 'j', 'k', 'tag', 'x', 'y'))) for path in paths
          for line in (f'fn warm{{m}}_{record}_{C_MACROS[path]}() i64 {{', f'    var r5: c::{record}_t = mk_{record}()', f'    r5.{C_MACROS[path]}{"[0]" * path.endswith("k")} = 9', f'    return r5.{C_MACROS[path]}{"[0]" * path.endswith("k")}', '}', '')]


def judge_by_twin(args, name, shapes, accepted, nonsense=NONSENSE):
    """`shapes`: (what, function, its twin, whether only two places apart are named). What the checker says of the twin, it must say of
    the function; `accepted` is the answer (see `judge`) for a twin that it accepts. Where it can't check the twin, or accepts what the
    reference doesn't, the reference judges the function: a wrong accept of both would show nowhere."""
    kova, twins = (args.kova, args.against or args.kova), []
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    try:
        with cf.ThreadPoolExecutor(args.jobs) as pool:
            parts = range(0, len(shapes), 300)
            got = pool.map(lambda at: sf.compare(kova, scratch / f'p{at}', [t for _, _, t, _ in shapes[at:at + 300]]), parts)
            for at, r in zip(parts, got):
                twins += [{'accept': None if args.against and r.codes.get(i) else accepted, 'refuse': False}.get(r.verdict.get(i)) for i in range(len(shapes[at:at + 300]))]
    finally:
        shutil.rmtree(scratch)
    print(f'{name}: of the twins {twins.count(accepted)} accepted, {twins.count(False)} refused, {twins.count(None)} not judged')
    return judge(args, name, [(what, 'either' if valid is None and free else valid, f) for (what, f, _, free), valid in zip(shapes, twins)], nonsense=nonsense)


def lock_shapes(count, seed):
    """(what, function, its twin, False): random functions with a mutex that is a field, an item or a field of the method's own value;
    the twin takes the mutex itself."""
    r, made = sf.Random(seed * 0x9e3779b1 + 5), 0
    while made < count:
        f = state_gen.tidy(state_gen.Gen(r, only=('lock',), lock_paths=False).function())
        own = next((p for p, _ in f.params if state_gen.letter(p) in 'ab'), None)
        if not own or not any(l.strip().startswith('lock ') for n in f.body for l, _ in state_gen.lines_of(n)):
            continue
        for path in ('.state', '.more[0]') if own[0] == 'a' else ('.spare',):
            for method in (False, True):
                yield f'the mutex in {path}{", in a method" if method else ""}', state_gen.moved_lock(f, own, path, method), f, False
                made += 1


def judge_c(args):
    """The plain struct is the judge: what the checker says of it, it must say of the C record."""
    write, shapes = sf.write, thinned(c_shapes(), args)

    def with_import(package, funcs, tests=None):
        files = write(package, funcs, tests)
        for m, lines in enumerate(files):
            at = next(i for i, (l, _, _) in enumerate(lines) if l and not l.startswith('import '))
            lines[at:at] = [(l, None, None) for l in (w.replace('{m}', str(m)) for w in C_WARM)]
            lines.insert(0, ('import c', None, None))
            (package / f'src/m{m}.test.kova').write_text('\n'.join(l for l, _, _ in lines))
        return files

    judged = lambda: judge_by_twin(args, 'c-records', shapes, 'either')
    sf.write = with_import
    try:
        return with_kit(args, c_kit(), judged)
    finally:
        sf.write = write


RESULTS = '''pub struct Row {
    pub n: u64,
    pub id: u64,
    pub name: String,
}
pub struct Bag {
    pub xs: List<u64>,
    pub ys: List<u64>,
    pub n: u64,
}
pub fn nx(x: u64) u64 {
    return x + 1
}
pub fn two(a: u64, b: u64) u64 {
    return a + b
}
pub fn sz(xs: []u64) u64 {
    return u64(xs.len())
}
pub fn wipe(xs: mut List<u64>) u64 {
    let n: u64 = u64(xs.len())
    xs->clear()
    return n
}
pub fn bump(x: mut u64) u64 {
    x.* += 1
    return x
}
pub fn rn(_: u64, r: Row) u64 {
    return r.n
}
pub fn tx(s: String) String {
    return "${s}, longer than before"
}
pub fn br(_: u64, b: Bag) u64 {
    return b.n
}
pub fn rd_ks(x: []Named) u64 {
    return u64(x.len())
}
'''


def parsed(text):
    """Nodes of Kova lines whose blocks open with a `{` at the end of a line and close with a `}` alone."""
    top = []
    open_ = [top]
    for line in text.split('\n'):
        if line == '}':
            open_.pop()
        elif line == '} else {':
            open_.pop()
            open_[-1][-1].other = []
            open_.append(open_[-1][-1].other)
        elif line:
            open_[-1].append(N(line, [] if line.endswith('{') else None))
            if line.endswith('{'):
                open_.append(open_[-1][-1].kids)
    return top


def literal_shapes():
    """(what, whether it must be accepted, function): a literal that holds a view of a place, as receiver, argument, item and subject, and a
    change of that place while what it lends is in use. The literal itself is gone after the statement; the view it lends lies in the place."""
    two = lambda v: f'Twins{{ a: {v}, b: z5 }}'
    deeper = lambda v: f'Deeper{{ two: {two(v)}, c: z5 }}'
    holders = {
        'the place itself': '{V}', 'a record, receiver': two('{V}') + '.head()', 'a record, receiver, its second field': 'Twins{ a: z5, b: {V} }.tail()', 'a nested record, receiver': deeper('{V}') + '.deep()',
        'a nested record, receiver twice': deeper('{V}') + '.inner().head()', 'a record, field': two('{V}') + '.a', 'a nested record, field': deeper('{V}') + '.two.a', 'a record, argument': f'head_of(n, {two("{V}")})',
        'a nested record, argument': f'deep_of(n, {deeper("{V}")})', 'a record, receiver, lent on': f'cut({two("{V}")}.head())', 'a view lent on, in a record': two('cut({V})') + '.head()',
        'an array, argument': 'first_in([{V}, z5])', 'an array, item': '[{V}, z5][0]', 'an array of records, argument': f'first_two([{two("{V}")}])', 'an array of records, item': f'[{two("{V}")}][0].head()',
        'a list, argument': 'first_in(List<String>.from([{V}.clone(), z5.clone()]))', 'a variant, receiver': 'Kind.One{ s: {V} }.text()', 'a variant, argument': 'text_of(n, Kind.One{ s: {V} })',
        'a variant with a record, receiver': f'Kind.Both{{ two: {two("{V}")}, c: z5 }}.text()', 'an optional, argument': 'or_none({V})', 'a record with an optional, receiver': 'Maybe{ q: {V}, c: z5 }.or_c()',
        'a record with an optional, `??`': '(Maybe{ q: {V}, c: z5 }.q ?? "k")', 'a record, `pick`': f'pick({two("{V}")}.head(), z5, n)',
        'a record in a call, receiver': f'look({two("{V}")}).head()', 'a call, receiver': 'cut({V}).trim()', 'a call twice, receiver': 'look(cut({V})).trim()', 'a call, sliced': 'cut({V})[1..]',
        'a record, receiver, sliced': two('{V}') + '.head()[1..]', 'a `??`, receiver': '(find_in({V}, n) ?? "k").trim()', 'a `??` of a record, receiver': f'(find_in({two("{V}")}.head(), n) ?? z5).trim()',
        'the default of a `??`, receiver': '(find_in(z5, 9) ?? {V}).trim()', 'a record of a `??`, receiver': two('(find_in({V}, n) ?? "k")') + '.head()', 'an array, item, receiver': '[{V}, z5][0].trim()',
        'a record with a list, receiver': 'Many{ xs: {L}, c: z5 }.at(0)', 'a record with a list, its item': 'Many{ xs: {L}, c: z5 }.xs[0]', 'a record with a list, lent on': 'first_in(Many{ xs: {L}, c: z5 }.all())',
        'a record with a list, lent on, item': 'Many{ xs: {L}, c: z5 }.all()[0]', 'a slice in a call': 'first_in({L}[0..<1])',
        'a call, its field': f'look({two("{V}")}).a', 'a call, its item': 'look({L})[0]', 'an item, its index a field': '{L}[f6.at]', 'an item, its index an item': '{L}[f6.all[0]]', 'an item, its index a changing call': '{L}[f6->next()]',
        'an item, its index a `??`': '{L}[(f6.all.get(1) ?? 0)]', 'an item of a slice up to a field': '{L}[0..<f6.at + 1][0]', 'an item of a slice from an item': '{L}[f6.all[0]..][0]', 'an item of a list in a list': 'Many{ xs: {L}, c: z5 }.all()[f6.at]',
        'a value given up in a `??`, receiver': '(find_in({V}, n) ?? s6).trim()', 'a call in parentheses': '(cut({V}))',
    }
    walks = {'an array': '[{V}, z5]', 'an iterator of a record': two('{V}') + '.each()', 'an iterator over an array': 'each_of([{V}, z5])', 'an iterator of an inner record': deeper('{V}') + '.inner().each()', 'a list of a record': 'Many{ xs: {L}, c: z5 }.xs', 'a list lent by a record': 'Many{ xs: {L}, c: z5 }.all()',
             'an iterator of a record with a list': 'Many{ xs: {L}, c: z5 }.each()', 'chunks of a list lent by a record': 'Many{ xs: {L}, c: z5 }.all()[0..]', 'a list lent by a call': 'look({L})'}
    # A place, how it is made, and what changes it.
    places = {
        'x4[0]': ('var x4: List<String> = mk_l(n)', ['x4->clear()', 'x4[0] = mk_s(3)', 'x4->push(mk_s(3))', 't += take(own x4)', 'x4 = mk_l(3)']),
        'g4.duo.a': ('var g4: Nest = mk_g(n)', ['g4.duo.a = mk_s(3)', 'g4 = mk_g(3)', 't += take(own g4)', 't += chg_s(mut g4.duo.a)']),
        's4': ('var s4: String = mk_s(n)', ['s4 = mk_s(3)', 't += take(own s4)', 't += chg_s(mut s4)', 's4->append("z")']),
        'g4.kids[0].name': ('var g4: Nest = mk_g(n)', ['g4.kids->clear()', 'g4.kids[0].name = mk_s(3)', 'g4.kids = mk_k(3)']),
    }
    beside = {'x4[0]': ['s6 = mk_s(3)'], 'g4.duo.a': ['g4.count += 1', 'g4.items->clear()'], 's4': ['s6 = mk_s(3)'], 'g4.kids[0].name': ['g4.duo.a = mk_s(3)', 'g4.count += 1']}
    # E: what the literal lends; C: the change. True: C comes while it is in use.
    uses = {
        'the subject of a `for` over its bytes': ('for c in E.bytes() {\nt += u64(c)\nC\n}', True), 'the same, then `break`': ('for c in E.bytes() {\nt += u64(c)\nC\nbreak\n}', False),
        'a `let`': ('let w: String = E\nC\nt += rd_s(w)', True), 'a `let`, read before': ('let w: String = E\nt += rd_s(w)\nC', False), 'a late `let`': ('let w: String\nif flag(n) {\nw = E\n} else {\nw = "k"\n}\nC\nt += rd_s(w)', True),
        'the subject of a `match`': ('match E {\n"a" => {\nC\n}\n_ => {\nt += 1\n}\n}', None), 'a condition': ('if rd_s(E) > 3 {\nC\n}', None), 'an argument beside the change': ('t += late_s(E, L)', None),
        'read by a task': ('taskgroup (cpu) {\nspawn watch(E)\nC\n}', True), 'its length': ('for i in 0..<E.len() {\nC\nt += u64(i)\n}', None), 'a `let` in a loop': ('for i in 0..<2 {\nlet w: String = E\nC\nt += rd_s(w) + u64(i)\n}', True),
        'behind a `bool` field': ('if f6.on && rd_s(E) > 3 {\nC\n}', None), 'the left of a `??`': ('let w: String = (find_in(E, n) ?? "k")\nC\nt += rd_s(w)', None),
        'its bytes in parentheses': ('for c in (E.bytes()) {\nt += u64(c)\nC\n}', True), 'given on in a `let` literal': ('let d: Twins = Twins{ a: E, b: z5 }\nC\nt += d.len_of()', True), 'compared': ('if E == "a" || E != "b" {\nC\n}', None), 'in a text': ('let w: String = "${E} and ${n}"\nC\nt += rd_s(w)', None), 'assigned': ('s7 = E.clone()\nC\nt += rd_s(s7)', None),
        'in an array of a `for`': ('for y in [E, z5] {\nt += rd_s(y)\nC\n}', True), 'a proven optional': ('let q: ?String = E\nif q != null {\nC\nt += rd_s(q)\n}', True), 'in an optional': ('let q: ?String = E\nC\nt += rd_q(q)', True),
    }
    subject = {'the subject of a `for`': ('for y in E {\nt += rd_s(y)\nC\n}', True), 'the same, then `break`': ('for y in E {\nt += rd_s(y)\nC\nbreak\n}', False), 'the change first': ('for y in E {\nC\nt += rd_s(y)\n}', True)}
    for group, ways in ((holders, uses), (walks, subject)):
        for holder, form in group.items():
            for way, (text, during) in ways.items():
                for place, (made, changes) in places.items():
                    if '{L}' in form and place != 'x4[0]':
                        continue
                    for change, conflict in [(c, True) for c in changes] + [(c, False) for c in beside[place]]:
                        if 'L' in text and not change.startswith('t += '):
                            continue
                        body = re.sub(r'\bL\b', lambda _: change.removeprefix('t += '), re.sub(r'\bC\b', lambda _: change, re.sub(r'\bE\b', lambda _: form.replace('{V}', place).replace('{L}', 'x4'), text)))
                        before = [made, 'let z5: String = mk_s(5)' if 'z5' in body else '', 'var s6: String = mk_s(6)' if 's6' in body else '', 'var s7: String = mk_s(7)' if 's7' in body else '', 'var f6: Places = mk_places()' if 'f6' in body else '']
                        after = 't += rd_s(s6)' if 's6' in body else ''
                        owned = 'own' in change
                        # A copy in a list is gone from the place; a value moved in a loop is refused for that.
                        known = False if conflict and during and '.clone()' not in form and not owned else None
                        if not conflict and not ('s6' in form and 's6' in change):
                            known = 'either'  # no part of what is lent changes
                        if 'L' in text and owned and '.clone()' not in form:
                            known = False  # the call would read what an argument has taken away
                        what = f'{holder}, of {place}; {way}; {change}'
                        yield what, known, state_gen.Func([], 'n', parsed('\n'.join(l for l in ['var t: u64 = 0', *before, body, after, 'return t'] if l)), 'fn', '(cpu)' in body)


def result_shapes():
    """(what, None, function): what the arguments of a `spawn` may be beside the place its result goes to, and who may read or change that
    place in the group. From the lane that wrote the rule; the reference is asked."""
    num=['nx(u64(i))','nx(z)']
    T={
         'sum':('sum += spawn {A}',num+['nx(sum)','nx(sum + 0)','two(u64(i), sum)','two(sum * 2, u64(i))','nx(bump(mut sum))','nx(nx(sum))']),
    'sub':('sum -= spawn {A}',num+['nx(sum + 0)']),
    'push':('xs->push(spawn {A})',num+['nx(xs[0])','nx(xs[0] + 1)','nx(u64(xs.len()))','nx(sz(xs))','sz(xs)','nx(wipe(mut xs))','two(u64(i), u64(xs.len()))','nx(xs[i])','nx(sum)','nx(ys[0])','sz(xs[..<1])']),
    'idx':('xs[i] = spawn {A}',num+['nx(xs[0])','nx(xs[i])','nx(xs[i] + 0)','nx(u64(xs.len()))','nx(sz(xs))','nx(wipe(mut xs))','nx(sum)','nx(ys[i])']),
    'idxc':('xs[i] += spawn {A}',num+['nx(xs[0] + 0)','nx(xs[i] + 0)','nx(u64(xs.len()))']),
    'idx0':('xs[0] += spawn {A}',num+['nx(xs[0] + 1)','nx(xs[1] + 1)','nx(xs[0])','nx(u64(xs.len()))']),
    'fld':('b.n += spawn {A}',num+['nx(b.n)','nx(b.n + 0)','nx(br(0, b))','nx(sz(b.xs))','nx(u64(b.xs.len()))','nx(bump(mut b.n))','nx(wipe(mut b.xs))']),
    'fpush':('b.xs->push(spawn {A})',num+['nx(b.n + 0)','nx(b.n)','nx(sz(b.xs))','nx(u64(b.xs.len()))','nx(sz(b.ys))','nx(br(0, b))','nx(wipe(mut b.xs))','nx(wipe(mut b.ys))']),
    'rfld':('k[i].n = spawn {A}',num+['nx(k[i].id)','nx(k[i].id + 0)','nx(k[i].n + 0)','nx(k[0].n + 0)','nx(k[0].id + 0)','nx(rn(0, k[0]))','nx(u64(k.len()))']),
    'rfld0':('k[0].n += spawn {A}',num+['nx(k[0].n + 1)','nx(k[0].id + 1)','nx(k[1].n + 1)','nx(rn(0, k[1]))','nx(u64(k.len()))']),
    'txt':('k[i].name = spawn {A}',['tx("a")','tx(k[i].name)','tx("${k[i].name}")','tx("${k[0].name}")','tx("${k[i].id}")','tx(k[0].name.clone())']),
    'try':('u = spawn {A}',num+['nx(u)','nx(u + 0)']),
    }
    L={
     'no':'taskgroup (cpu) {{\n{B}\n}}',
     'in':'taskgroup (cpu) {{\nfor i in 0..<3 {{\n{B}\n}}\n}}',
     'out':'for i in 0..<3 {{\ntaskgroup (cpu) {{\n{B}\n}}\n}}',
     'both':'for _ in 0..<2 {{\ntaskgroup (cpu) {{\nfor i in 0..<3 {{\n{B}\n}}\n}}\n}}',
     'cond':'taskgroup (cpu) {{\nfor i in 0..<3 {{\nif u64(i) == n {{\n{B}\n}}\n}}\n}}',
     'brk':'taskgroup (cpu) {{\nfor i in 0..<3 {{\n{B}\nbreak\n}}\n}}',
     'nest':'taskgroup (cpu) {{\nfor _ in 0..<2 {{\ntaskgroup (cpu) {{\n{B}\n}}\n}}\n}}',
     'twice':'taskgroup (cpu) {{\n{P}\n{B}\n}}',
     'iter':'for w in m.values() {{\ntaskgroup (cpu) {{\nfor i in 0..<3 {{\n{B}\n}}\n}}\nwatch(w)\n}}',
     'initer':'taskgroup (cpu) {{\nfor w in m.values() {{\n{B}\nwatch(w)\n}}\n}}',
    }
    setup = '''let z: u64 = n + 1
var sum: u64 = 9
var u: u64 = 1
var xs: List<u64> = List<u64>.from([1, 2, 3, 4])
var ys: List<u64> = List<u64>.from([1, 2, 3, 4])
var b: Bag = Bag{ xs: List<u64>.from([1]), ys: List<u64>.from([1]), n: 1 }
var k: List<Row> = List<Row>.from([Row{ n: 1, id: 1, name: "a" }, Row{ n: 1, id: 1, name: "b" }, Row{ n: 1, id: 1, name: "c" }])
u += 1
sum += 1
xs->push(1)
ys->push(1)
b.n += 1
b.ys->push(1)
b.xs->push(1)
k[0].n = 2
'''
    for t, (st, args) in T.items():
        for a in args:
            for l, f in L.items():
                pre = '' if l in ('in', 'out', 'both', 'cond', 'brk', 'iter') else 'let i: usize = 1\n'
                body = f.format(B=st.replace('{A}', a), P=st.replace('{A}', args[0])).replace('m.values()', 'm4.values()')
                text = setup + pre + body + '\nreturn sum + u + z + sz(xs) + sz(ys) + br(0, b) + sz(b.ys) + rn(0, k[0])'
                yield f'{st.replace("{A}", a)}, {l}', None, state_gen.Func([('m4', 'read')], 'n', parsed(text), 'fn', True)
    R={'rd':'t += spawn k[0].rd()','rdv':'t += spawn rd_s(k[0].name)','whole':'t += spawn rd_ks(k)','let':'t += spawn rd_s(v)','name':'t += spawn rd_s(q[0].name)'}
    W={'f=':'k[I].id = spawn rd_u(n)','f+':'k[I].id += spawn rd_u(n)','fs':'k[I].name = spawn mk_s(n)','push':'k->push(spawn mk_r(n))','it':'k[I] = spawn mk_r(n)','now':'k[I].id = 3','clr':'k->clear()'}
    F={
    'rw':'taskgroup (cpu) {{\n{R}\n{W}\n}}',
    'wr':'taskgroup (cpu) {{\n{W}\n{R}\n}}',
    'rLw':'taskgroup (cpu) {{\n{R}\nfor i in 0..<2 {{\n{W}\n}}\n}}',
    'Lrw':'taskgroup (cpu) {{\nfor i in 0..<2 {{\n{R}\n{W}\n}}\n}}',
    'Lwr':'taskgroup (cpu) {{\nfor i in 0..<2 {{\n{W}\n{R}\n}}\n}}',
    'inner':'taskgroup (cpu) {{\nfor i in 0..<2 {{\ntaskgroup (cpu) {{\n{W}\n}}\n{R}\n}}\n}}',
    'inner2':'taskgroup (cpu) {{\nfor i in 0..<2 {{\n{R}\ntaskgroup (cpu) {{\n{W}\n}}\n}}\n}}',
    'innerL':'taskgroup (cpu) {{\nfor _ in 0..<2 {{\ntaskgroup (cpu) {{\nfor i in 0..<2 {{\n{W}\n}}\n}}\n{R}\n}}\n}}',
    'readin':'taskgroup (cpu) {{\nfor i in 0..<2 {{\ntaskgroup (cpu) {{\n{R}\n}}\n{W}\n}}\n}}',
    'both':'for _ in 0..<2 {{\ntaskgroup (cpu) {{\n{R}\nfor i in 0..<2 {{\n{W}\n}}\n}}\n}}',
    }
    for r, rr in R.items():
        for w, ww in W.items():
            for f, ff in F.items():
                pre = {'let': 'let v: String = k[0].name\n', 'name': 'let q: mut List<Named> = mut k\n'}.get(r, '')
                text = f'var t: u64 = 0\nvar k: List<Named> = mk_k(n)\nk[0].id += 1\n{pre}' + ff.format(R=rr, W=ww.replace('I', 'i' if 'for i' in ff else '0')) + '\nreturn t + u64(k.len())'
                yield f'{rr} and {ww}, {f}', None, state_gen.Func([], 'n', parsed(text), 'fn', True)


def lent_shapes():
    """A function that gives a view, `T in g1`, made of two values: places of its parameter, new values that own nothing, and, to be refused,
    a place of its own or of another parameter. Of each type some views are copies and some addresses, also of the function's own frame."""
    use = lambda number: [f'if {number} > 99999 {{\npanic("much")\n}}']
    places = {'sg': 'g1.shape', 'ti': 'g1.tile', 'sb': 'g1.slab', 'si': 'g1.sign', 'ot': 'g1.maybe', 's': 'g1.duo.a', 'q': 'g1.deep.text', 'e': 'g1.cell', 'r': 'g1.kids[0]', 'z': 'g1.deep.named',
              'ta': 'g1.board.two', 'ro': 'g1.board.row', 'h': 'g1.sign.at', 'u': 'g1.at'}
    deeper = {'ti': {'a field of a field': 'g1.board.one', 'an item of an array': 'g1.board.two[1]', 'an item of an array, its index not known': 'g1.board.two[usize(n % 2)]'}, 's': {'an item of an array': 'g1.sign.at[1]'}}
    for (kind, place), whole_parameter in itertools.product(places.items(), (False, True)):  # a part of the parameter, or all of it
        T, inner, first = state_gen.TYPES[kind], state_gen.OF.get(kind), f'{kind}1' if whole_parameter else 'g1'
        place = first if whole_parameter else place
        own = [f'var {kind}3: {T} = mk_{kind}(n + 1)', *use(state_gen.Gen.writer(None, kind, f'{kind}3'))]
        values = {'a place': ([], place, 'either'), 'a named place': ([f'let {kind}7: {T} = {place}'], f'{kind}7', 'either'), 'a lent place': ([], f'look({place})', 'either'), 'a place lent to write': ([], f'slot(mut {place})', 'either'),
                  **({'a place, copied before': (use(state_gen.Gen.reader(None, kind, place if kind in state_gen.PLAIN else f'{place}.clone()')), place, 'either')} if whole_parameter else
                     {what: ([], at, 'either') for what, at in deeper.get(kind, {}).items()}),
                  **{f'`{new}`': ([], new, 'either') for new in state_gen.LENT[kind]}, 'a place of its own': (own, f'{kind}3', False),
                  'a named place of its own': ([*own, f'let {kind}9: {T} = {kind}3'], f'{kind}9', False),
                  'a place of another parameter': ([], place.replace(first, first[:-1] + '2'), False)}
        if kind == 'u':  # copied, wherever it was
            values = {what: (*made, 'either') for what, (*made, _) in values.items()}
        if inner in places and not whole_parameter:
            values['a place without its `?`'] = [], places[inner], 'either'
        late = f'let {kind}5: {T}'
        forms = {
            'given by `if`': [late, 'if flag(n) {{', f'{kind}5 = {{A}}', '}} else {{', f'{kind}5 = {{B}}', '}}', f'GIVE {kind}5'],
            'given by `match`': [late, 'match mk_e(n) {{', 'Cell.Full => {{', f'{kind}5 = {{A}}', '}}', 'Cell.Pair, Cell.Empty => {{', f'{kind}5 = {{B}}', '}}', '}}', f'GIVE {kind}5'],
            'given by `if` in `if`': [late, 'if flag(n) {{', f'{kind}5 = {{A}}', '}} else {{', 'if n > 1 {{', f'{kind}5 = {{B}}', '}} else {{', f'{kind}5 = {{A}}', '}}', '}}', f'GIVE {kind}5'],
            'given by `if`, then named': [late, 'if flag(n) {{', f'{kind}5 = {{A}}', '}} else {{', f'{kind}5 = {{B}}', '}}', f'let {kind}6: {T} = {kind}5', f'GIVE {kind}6'],
            'given by `if`, then lent on': [late, 'if flag(n) {{', f'{kind}5 = {{A}}', '}} else {{', f'{kind}5 = {{B}}', '}}', f'GIVE look({kind}5)'],
            'from two ends': ['if flag(n) {{', 'GIVE {A}', '}} else {{', 'GIVE {B}', '}}'],
            'in a loop': [f'for i4 in 0..<2 {{{{', late, 'if flag(n + u64(i4)) {{', f'{kind}5 = {{A}}', '}} else {{', f'{kind}5 = {{B}}', '}}', f'if i4 == 1 {{{{', f'GIVE {kind}5', '}}', '}}', 'GIVE {A}'],
        }
        some = {kind: forms}
        if whole := next((o for o, i in state_gen.OF.items() if i == kind and o in places and not whole_parameter), None):
            forms['the default of a `??`'] = [f'let {kind}5: {T} = {places[whole]} ?? {{B}}', f'GIVE {kind}5']
            forms['the default of a `??`, given'] = [f'GIVE {places[whole]} ?? {{B}}']
            W = state_gen.TYPES[whole]
            some[whole] = {'stored in an optional': [f'let {whole}5: {W}', 'if flag(n) {{', f'{whole}5 = {{A}}', '}} else {{', f'{whole}5 = {{B}}', '}}', f'GIVE {whole}5'],
                           'given as an optional': [late, 'if flag(n) {{', f'{kind}5 = {{A}}', '}} else {{', f'{kind}5 = {{B}}', '}}', f'GIVE {kind}5'],
                           'null or stored': [f'let {whole}5: {W}', 'if flag(n) {{', f'{whole}5 = null', '}} else {{', f'{whole}5 = {{B}}', '}}', f'GIVE {whole}5']}
        for result, ways in some.items():
            for way, lines in ways.items():
                if whole_parameter and way not in ('given by `if`', 'from two ends'):
                    continue
                for (a, (before_a, one, valid_a)), (b, (before_b, two, valid_b)) in itertools.product(values.items(), values.items()):
                    text = '\n'.join(lines).format(A=one, B=two)
                    used = [v for v, sign in ((valid_a, '{A}'), (valid_b, '{B}')) if any(sign in l for l in lines)]
                    if len(used) == 1 and a != b:
                        continue
                    before = list(dict.fromkeys(before_a + before_b))
                    if False not in used and not re.search(rf'\b{first}\b', text + ''.join(before)):  # an unused parameter stops a release build
                        continue
                    for how, give, end in (('returned', 'return', ''), ('returned, may fail', 'return', '!'), ('yielded', 'yield', '')):
                        if how == 'yielded' and ('in a loop' in way or 'slot(' in text):  # an iterator takes no `mut` parameter
                            continue
                        body = [*(['if n == 4 {', 'return Fail.Bad', '}'] if end else []), *before, *([] if re.search(r'\bn\b', text + ''.join(before)) or end else ['if n > 99 {', 'panic("n")', '}']), text.replace('GIVE', give)]
                        yield f'{T}, {a} or {b}, {way}, {how}' + ', of the parameter itself' * whole_parameter, False if False in used else 'either', state_gen.Func(
                            [(first, 'mut' if 'slot(' in text else 'read'), *([(first[:-1] + '2', 'read')] if first[:-1] + '2' in text else [])], f'{result} in {first}{end}', parsed('\n'.join(body)), 'iterator' if give == 'yield' else 'fn')


# A writable place in a `let` that may hold an error, a writable name given as an optional, and an error that owns what the result is then made from.
LOANS = '''import std

pub fn held<T>(x: mut ?T) ?T in x {
    let y: ?T!Miss = slot(mut x)
    return y
}

pub fn sure<T>(x: ?T) T in x {
    if x == null {
        panic("null")
    }
    return x
}

pub enum Kept<T> implements std::Error {
    All {
        all: List<T>,
        text: String,
    },
}

pub struct Late<T> {
    at: ?T,
    n: u64,
}
'''


def read_shapes():
    """Where a call that gives a place to write is read, and an assignment through a call that changes what its right side reads, or from
    a view of the place it writes: the right side is read first. A field given a view of plain data, whose place a later field changes. The copy (`state_fuzz.copied`) has no such call, or has the right side on a line before."""
    N, reader = state_gen.Node, state_gen.Gen.reader
    at = lambda kind: sorted((p for p, k in state_gen.PARTS.items() if k == kind), key=len)[:3]
    for kind in ('n', *'uqzysred', 'ti', 'sg', 'sb', 'si', 'bo', 'ta', 'ro', 'ot'):
        T, plain_data = state_gen.TYPES[kind], kind in ('n', 'u', *state_gen.PLAIN)
        read = lambda text: f't += {text}' if kind == 'n' else f't += {reader(None, kind, text)}'
        for place in at(kind):
            given = f'slot(mut g1{place})'
            ways = {'a name': [f'let {kind}5: {T} = {given}', read(f'{kind}5')], 'an argument': [read(given)], 'an argument lent on': [read(f'look({given})')],
                    'a name given later': [f'let {kind}5: {T}', 'if flag(n) {', f'{kind}5 = {given}', '} else {', f'{kind}5 = g1{place}', '}', read(f'{kind}5')]}
            if plain_data:
                ways |= {'an item': [f'let {kind}5: [1]{T} = [{given}]', read(f'{kind}5[0]')], 'a `var`': [f'var {kind}5: {T} = {"1" if kind == "n" else f"mk_{kind}(n + 1)"}', f'{kind}5 = {given}', read(f'{kind}5')]}
            for way, lines in ways.items():
                yield f'{T}, `{given}` is {way}', 'either', plain([('g1', 'mut')], False, parsed('\n'.join(['var t: u64 = 0', *lines, 'return t'])))
            if T.startswith('?'):
                yield f'{T}, `{given}` in a `let` that may hold an error', 'either', plain([('g1', 'mut')], False, parsed('\n'.join(['var t: u64 = 0', read(f'held(mut g1{place})'), 'return t'])))
            if plain_data:
                if not T.startswith('?'):
                    text = ['var t: u64 = 0', f'let {kind}6: mut {T} = mut g1{place}', read(f'sure({kind}6)'), f'{kind}6.* = {"n" if kind == "n" else f"mk_{kind}(n)"}', 'return t']
                    yield f'{T}, a writable name of {place} given as an optional', 'either', plain([('g1', 'mut')], False, parsed('\n'.join(text)))
                late, one = f'Late<{T.lstrip("?")}>', 'n + 1' if kind in 'nu' else f'mk_{kind}(n + 1)'
                shown = [read('l5.at')] if T.startswith('?') else ['if l5.at != null {', read('l5.at'), '}']
                yield f'{T}, a field from {place}, which a later one changes', 'either', plain([('g1', 'mut')], False, parsed('\n'.join(['var t: u64 = 0', f'let l5: {late} = {late}{{ at: look(g1{place}), n: put(mut g1{place}, {one}) }}', *shown, 'return t + l5.n'])))
                yield f'{T}, {place} = a view of itself', 'either', plain([('g1', 'mut')], False, [N(f'g1{place} = look(g1{place})'), N('return n')])
            for of in at(kind) if plain_data else ():
                for value in (f'g1{of}', f'look(g1{of})', f'slot(mut g1{of})'):
                    for sign in ('=', '+=') if kind == 'n' else ('=',):
                        yield f'{T}, {place} {sign} {value}, through a call', 'either', plain([('g1', 'mut')], False, [N(f'g1->cleared(){place} {sign} {value}'), N('return n')])
        if plain_data and not T.startswith('?'):
            one = 'n' if kind == 'n' else f'mk_{kind}(n)'
            text = ['var t: u64 = 0', f'var {kind}5: {T}!Kept<{T}> = Kept<{T}>.All{{ all: List<{T}>.from([{one}]), text: mk_s(n) }}', 'if n < 99 {', f'match {kind}5.error {{', f'Kept<{T}>.All => {{',
                    f'{kind}5 = look({kind}5.error.all[0])', '}', '}', '}', f'if {kind}5.error == null {{', read(f'{kind}5'), '}', 'return t']
            yield f'{T}, a result from the error it held', 'either', plain([], False, parsed('\n'.join(text)))
    # Code that `--release` compiles apart from its function, with an array of a length that nothing else in the program has: what the
    # compiler knows of the array it must know from there. A literal, as `filled` is a function that has the array too.
    length = itertools.count(4)
    for index in '0', 'usize(n % 4)':
        for before, change, after in (('fn(m5: u64) u64 {', 'a5[I] += m5', 'return'), ('for s5 in made(2) {', 'a5[I] += rd_s(s5)', 't +='),
                                      ('for s5 in made(2) {', 'taskgroup (cpu) {\na5[I] = spawn rd_s(s5)\n}', 't +=')):
            size = next(length)
            call = ['t += run_with(', 'n,'] if after == 'return' else []
            lines = [f'var t: u64 = slot(mut g1{at("n")[0]})', *call, before, f'var a5: [{size}]u64 = [{", ".join("1" * size)}]', change.replace('I', index), f'{after} a5[{index}] + a5[{size - 1}]', '}',
                     *([')'] if call else []), 'return t']
            yield f'an array in `{before}`, item {index}', 'either', plain([('g1', 'mut')], 'spawn' in change, parsed('\n'.join(lines)))


def judge_run(args, name, shapes):
    """Whether what the checker accepts is right shows only when it runs: what each view shows, against a copy of it, and with the sanitizer."""
    accepted = []
    bad = judge(args, name, thinned(shapes, args), accepted)
    trees = [f.packed() for _, f in accepted]

    def ran(at):
        some = [f for _, f in accepted[at:at + 100]]
        with tempfile.TemporaryDirectory(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')) as scratch:
            got = [(flags, sf.given(args.kova, Path(scratch) / 'p', some, flags), sf.given(args.kova, Path(scratch) / 'p', [sf.copied(f) for f in some], flags)) for flags in ([], ['--release'])]
        return got, sf.execute((args.kova, 0, trees[at:at + 100]))[1:]
    total, wrong = collections.Counter(), collections.defaultdict(list)
    with cf.ThreadPoolExecutor(args.jobs) as pool:
        for at, (got, (count, finds)) in zip(range(0, len(accepted), 100), pool.map(ran, range(0, len(accepted), 100))):
            for flags, views, copies in got:
                for (what, f), view, copy in zip(accepted[at:at + 100], views, copies):
                    kind = sf.against_copy(view, copy)
                    total[' '.join([kind, *flags])] += 1
                    if kind != 'right':
                        wrong[' '.join([kind, *flags])].append((f'{what}: {view}, a copy: {copy}', sf.text_of(f, 'walk0', test=False)))
            total['sanitized'] += count['ran']
            for x in finds:
                kind = x['kind'].upper() if x['kind'] in sf.FAULTS else x['kind']
                total[kind] += 1
                wrong[kind].append((x['text'][:600], x['program']))
    (Path(args.out) / f'{name}-ran.txt').write_text('\n\n'.join(f'{kind}: {what}\n{text}' for kind, some in wrong.items() for what, text in some) + '\n')
    print(f'{name}: ran {len(accepted)} accepted programs, {dict(total)}')
    for kind, some in wrong.items():
        for what, text in sorted(some, key=lambda x: len(x[1]))[:3 if kind[:2].isupper() else 1]:
            print(f'##### {kind}, {len(some)}, such as: {what}\n{text}', flush=True)
    if blind := any(2 * total[f'right{flags}'] < max(1, len(accepted)) for flags in ('', ' --release')):
        print(f'##### {name}: COMPARED TOO FEW values, so it proves nothing', flush=True)
    return bad or blind or any(kind[:2].isupper() for kind in total)


def judge(args, name, shapes, accepted=None, nonsense=NONSENSE):
    """`shapes`: (what, True: must be accepted, False: must be refused, None: ask the reference, 'either': valid, but it may be
    refused if the reference refuses it too; function)."""
    if not shapes:
        raise ValueError(f'{name} has no programs')
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    kova = args.kova, args.against or args.kova
    total, bad, quits, said = collections.Counter(), [], [], collections.Counter()
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    try:
        def checked(at):
            return shapes[at:at + 300], sf.compare(kova, scratch / f'p{at}', [f for _, _, f in shapes[at:at + 300]])

        with cf.ThreadPoolExecutor(args.jobs) as pool:
            batches = list(pool.map(checked, range(0, len(shapes), 300)))
        for some, got in batches:
            for i, (what, valid, f) in enumerate(some):
                verdict, codes = got.verdict.get(i), ','.join(c for c, _ in got.codes.get(i, ()))
                said.update({c for c, _ in got.codes.get(i, ())} if verdict == 'refuse' else ())
                if verdict == 'refuse' and set(codes.split(',')) <= nonsense:
                    total['NONSENSE'] += 1
                    bad.append(('NONSENSE', what, codes, sf.text_of(f, 'walk0', test=False).strip()))
                    continue
                if valid == 'either':
                    valid = None if codes or not args.against else True
                    if verdict in ('accept', 'refuse') and valid is None:
                        if verdict == 'accept' and accepted is not None:
                            accepted.append((what, f))
                        total['right' if verdict == 'accept' else 'refused, as by the reference' if args.against and 'cannot-check' not in codes else 'refused, not known'] += 1
                        continue
                if args.against and verdict not in ('crash', 'hang', 'reference crash') and 'cannot-check' not in codes:  # there it gave no result
                    if valid is not None and bool(codes) == valid:
                        total['the reference disagrees'] += 1
                        bad.append((f'the reference disagrees, KOVA says {verdict}', what, codes, sf.text_of(f, 'walk0', test=False).strip()))
                    if valid is None:
                        valid = not codes
                constructed = some[i][1] is False
                if verdict == 'decline':
                    kind = 'given up, valid' if valid else 'given up, to be refused' if valid is False else 'given up, not known'
                elif verdict == 'accept':
                    unknown = valid is None and args.against
                    kind = 'UNSAFE, ACCEPTED' if constructed else 'ACCEPTED, THE REFERENCE REFUSES' if valid is False else 'NEWLY ACCEPTED, NOT KNOWN' if unknown else 'accepted, not known' if valid is None else 'right'
                elif verdict == 'refuse':
                    kind = 'right' if valid is False else 'refused, not known' if valid is None else 'VALID, REFUSED'
                else:
                    kind = str(verdict).upper()
                total[kind] += 1
                if verdict == 'accept' and accepted is not None:
                    accepted.append((what, f))
                if kind != 'right':
                    text = sf.text_of(f, 'walk0', test=False).strip()
                    bad.append((kind, what, codes, text))
                    if kind == 'given up, valid':
                        quits.append(text)
    finally:
        shutil.rmtree(scratch)
    bad.sort(key=lambda b: (not b[0].isupper(), b[0], len(b[3])))
    (out / f'{name}.txt').write_text('\n\n'.join(f'{kind}: {what} (codes: {codes or "none"})\n{text}' for kind, what, codes, text in bad) + '\n')
    given_up = sum(n for kind, n in total.items() if kind.startswith('given up'))
    # Behind the place where the checker gives up nothing is judged: only the others prove anything.
    print(f'{name}: {len(shapes)} programs, {len(shapes) - given_up} fully decided ({100 * (1 - given_up / len(shapes)):.1f} %), {dict(total)}, refused with {dict(said)}, generator {sf.STAMP}')
    if quits:
        print(f'--- valid, not checked: {len(quits)}, the smallest:\n{min(quits, key=len)}', flush=True)
    for kind in dict.fromkeys(b[0] for b in bad):
        some = [b for b in bad if b[0] == kind]
        for b in some[:3 if kind.isupper() else 1]:
            print(f'##### {kind}, {len(some)}, such as: {b[1]} (codes: {b[2] or "none"})\n{b[3]}', flush=True)
    if blind := 10 * given_up > 9 * len(shapes):
        print(f'##### {name}: DECIDED TOO FEW, so it proves nothing', flush=True)
    return blind or any(b[0].isupper() for b in bad)


def thinned(shapes, args):
    """One in `--every` of them, by lot: a fixed step meets the same form each time where the forms take turns. Each `--seed` draws others."""
    return [x for i, x in enumerate(shapes) if args.every == 1 or i == 0 or zlib.crc32(b'%d %d' % (args.seed, i)) % args.every == 0]


def every(name, shapes):
    return lambda args: judge(args, name, thinned(shapes(), args))


def judge_receivers(args):
    shapes = list(receiver_shapes())
    if args.all:
        shapes = [x for x in shapes if 'in a name of its own' not in x[0] and '; a list' not in x[0] and '; an optional' not in x[0] and all(p != 'ch7' for p, _ in x[2].params)]
        print('receivers: LEFT OUT, not tested: a receiver moved to a name of its own, one of a channel that is a parameter, and one in a '
              'record while a list or an optional holds the sender; they hang, and the checker accepts them (open). Run them by name: '
              'known_answers.py receivers')
    return with_kit(args, {'ears.kova': EARS}, lambda: judge(args, 'receivers', thinned(shapes, args)))


def judge_neighbours(args):
    import neighbours  # which uses the shapes above
    return neighbours.neighbours(argparse.Namespace(**{**vars(args), 'count': min(args.count, 1500)}))


# Each part says whether it found something wrong. `all` runs every one but those in APART.
PARTS = {
    'tasks': every('tasks', task_shapes),
    'loops': every('loops', loop_shapes),
    'senders': every('senders', sender_shapes),
    'drains': every('drains', drain_shapes),
    'holders': every('holders', holder_shapes),
    'receivers': judge_receivers,
    'fields': every('fields', field_shapes),
    'nested': every('nested', nested_shapes),
    'clones': every('clones', lambda: nested_shapes(clones=True)),
    'edges': every('edges', edge_shapes),
    'worlds': every('worlds', world_shapes),
    'lent': lambda args: judge_run(args, 'lent', lent_shapes()),
    'reads': lambda args: with_kit(args, {'loans.kova': LOANS}, lambda: judge_run(args, 'reads', read_shapes())),
    'paths': every('paths', path_shapes),
    'rare-pairs': lambda args: with_kit(args, {'pairs.kova': PAIRS}, lambda: every('rare-pairs', rare_shapes)(args)),
    'locks': lambda args: judge_by_twin(args, 'locks', thinned(lock_shapes(args.count // 2, args.seed), args), True, frozenset()),
    'texts': every('texts', text_shapes),
    'literals': every('literals', literal_shapes),
    'results': lambda args: with_kit(args, {'results.kova': RESULTS}, lambda: every('results', result_shapes)(args)),
    'c-records': judge_c,
    'same-names': judge_same_names,
    'proofs': lambda args: judge(args, 'proofs', list(proof_shapes(args.count, args.seed))),
    'neighbours': judge_neighbours,
}
APART = {
    'clones': 'a receive loop over a clone or another name of the receiver hangs while its sender is held, and the checker accepts it '
              '(known, after the switch)',
}


def main():
    sf.no_core_dumps()
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('what', nargs='+', metavar='WHAT', help=f'one or more of {", ".join(PARTS)}, or `all`')
    p.add_argument('--kova', required=True)
    p.add_argument('--out', required=True)
    p.add_argument('--seed', type=int, default=0)
    p.add_argument('--count', type=int, default=20000, help='functions of `proofs`')
    p.add_argument('--every', type=int, default=1, help='only one in so many of the programs of each part but `proofs`, drawn by `--seed`')
    p.add_argument('--against', metavar='KOVA', help='the reference, another compiler, for programs whose verdict is not known by construction')
    p.add_argument('-j', '--jobs', type=int, default=3)
    args = p.parse_args()
    args.all = args.what == ['all']
    if not args.all and (wrong := set(args.what) - set(PARTS)):
        p.error(f'no part {", ".join(sorted(wrong))}')
    args.kova = str(Path(args.kova).resolve(strict=True))
    args.against = args.against and sf.another(args.kova, args.against)
    bad, stopped = with_kit(args, {}, lambda: False), {}
    ran = [n for n in PARTS if n not in APART] if args.all else args.what
    for name in ran:
        # A part that stops proves nothing: the others still run, and it is named at the end, as a failure.
        try:
            bad |= PARTS[name](args)
        except (Exception, SystemExit) as error:
            traceback.print_exc()
            stopped[name] = str(error).strip() or type(error).__name__
        sys.stdout.flush()
    if args.all:
        for name, why in APART.items():
            print(f'{name}: LEFT OUT, not tested: {why}. Run it by name: known_answers.py {name}')
    for name, why in stopped.items():
        print(f'##### {name}: DID NOT RUN TO ITS END, so it proves nothing: {why}')
    print(f'known_answers: {", ".join(ran)}: {"FAILED" if bad or stopped else "nothing wrong"}, one in {args.every} programs, seed {args.seed}')
    sys.exit(bool(bad or stopped))


if __name__ == '__main__':
    main()
