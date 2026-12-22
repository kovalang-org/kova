#!/usr/bin/env python3
"""Temporaries in one statement: who owns each, when it ends, and the order of the calls. `kova check` can't show a fault here: the
checker accepts the body and writes wrong facts for the build. So each program is built and run under `--sanitize`.

    temporaries.py order --kova KOVA --out DIR [--every N] [-j N]    a place whose index or receiver holds calls, against a value that holds calls
    temporaries.py task --kova KOVA --out DIR [--every N] [-j N]     the same with a task's result as the value
    temporaries.py run --kova KOVA --out DIR [--every N] [-j N]      a run or an item given a value that takes away or changes what the place reads
    temporaries.py out --kova KOVA --out DIR [--every N] [-j N]      a way out at each position of a statement, also with a task; each program runs
                                                                     once without taking it and once taking it

A test fails if the program leaks, frees twice or gives another result than with the reference, another
compiler that `--against` names. The result holds the order of all
calls and all that the program left behind. In DIR: temporaries.txt, each find with the smallest program first."""
import argparse
import collections
import concurrent.futures as cf
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import state_fuzz

KIT = '''import std
import std::mem

pub struct Duo {
    pub n: u64,
    pub name: String,
}

pub struct Tag {
    pub name: String,
    pub n: u64,
}

pub struct Bag {
    pub at: usize,
    pub items: List<String>,
}

pub enum Fail implements std::Error {
    Bad,
}

/// Every call leaves its number here.
pub type Log = std::Mutex<List<u64>>

pub fn hit(g: Log, k: u64) {
    lock mut g {
        g->push(k)
    }
}

pub fn sum(x: String) u64 {
    var t: u64 = 0
    for b in x.bytes() {
        t = (t * 31 + u64(b)) % 1000003
    }
    return t
}

pub fn left(g: Log) u64 {
    var t: u64 = 7
    lock g {
        for k in g {
            t = (t * 31 + k) % 1000003
        }
    }
    return t
}

pub fn mk(g: Log, k: u64) String {
    hit(g, k)
    return "a text that is long enough for the heap ${k}"
}

pub fn mq(g: Log, k: u64) ?String {
    hit(g, k + 100)
    if k % 2 == 0 {
        return null
    }
    return "an optional text that is long enough ${k}"
}

pub fn mt(g: Log, k: u64) String!Fail {
    hit(g, k + 200)
    if k > 90 {
        return Fail.Bad
    }
    return "a text that might have been an error ${k}"
}

pub fn md(g: Log, k: u64) Duo {
    return Duo{ n: k, name: mk(g, k + 300) }
}

pub fn ml(g: Log, k: u64) List<String> {
    return List<String>.from([mk(g, k + 400), mk(g, k + 401)])
}

pub fn mb(g: Log, k: u64) Bag {
    return Bag{ at: usize(k % 2), items: ml(g, k + 500) }
}

// Lends, takes, gives a view, gives back.
pub fn at(g: Log, x: String) usize {
    hit(g, 1000 + sum(x))
    return x.len() % 2
}

pub fn at_own(g: Log, x: own String) usize {
    hit(g, 2000 + sum(x))
    let kept = List<String>.from([own x])
    return kept[0].len() % 2
}

pub fn at_two(g: Log, x: String, y: String) usize {
    hit(g, 3000 + sum(x) + sum(y))
    return (x.len() + y.len()) % 2
}

pub fn at_num(g: Log, a: usize, x: String) usize {
    hit(g, 4000 + sum(x))
    return (a + x.len()) % 2
}

pub fn at_try(g: Log, x: String) usize!Fail {
    hit(g, 5000 + sum(x))
    return x.len() % 2
}

pub fn (x: Bag).next(g: Log) usize {
    hit(g, 6000)
    return (x.at + x.items.len()) % 2
}

pub fn part(g: Log, x: String) String in x {
    hit(g, 7000)
    return x
}

pub fn back(g: Log, x: own String) String {
    hit(g, 8000)
    return x
}

pub fn num(g: Log, x: String) u64 {
    hit(g, 9000)
    return sum(x)
}

pub fn num_own(g: Log, x: own String) u64 {
    hit(g, 10000)
    let kept = List<String>.from([own x])
    return sum(kept[0])
}

pub fn num_try(g: Log, x: own String) u64!Fail {
    hit(g, 11000)
    let kept = List<String>.from([own x])
    return sum(kept[0])
}

pub fn both(g: Log, x: own String, y: String) String {
    hit(g, 12000)
    x->append(y)
    return x
}

pub fn put(g: Log, x: mut String, y: own String) u64 {
    hit(g, 13000)
    x.* = own y
    return 1
}

pub fn add(g: Log, x: mut u64, y: u64) u64 {
    hit(g, 14000)
    x.* += y % 1000
    return 2
}

// `out`: this call fails.
pub fn chk(g: Log, x: String, out: bool) usize!Fail {
    hit(g, 16000)
    if out {
        return Fail.Bad
    }
    return x.len() % 2
}

pub fn chk_own(g: Log, x: own String, out: bool) usize!Fail {
    hit(g, 17000)
    let kept = List<String>.from([own x])
    if out {
        return Fail.Bad
    }
    return kept[0].len() % 2
}

// Without an argument: the checker decides more of these. One always fails, one never.
pub fn fails() usize!Fail {
    return try if_long(true)
}

pub fn works() usize!Fail {
    return try if_long(false)
}

fn if_long(out: bool) usize!Fail {
    if out {
        return Fail.Bad
    }
    return 1
}

pub fn fails_text() String!Fail {
    return try tf(5, true)
}

pub fn works_text() String!Fail {
    return try tf(5, false)
}

pub fn quit(out: bool) usize!Fail {
    if out {
        return Fail.Bad
    }
    return 1
}

pub fn txt(g: Log, x: own String, out: bool) String!Fail {
    hit(g, 18000)
    if out {
        return Fail.Bad
    }
    return x
}

pub fn lst(g: Log, out: bool) List<String>!Fail {
    hit(g, 19000)
    if out {
        return Fail.Bad
    }
    return ml(g, 60)
}

pub fn three(g: Log, x: own String, n: usize, y: String) u64 {
    hit(g, 20000)
    let kept = List<String>.from([own x])
    return sum(kept[0]) + sum(y) + u64(n)
}

pub fn (x: Bag).asks(g: Log, n: usize, y: own String) u64 {
    hit(g, 21000)
    let kept = List<String>.from([own y])
    return sum(kept[0]) + sum(x.items[0]) + u64(n)
}

// For tasks: they leave no number, as their order isn't fixed.
pub fn tx(k: u64) String {
    return "a text of a task that is long enough ${k}"
}

pub fn idle(x: String) {
    if sum(x) == 1 {
        panic("idle")
    }
}

pub fn tn(x: String) u64 {
    return sum(x)
}

pub fn tn_own(x: own String, n: usize, y: String) u64 {
    let kept = List<String>.from([own x])
    return sum(kept[0]) + sum(y) + u64(n)
}

pub fn tx_own(x: own String) String {
    x->append(" and the task")
    return x
}

pub fn tx_lent(x: String) String {
    return "${x} and the task"
}

pub fn tl(k: u64) List<String> {
    return List<String>.from([tx(k), tx(k + 1)])
}

pub fn tput(x: mut String, y: own String) {
    x.* = own y
}

pub fn tf(k: u64, out: bool) String!Fail {
    if out {
        return Fail.Bad
    }
    return tx(k)
}

pub struct Run {
    pub at: usize,
    pub keys: List<usize>,
    pub data: List<u64>,
}

pub fn keys() List<usize> {
    return List<usize>.from([1, 0])
}

pub fn row(k: u64) List<u64> {
    return List<u64>.from([k, k + 1, k + 2])
}

pub fn rows() List<List<u64>> {
    return List<List<u64>>.from([row(3), row(6)])
}

pub fn run() Run {
    return Run{ at: 1, keys: keys(), data: row(9) }
}

pub fn key(ks: List<usize>) usize {
    return ks[1]
}

pub fn row_of(xs: mut List<List<u64>>, k: usize) mut List<u64> in xs {
    return xs[k]
}

/// Takes it, so it is gone when the call returns.
pub fn eat<T>(x: own T) [2]u64 {
    let kept = List<T>.from([own x])
    return [u64(kept.len()), 5]
}

/// The same, given as a list.
pub fn eat_l<T>(x: own T) List<u64> {
    let kept = List<T>.from([own x])
    return List<u64>.from([u64(kept.len()), 5])
}

/// The old value is gone when the call returns.
pub fn new<T>(x: mut T, y: own T) [2]u64 {
    x.* = own y
    return [6, 5]
}

pub fn grow_keys(ks: mut List<usize>) [2]u64 {
    for _ in 0..<40 {
        ks->push(1)
    }
    return [8, 5]
}

pub fn grow_rows(xs: mut List<List<u64>>) [2]u64 {
    for _ in 0..<40 {
        xs->push(row(2))
    }
    return [8, 5]
}

pub fn grow(xs: mut List<u64>) [2]u64 {
    for _ in 0..<400 {
        xs->push(2)
    }
    return [8, 5]
}

pub fn first(x: [2]u64) u64 {
    return x[0]
}

pub fn place(g: Log, xs: mut List<String>, k: usize) mut String in xs {
    hit(g, 15000)
    return xs[k]
}
'''

INDEX = {
    'number': '1', 'name': 'i', 'lent': 'at(g, mk(g, 1))', 'owned': 'at_own(g, mk(g, 1))', 'two lent': 'at_two(g, mk(g, 1), mk(g, 2))',
    'number and lent': 'at_num(g, i, mk(g, 1))', 'nested lent': 'at_num(g, at(g, mk(g, 1)), mk(g, 2))', 'nested owned': 'at_num(g, at_own(g, mk(g, 1)), mk(g, 2))',
    'method of a fresh record': 'mb(g, 1).next(g)', 'length': 'mk(g, 1).len() % 2', 'item of a fresh list': 'ml(g, 1)[at(g, mk(g, 2))].len() % 2',
    'optional or fresh': 'at(g, mq(g, 2) ?? mk(g, 3))', 'optional': 'at(g, mq(g, 1) ?? "none")', 'try inside': 'at(g, try mt(g, 1))', 'try outside': 'try at_try(g, mk(g, 1))',
    'view': 'at(g, part(g, mk(g, 1)))', 'given back': 'at(g, back(g, mk(g, 1)))', 'joined': 'at(g, "${mk(g, 1)} and ${i}")', 'field': 'at(g, md(g, 1).name)',
    'item by a call': 'at(g, zs[at(g, mk(g, 1))])', 'sum': '(at(g, mk(g, 1)) + at_own(g, mk(g, 2))) % 2',
}
NUMBER = {
    'plain': '5', 'lent': 'num(g, mk(g, 11))', 'owned': 'num_own(g, mk(g, 11))', 'try': 'try num_try(g, mk(g, 11))', 'try inside': 'num_own(g, try mt(g, 11))',
    'optional owned': 'num_own(g, mq(g, 12) ?? mk(g, 13))', 'view': 'num(g, part(g, mk(g, 11)))', 'nested': 'num_own(g, both(g, mk(g, 11), mk(g, 12)))',
    'sum': 'num(g, mk(g, 11)) + num_own(g, mk(g, 12))', 'changes a local': 'put(g, mut s, mk(g, 11))', 'field': 'md(g, 11).n', 'moves a local': 'num_own(g, own o)',
}
TEXT = {
    'fresh': 'mk(g, 11)', 'clone': 's.clone()', 'given back': 'back(g, mk(g, 11))', 'moved': 'own o', 'optional': 'mq(g, 12) ?? mk(g, 13)', 'joined': '"${mk(g, 11)} and ${s}"',
    'try': 'try mt(g, 11)', 'two': 'both(g, mk(g, 11), mk(g, 12))', 'clone of a view': 'part(g, mk(g, 11)).clone()', 'taken out': 'mem::replace(mut s, mk(g, 11))',
    'clone of an item': 'zs[at(g, mk(g, 11))].clone()', 'clone of a field': 'md(g, 11).name.clone()',
}
# Statement with I for the index and V for the value; the kinds of value; whether it may stand in a loop is up to the checker.
PLACES = {
    'number =': ('xs[I] = V', NUMBER), 'number +=': ('xs[I] += V', NUMBER), 'number field =': ('ds[I].n = V', NUMBER), 'number field +=': ('ds[I].n += V', NUMBER),
    'number lent': ('t += add(g, mut xs[I], V)', NUMBER), 'text =': ('ys[I] = V', TEXT), 'text field =': ('ds[I].name = V', TEXT), 'text in a field =': ('b.items[I] = V', TEXT),
    'optional =': ('os[I] = V', TEXT), 'record =': ('ds[I] = Duo{ n: 4, name: V }', TEXT), 'text lent': ('t += put(g, mut ys[I], V)', TEXT),
    'text field lent': ('t += put(g, mut ds[I].name, V)', TEXT), 'text replaced': ('t += num(g, mem::replace(mut ys[I], V))', TEXT), 'text let': ('let w = mem::replace(mut ys[I], V)\nt += num(g, w)', TEXT),
    'given place': ('place(g, mut ys, I).* = V', TEXT), 'list of lists': ('ls[at(g, mk(g, 21))][I] = V', TEXT), 'read beside': ('t += num(g, both(g, V, ys[I]))', TEXT),
    'append': ('ys[I]->append(V)', TEXT), 'push': ('ls[I]->push(V)', TEXT),
}
ROUND = {
    'straight': '{S}', 'in a loop': 'for _ in 0..<2 {{\n{S}\n}}', 'on a path': 'if i == 0 {{\n{S}\n}} else {{\nt += 3\n}}',
}
MADE = {
    'xs': ('List<u64>.from([1, 2])', '    for x in xs {\n        t = (t * 31 + x) % 1000003\n    }'),
    'ys': ('List<String>.from([mk(g, 31), mk(g, 32)])', '    for y in ys {\n        t = (t * 31 + sum(y)) % 1000003\n    }'),
    'zs': ('List<String>.from([mk(g, 33), mk(g, 34)])', '    t += sum(zs[0])'),
    'ds': ('List<Duo>.from([md(g, 35), md(g, 36)])', '    for d in ds {\n        t = (t * 31 + d.n % 1000 + sum(d.name)) % 1000003\n    }'),
    'os': ('List<?String>.from([mq(g, 37), mq(g, 38)])', '    for q in os {\n        t = (t * 31 + sum(q ?? "none")) % 1000003\n    }'),
    'ls': ('List<List<String>>.from([ml(g, 39), ml(g, 41)])', '    for l in ls {\n        for y in l {\n            t = (t * 31 + sum(y)) % 1000003\n        }\n    }'),
    'b': ('mb(g, 43)', '    for y in b.items {\n        t = (t * 31 + sum(y)) % 1000003\n    }'),
    's': ('mk(g, 44)', '    t += sum(s)'),
    'o': ('mk(g, 45)', ''),
}


# The value is the result of a task.
TASK_NUMBER = {'lent': 'spawn tn(mk(g, 11))', 'lent local': 'spawn tn(s)', 'owned': 'spawn tn_own(mk(g, 11), 1, s)', 'owned and lent': 'spawn tn_own(mk(g, 11), 1, mk(g, 12))', 'moves a local': 'spawn tn_own(own o, 1, s)'}
TASK_TEXT = {'number': 'spawn tx(3)', 'owned': 'spawn tx_own(mk(g, 11))', 'moves a local': 'spawn tx_own(own o)', 'lent': 'spawn tx_lent(mk(g, 11))', 'owned joined': 'spawn tx_own("${mk(g, 11)} and ${s}")'}
TASK_PLACES = {
    'number =': ('xs[I] = V', TASK_NUMBER), 'number +=': ('xs[I] += V', TASK_NUMBER), 'number field =': ('ds[I].n = V', TASK_NUMBER), 'number field +=': ('ds[I].n += V', TASK_NUMBER),
    'text =': ('ys[I] = V', TASK_TEXT), 'text field =': ('ds[I].name = V', TASK_TEXT), 'text in a field =': ('b.items[I] = V', TASK_TEXT), 'optional =': ('os[I] = V', TASK_TEXT),
    'list of lists': ('ls[at(g, mk(g, 21))][I] = V', TASK_TEXT), 'list of lists, number': ('ls[1][I] = V', TASK_TEXT),
}
GROUP = 'taskgroup (cpu) {\nspawn idle(zs[0])\n{S}\n}'
TASK_ROUND = {'in a group': GROUP, 'in a group in a loop': 'for _ in 0..<2 {\n' + GROUP + '\n}', 'on a path in a group': GROUP.replace('{S}', 'if i == 0 {\n{S}\n}')}


def whole(text):
    """A body: the names `text` uses, `text`, and what it left in them."""
    used = [n for n in MADE if re.search(rf'\b{n}\b', text)]
    changed = lambda n: re.search(rf'\bmut {n}\b|(?m:^\s*{n}\b(?!->len))', text)
    after = [MADE[n][1] for n in used if MADE[n][1]] if not re.search(r'(?m)^return num_own', text) else []
    return '\n'.join([f'    {"var" if changed(n) else "let"} {n} = {MADE[n][0]}' for n in used] + ['    ' + l for l in text.split('\n')] + after)


def shapes():
    """(what, body)"""
    for where, (statement, values) in PLACES.items():
        for index, i in INDEX.items():
            for value, v in values.items():
                for around, frame in ROUND.items():
                    text = frame.format(S=re.sub(r'\b[IV]\b', lambda m: i if m[0] == 'I' else v, statement))
                    yield f'{where} | index: {index} | value: {value} | {around}', whole(text)


def task_shapes():
    """The same with a task's result as the value."""
    for where, (statement, values) in TASK_PLACES.items():
        for index, i in INDEX.items():
            for value, v in values.items():
                for around, frame in TASK_ROUND.items():
                    text = frame.replace('{S}', re.sub(r'\b[IV]\b', lambda m: i if m[0] == 'I' else v, statement))
                    yield f'task: {where} | index: {index} | value: {value} | {around}', whole(text)


# A way out in the middle of a statement: only `try` can leave there. `@` is whether it is taken. A number, and a text.
OUT_NUMBER = {
    'no argument, taken': 'try fails()', 'no argument, not taken': 'try works()', 'no log': 'try quit(@)', 'try': 'try chk(g, "k", @)', 'fresh lent': 'try chk(g, mk(g, 51), @)', 'fresh owned': 'try chk_own(g, mk(g, 51), @)', 'under a call': 'at(g, try txt(g, mk(g, 51), @))',
    'second of two': 'at_two(g, mk(g, 51), try txt(g, mk(g, 52), @))', 'item of a list': '(try lst(g, @))[at(g, mk(g, 51))].len() % 2',
}
OUT_TEXT = {
    'no argument, taken': 'try fails_text()', 'no argument, not taken': 'try works_text()',
    'try': 'try txt(g, "k".clone(), @)', 'fresh owned': 'try txt(g, mk(g, 51), @)', 'after ??': 'mq(g, 52) ?? try txt(g, mk(g, 51), @)', 'under a call': 'back(g, try txt(g, mk(g, 51), @))',
    'second of two': 'both(g, mk(g, 51), try txt(g, mk(g, 52), @))', 'joined': '"${mk(g, 51)} and ${try txt(g, mk(g, 52), @)}"',
}
# X: a number with the way out in it; Y: a text.
OUT_IN = [
    'xs[X] = num_own(g, mk(g, 11))', 'xs[X] = 5', 'ys[X] = mk(g, 11)', 'ys[X] = own o', 'ys[X] = "${mk(g, 11)} and ${s}"', 'ds[X].name = mk(g, 11)', 'ds[X].n = num_own(g, mk(g, 11))',
    'os[X] = mq(g, 11)', 'os[X] = mk(g, 11)', 'ds[X] = Duo{ n: 4, name: mk(g, 11) }', 'b.items[X] = mk(g, 11)', 'ls[X][at(g, mk(g, 2))] = mk(g, 11)', 'ls[at(g, mk(g, 2))][X] = mk(g, 11)',
    'ls[X] = ml(g, 11)', 'xs[X] += num_own(g, mk(g, 11))', 'ds[X].n += num(g, mk(g, 11))', 't += put(g, mut ys[X], mk(g, 11))', 't += put(g, mut ds[X].name, own o)', 'ys[X]->append(mk(g, 11))',
    'ls[X]->push(mk(g, 11))', 'place(g, mut ys, X).* = mk(g, 11)', 't += num(g, mem::replace(mut ys[X], mk(g, 11)))', 'mem::swap(mut ys[X], mut s)', 't += num(g, both(g, mk(g, 11), zs[X]))',
    't += three(g, mk(g, 11), X, mk(g, 12))', 't += three(g, own o, X, s)', 't += mb(g, 11).asks(g, X, mk(g, 12))', 't += num(g, mk(g, 11)) + u64(X) + num_own(g, mk(g, 12))',
    'let d = Duo{ n: u64(X), name: mk(g, 11) }\nt += d.n + sum(d.name)', 'let d = Tag{ name: mk(g, 11), n: u64(X) }\nt += d.n + sum(d.name)', 'if num(g, mk(g, 11)) > u64(X) {\nt += 1\n}',
    'if mk(g, 11).len() > 3 && X == 1 {\nt += 1\n}', 'for y in ml(g, 11 + u64(X)) {\nt += sum(y)\n}', 'match X {\n1 => {\nt += num(g, mk(g, 11))\n}\n_ => {}\n}', 'return num_own(g, mk(g, 11)) + u64(X)',
    'ys[at(g, mk(g, 11))] = Y', 'ys[i] = Y', 's = Y', 'os[at(g, mk(g, 11))] = Y', 'ds[at(g, mk(g, 11))].name = Y', 'ds[i] = Duo{ n: num(g, mk(g, 11)), name: Y }', 'b.items[at(g, mk(g, 11))] = Y',
    'xs[at(g, mk(g, 11))] = num_own(g, Y)', 'xs[at(g, mk(g, 11))] += num_own(g, Y)', 't += put(g, mut ys[at(g, mk(g, 11))], Y)', 't += put(g, mut s, Y)', 'ys[at(g, mk(g, 11))]->append(Y)', 'ys->push(Y)',
    'ls[at(g, mk(g, 11))]->push(Y)', 't += num(g, both(g, Y, mk(g, 11)))', 't += num(g, both(g, mk(g, 11), Y))', 't += three(g, mk(g, 11), i, Y)', 't += three(g, Y, i, mk(g, 11))', 't += mb(g, 11).asks(g, i, Y)',
    'let w = Y\nt += sum(w)', 'let w = "${mk(g, 11)} and ${Y}"\nt += sum(w)', 'let l = List<String>.from([mk(g, 11), Y, mk(g, 12)])\nt += sum(l[1])', 'let w = mem::replace(mut ys[at(g, mk(g, 11))], Y)\nt += sum(w)',
    't += num(g, mem::replace(mut s, Y))', 'let d = Duo{ n: num(g, mk(g, 11)), name: Y }\nt += sum(d.name)', 'let w = mq(g, 12) ?? (Y)\nt += sum(w)',
]
# The same in a statement with a task, in a group that already runs one.
OUT_IN_GROUP = [
    'ys[X] = spawn tx(3)', 'ds[X].name = spawn tx(3)', 'ds[X].n = spawn tn(s)', 'b.items[X] = spawn tx(3)', 'ls[X] = spawn tl(3)', 'ls[X][i] = spawn tx(3)', 'ls[i][X] = spawn tx(3)', 'os[X] = spawn tx(3)', 'xs[X] = spawn tn(s)',
    'xs[X] += spawn tn(s)', 'ds[X].n += spawn tn(s)', 'ys[X] = spawn tx_own(mk(g, 11))', 'ys[X] = spawn tx_own(own o)', 't += spawn tn_own(mk(g, 11), X, s)', 't += spawn tn_own(own o, X, s)', 't += spawn tn(zs[X])',
    'spawn tput(mut ys[X], mk(g, 11))', 'spawn tput(mut ds[X].name, mk(g, 11))', 'spawn tput(mut ls[X][i], own o)', 'ys[X] = try spawn tf(3, false)', 'ls[X]->push(mk(g, 11))',
    'ys[i] = spawn tx_own(Y)', 'ys[at(g, mk(g, 11))] = spawn tx_own(Y)', 't += spawn tn_own(Y, i, s)', 'spawn tput(mut ys[i], Y)', 'spawn tput(mut ys[at(g, mk(g, 11))], Y)', 'ys[i] = Y', 'let w = Y\nt += sum(w)',
    'ys[i] = try spawn tf(3, @)', 'ys[at(g, mk(g, 11))] = try spawn tf(3, @)', 'ds[i].name = try spawn tf(3, @)', 's = try spawn tf(3, @)', 'os[i] = try spawn tf(3, @)',
]
# Statements that leave, while something fresh is alive. LEAVE is `return t`, `break` or `continue`.
OUT_BY = [
    'let q = mq(g, 11 + u64(@))\nif q == null {\nLEAVE\n}\nt += sum(q)', 'match mq(g, 11 + u64(@)) {\nnull => {\nLEAVE\n}\n"a" => {}\n_ => {\nt += num(g, mk(g, 12))\n}\n}',
    'let r = txt(g, mk(g, 11), @)\nif r.error != null {\nLEAVE\n}\nt += sum(r)', 'match at(g, mk(g, 11)) + usize(@) {\n1 => {\nlet w = mk(g, 12)\nys[i] = own w\nLEAVE\n}\n_ => {\nt += num(g, mk(g, 13))\n}\n}',
    'let w = mk(g, 11)\nif @ {\nt += num(g, w)\nLEAVE\n}\nys[at(g, w)] = own w', 'for y in ml(g, 11) {\nif @ {\nt += sum(y)\nLEAVE\n}\nt += num(g, mk(g, 12))\n}',
    'let w: String\nif @ {\nLEAVE\n} else {\nw = mk(g, 11)\n}\nys[at(g, mk(g, 12))] = own w', 'ys[i] = own o\nif @ {\nLEAVE\n}\no = mk(g, 11)\nt += sum(o)',
]


def outs():
    """(what, body). The way out is taken in the second of the two runs; in a loop in its second pass."""
    rounds = {'straight': ('{S}', '(i == 1)'), 'in a loop': ('for p in 0..<2 {\n{S}\n}', '(i == 1 && p == 1)'), 'on a path': ('if zs.len() > 1 {\n{S}\n}', '(i == 1)')}
    grouped = {'in a group': (GROUP, '(i == 1)'), 'in a loop in a group': (GROUP.replace('{S}', 'for p in 0..<2 {\n{S}\n}'), '(i == 1 && p == 1)'), 'in a group in a loop': ('for p in 0..<2 {\n' + GROUP + '\n}', '(i == 1 && p == 1)')}
    for statements, frames in ((OUT_IN, rounds), (OUT_IN_GROUP, grouped)):
        for statement in statements:
            hole = next((h for h in 'XY' if re.search(rf'\b{h}\b', statement)), None)
            for kind, form in ({'X': OUT_NUMBER, 'Y': OUT_TEXT}[hole] if hole else {'the task': ''}).items():
                for around, (frame, taken) in frames.items():
                    text = frame.replace('{S}', re.sub(rf'\b{hole}\b', lambda _: form, statement) if hole else statement)
                    yield f'out: {" / ".join(statement.splitlines())} | {kind} | {around}', whole(text.replace('@', taken))
    for statement in OUT_BY:
        for leave in ('return t', 'break', 'continue'):
            for around, (frame, taken) in (rounds | {'in a group in a loop': grouped['in a group in a loop']}).items():
                if leave != 'return t' and 'loop' not in around:
                    continue
                yield f'out: {" / ".join(statement.splitlines())} | {leave} | {around}', whole(frame.replace('{S}', statement).replace('LEAVE', leave).replace('@', taken))


# A place that reads `ks`, `ms` or `r`, for two numbers, and a value that gives one of them away, changes or replaces it. The value is
# evaluated first and the place after it, so what the place reads may be gone. Both checkers can be wrong here: only a run shows it.
RUNS = {
    'ms[ks[1]][0..<2]': 'ms ks', 'ms[ks[1]][1..]': 'ms ks', 'ms[1][ks[1]..<ks[1] + 2]': 'ms ks', 'ms[1][ks[0]..]': 'ms ks', 'ms[key(ks)][1..]': 'ms ks', 'ms[1][key(ks)..<2]': 'ms ks', 'ms[ks.len() - 1][1..]': 'ms ks',
    'xs[ks[1]..<2]': 'ks', 'xs[..]': '', 'fx[ks[0]..]': 'ks', 'fx[..<ks[0] + 1]': 'ks', 'r.data[r.at..]': 'r', 'r.data[r.keys[0]..]': 'r', 'r.data[r.keys[1]..<r.keys[0] + 1]': 'r', 'row_of(mut ms, ks[1])[1..]': 'ms ks',
    'rs[ks[1]].data[rs[0].keys[0]..]': 'rs ks', 'ms[r.at][1..]': 'ms r', 'ms[r.keys[1]][r.at..]': 'ms r', 'b[1][ks[1]..<2]': 'b ks',
}
ITEMS = {'ms[ks[1]][0]': 'ms ks', 'ms[1][ks[1]]': 'ms ks', 'xs[ks[1]]': 'ks', 'ms[key(ks)][key(ks)]': 'ms ks', 'r.data[r.at]': 'r', 'r.data[r.keys[1]]': 'r', 'r.at': 'r', 'row_of(mut ms, ks[1])[1]': 'ms ks', 'ms[r.keys[1]][r.at]': 'ms r'}
RUN_MADE = {'ks': 'keys()', 'ms': 'rows()', 'r': 'run()', 'xs': 'List<u64>.from([1, 2])', 'fx': '', 'rs': 'List<Run>.from([run(), run()])', 'b': '', 'q': 'row(4)'}
RUN_VALUES = {
    'ks': ['eat(own ks)', 'eat_l(own ks)', 'new(mut ks, keys())', 'grow_keys(mut ks)', '[u64(mem::replace(mut ks, keys()).len()), 7]'],
    'ms': ['eat(own ms)', 'eat_l(own ms)', 'new(mut ms, rows())', 'grow_rows(mut ms)', 'new(mut ms[0], row(5))', 'grow(mut ms[1])', 'eat(mem::replace(mut ms, rows()))', 'ms[0][1..]', 'ms[1][1..]', 'ms[0][0..<2]'],
    'r': ['eat(own r)', 'eat_l(own r)', 'new(mut r, run())', 'new(mut r.keys, keys())', 'grow(mut r.data)', 'grow_keys(mut r.keys)', 'eat(own r.keys)', 'eat(own r.data)', 'r.data[0..<2]', 'eat(mem::replace(mut r.data, row(1)))'],
    'rs': ['eat(own rs)', 'new(mut rs, List<Run>.from([run(), run()]))', 'new(mut rs[0], run())', 'grow(mut rs[0].data)'],
    'b': ['eat(own b)', 'new(mut b[1], row(2))', 'grow(mut b[1])'],
    '': ['[4, 5]', 'q[0..<2]', 'eat(own q)', 'eat_l(own q)', 'q'],
}


def runs():
    """(what, body)"""
    for places, sign in ((RUNS, '='), (ITEMS, '='), (ITEMS, '+=')):
        for place, reads in places.items():
            for name in [*reads.split(), '']:
                for value in RUN_VALUES[name]:
                    v = value
                    if places is ITEMS:
                        if not re.match(r'eat\(|new\(|grow', v):
                            continue
                        v = ('usize(first(' + v + '))') if place == 'r.at' else f'first({v})'
                    elif v == 'q':
                        v = 'q[1..]'
                    text = f'{place} {sign} {v}'
                    used = [n for n in RUN_MADE if re.search(rf'(?<![.\w]){n}\b', text)]
                    gone = lambda n: re.search(rf'\bown {n}\b', text)
                    writes = lambda n: gone(n) and re.match(rf'{n}\b', text) or re.search(rf'\bmut {n}\b', text) or re.match(rf'{n}\b', text)
                    made = {**RUN_MADE, 'fx': '[1, 2, 3]', 'b': '[row(3), row(6)]'}
                    typed = {'fx': ': [3]u64', 'b': ': [2]List<u64>'}
                    head = [f'    {"var" if writes(n) else "let"} {n}{typed.get(n, "")} = {made[n]}' for n in used]
                    # What is left is read again, so a write to a wrong place shows too.
                    look = {'ks': 'for k in ks {\nt = (t * 31 + u64(k)) % 1000003\n}', 'xs': 'for x in xs {\nt = (t * 31 + x) % 1000003\n}', 'fx': 'for x in fx {\nt = (t * 31 + x) % 1000003\n}',
                            'ms': 'for m in ms {\nfor x in m {\nt = (t * 31 + x) % 1000003\n}\n}', 'b': 'for m in b {\nfor x in m {\nt = (t * 31 + x) % 1000003\n}\n}',
                            'r': 'for x in r.data {\nt = (t * 31 + x) % 1000003\n}\nt += u64(r.at)', 'rs': 'for y in rs {\nfor x in y.data {\nt = (t * 31 + x) % 1000003\n}\n}', 'q': ''}
                    after = [] if re.search(r'\bown r\.', text) else [look[n] for n in used if look[n] and not gone(n)]
                    for around, frame in {'straight': '{S}', 'on a path': 'if i == 0 {\n{S}\n}'}.items():
                        yield f'run: {text} | {around}', '\n'.join([*head, frame.replace('{S}', text), *after])


def program(number, body):
    fails = 'try ' in body
    end = '' if body.split('\n')[-1].strip().startswith('return ') else '\n    return t'
    return f'pub fn w{number}(g: Log, i: usize{", cpu: std::Cpu" if "(cpu)" in body else ""}) u64{"!Fail" if fails else ""} {{\n    var t: u64 = u64(i)\n{body}{end}\n}}\n'


def test(number, body, wanted='got'):
    """`wanted`: a test of what both calls gave. Without one it ends in a panic that says it."""
    tasks = '(cpu)' in body
    call = f'w{number}(g, i{", cpu" if tasks else ""})'
    lines = [f'test "w{number}"{" (io: std::Io)" if tasks else ""} {{', *(['    let cpu = io.cpu()'] if tasks else []), '    var got: u64 = 0', '    for i in 0..<usize(2) {', '        let g = Log.new(List<u64>.new())']
    if 'try ' in body:
        lines += [f'        let r = {call}', '        if r.error == null {', '            got = got * 1000003 + r', '        }']
    else:
        lines += [f'        got = got * 1000003 + {call}']
    lines += ['        got = got % 1000000007 * 1000003 + left(g)', '    }']
    return '\n'.join(lines + [f'    panic("got ${{got}}")' if wanted == 'got' else f'    testing::expect(got {wanted})', '}']) + '\n'


HEAD = 'import std\nimport std::mem\nimport std::testing\n\n'
LINE = re.compile(r'(?:\./)?src/m\.test\.kova:(\d+):\d+: (warning|error)\[([\w-]+)\]')


class Package:
    def __init__(self, folder):
        self.folder = folder
        (folder / 'src').mkdir(parents=True)
        (folder / 'kova.toml').write_text('name = "state"\nversion = "0.1.0"\n')
        (folder / 'src/lib.kova').write_text(KIT)

    def run(self, kova, command, some, wanted=None, timeout=300):
        """The output for these (number, body), and the codes of the errors in each."""
        self.owner, text = {}, HEAD
        for number, body in some:
            piece = program(number, body) + '\n' + test(number, body, 'got' if wanted is None else '!= 1' if wanted[number] is None else f'== {wanted[number]}') + '\n'
            text += piece
        (self.folder / 'src/m.test.kova').write_text(text)
        env = dict(os.environ, KOVA_CACHE='0', LC_ALL='C', TMPDIR=str(self.folder))
        if sys.platform != 'darwin':
            env['ASAN_OPTIONS'] = 'detect_leaks=1'
        try:
            ran = subprocess.run([kova, *command, *(['--no-cache'] if command[0] == 'test' else []), '.'], cwd=self.folder, env=env, stdout=-1, stderr=-1, timeout=timeout, text=True, errors='replace')
            out, status = ran.stdout + ran.stderr, ran.returncode
        except subprocess.TimeoutExpired:
            return 'timeout', {}, None
        # The compiler formats the file, so lines are looked up in what it is now.
        own, now = {}, None
        for at, line in enumerate((self.folder / 'src/m.test.kova').read_text().split('\n'), 1):
            if (m := re.match(r'(?:pub fn w|test "w)(\d+)', line)):
                now = int(m[1])
            own[at] = now
        codes = collections.defaultdict(list)
        for block in re.split(r'\n(?=\S+:\d+:\d+: )', out):
            if (m := LINE.search(block)) and (m[2] == 'error' or 'so this error is a warning until' in block):
                codes[own.get(int(m[1]))].append((m[3], block))
        return out, codes, status


FAULT = re.compile(r'Sanitizer|runtime error: |heap check:|signal|double free|freed')
INTERNAL = re.compile(r'BadFacts|panic: |error: internal|error: .*(?:facts|internal)')


def batch(job):
    kova, some, reference = job
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    result = {}  # number -> (kind, detail)
    try:
        p = Package(scratch / 'p')
        bodies = dict(some)

        def split(numbers, act):
            """`act` for all, and for halves where the compiler says nothing usable."""
            todo = [numbers]
            while todo:
                part = todo.pop()
                if part and not act(part):
                    if len(part) == 1:
                        continue
                    todo += [part[len(part) // 2:], part[:len(part) // 2]]

        def pack(numbers):
            return [(n, bodies[n]) for n in numbers]
        valid, wanted = list(bodies), {}
        if reference:
            for _ in range(3):
                out, codes, _ = p.run(reference, ['check'], pack(valid))
                for n in codes:
                    result[n] = 'refused by the reference', ','.join(c for c, _ in codes[n])
                valid = [n for n in valid if n not in codes]
                if not codes:
                    break

            def values(part):
                out, _, _ = p.run(reference, ['test'], pack(part))
                got = {int(a): int(b) for a, b in re.findall(r'"w(\d+)"\n[^\n]*?got (\d+)', out)}
                wanted.update(got)
                if len(part) == 1 and part[0] not in got:  # it can't build all it accepts: then only the sanitizer judges
                    wanted[part[0]] = None
                return len(got) == len(part)
            split(valid, values)

        def judged(part):
            out, codes, status = p.run(kova, ['check'], pack(part))
            if status not in (0, 1) or INTERNAL.search(out):
                if len(part) == 1:
                    result[part[0]] = 'INTERNAL ERROR in check', out[-3000:]
                return False
            for n, some in codes.items():
                stop = next((m[0] for c, b in some if (m := re.search(r'\b(?:stop|reason) \d+', b))), 'cannot-check')
                result[n] = ('given up in check', stop) if any(c == 'cannot-check' for c, _ in some) else ('VALID, REFUSED' if reference else 'refused', '\n'.join(b for _, b in some)[:1500])
            return True
        split(valid, judged)

        def faulty(part):
            # The reference may be the one that is wrong: then its own program fails under the sanitizer.
            out, _, _ = p.run(reference, ['test', '--sanitize'], pack(part), dict.fromkeys(part))
            if not re.search(r'(?m)^\d+ tests?: ', out):
                return False
            for b in re.split(r'(?m)^(?=FAIL  |pass  |\d+ tests?: )', out):
                if (m := re.match(r'FAIL  .*"w(\d+)"', b)) and FAULT.search(b):
                    result[int(m[1])] = 'refused, right: a fault with the reference', ''
            return True
        if reference:
            split([n for n, (kind, _) in result.items() if kind == 'VALID, REFUSED'], faulty)
            for n, (kind, said) in result.items():
                # An index that reads what the value has given away is refused even where that is a number still in place.
                if kind == 'VALID, REFUSED' and 'the right side runs first and gives' in said:
                    result[n] = 'refused, right: a fault with the reference', ''
        valid = [n for n in valid if n not in result]

        def ran(part):
            out, codes, status = p.run(kova, ['test', '--sanitize'], pack(part), wanted if reference else dict.fromkeys(part))
            if not re.search(r'(?m)^\d+ tests?: ', out):
                if len(part) == 1:
                    errors = set(re.findall(r'error\[([\w-]+)\]', out)) if not INTERNAL.search(out) else ()
                    kind = 'given up in build' if 'cannot-check' in errors else 'not built, by the reference neither' if errors == {'not-supported'} and wanted.get(part[0], 0) is None else 'REFUSED in build only' if errors else 'TIMEOUT' if out == 'timeout' else 'INTERNAL ERROR in build'
                    result[part[0]] = kind, out[-3000:]
                return False
            blocks = {int(m[1]): b for b in re.split(r'(?m)^(?=FAIL  |pass  |\d+ tests?: )', out) if (m := re.match(r'(?:FAIL|pass)  .*"w(\d+)"', b))}
            for n in part:
                b = blocks.get(n, 'no result')
                if b.startswith('pass'):
                    result[n] = 'right' if reference and wanted[n] is not None else 'ran without a report', ''
                elif 'LeakSanitizer' in b:
                    result[n] = 'LEAK', b[:2500]
                elif FAULT.search(b):
                    result[n] = 'MEMORY FAULT', b[:2500]
                elif reference and wanted[n] is not None:
                    result[n] = 'OTHER RESULT', b[:1500]
                else:
                    result[n] = 'ran without a report', ''
            return True
        split(valid, ran)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    return result


def kit_is_right(*compilers):
    with tempfile.TemporaryDirectory(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')) as scratch:
        p = Package(Path(scratch) / 'p')
        for kova in compilers:
            out, _, status = p.run(kova, ['check'], [])
            if status != 0 or 'error[' in out or 'so this error is a warning until' in out:
                sys.exit(f'the kit itself is not accepted by {kova}:\n{out[:3000]}')


def temporaries(args):
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    kit_is_right(args.kova, *([args.against] if args.against else []))
    every = [(n, s) for n, s in enumerate([*shapes(), *outs(), *task_shapes(), *runs()]) if args.what in ('all', {'out': 'out', 'task': 'task', 'run': 'run'}.get(s[0].split(': ')[0], 'order'))][args.start::args.every]
    jobs = [(args.kova, [(n, body) for n, (_, body) in every[k::max(1, len(every) // 80)]], args.against) for k in range(max(1, len(every) // 80))]
    found = {}
    with cf.ProcessPoolExecutor(args.jobs) as pool:
        for some in pool.map(batch, jobs):
            found.update(some)
    count = collections.Counter(kind for kind, _ in found.values())
    built = sum(n for k, n in count.items() if k == 'right' or k.isupper() and k != 'TIMEOUT' or k == 'ran without a report')
    lines = [f'temporaries: {len(every)} programs, {built} built and run, {dict(count)}']
    groups = collections.defaultdict(list)
    for n, (what, body) in every:
        kind, detail = found.get(n, ('NO RESULT', ''))
        if kind != 'right' and not kind.startswith('refused by the reference') and kind != 'ran without a report' and not kind.startswith(('refused, right', 'not built, by')):
            cause = re.search(r'panic: [^\n]*|LowerFault\.\w+|error: [^\n]*', detail) if kind.startswith('INTERNAL') else None
            groups[kind, cause[0][:140] if cause else detail if kind == 'given up in check' else ''].append((len(body), what, program(n, body), detail))
    text = list(lines)
    for (kind, why), some in sorted(groups.items(), key=lambda g: (not g[0][0].split(' in ')[0].isupper() and g[0][0] != 'VALID, REFUSED', -len(g[1]))):
        some.sort(key=lambda s: s[:3])
        head = f'##### {kind}{", " + why if why else ""}, {len(some)}, such as: {some[0][1]}\n{some[0][2]}'
        text += [head + some[0][3][:1500], *(f'  {what}' for _, what, _, _ in some)]
        lines.append(head + '\n'.join(l for l in some[0][3].splitlines() if INTERNAL.search(l) or 'SUMMARY' in l or 'error[' in l)[:400])
    (out / 'temporaries.txt').write_text('\n'.join(text) + '\n')
    print('\n'.join(lines))
    return any(k.isupper() or k.startswith(('INTERNAL', 'REFUSED')) or k in ('VALID, REFUSED',) for k in count)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('what', nargs='?', default='all', choices=('order', 'task', 'out', 'run', 'all'))
    p.add_argument('--kova', required=True)
    p.add_argument('--out', required=True)
    p.add_argument('--every', type=int, default=1)
    p.add_argument('--start', type=int, default=0, help='the first program, for another slice with --every')
    p.add_argument('--against', metavar='KOVA', help='the reference, another compiler, for the results; without it only the sanitizer judges')
    p.add_argument('-j', '--jobs', type=int, default=3)
    args = p.parse_args()
    args.kova = str(Path(args.kova).resolve(strict=True))
    args.against = args.against and state_fuzz.another(args.kova, args.against)
    sys.exit(temporaries(args))


if __name__ == '__main__':
    main()
