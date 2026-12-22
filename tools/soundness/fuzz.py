#!/usr/bin/env python3
"""A seeded random-program fuzzer for the checker's ownership rules.

The matrices beside it (`gen.py`) fix their axes; this writes small random programs over the same
surface, so a hole outside those axes shows up: moves (whole, a field, a binding, into a list, `??`,
`try` through an `own` parameter), views (`let` of a place, `in` results, slices, `trim`, a generic
`T in x`, a struct literal of views, a map's `get`), writable views (`let w = mut …`, a `mut V in m`
result), read and writable narrowed variant fields (a string payload, a struct payload), `for` and `for … in
mut`, narrowed optionals, `mem::replace` / `mem::swap`, a `std::Cleanup` type, calls given one value
twice (`mut a` beside a view of `a`: as arguments, a later argument, an operator, a method, a generic,
an anonymous function's capture, two tasks; a place a call hands out, `mut c->at(0)`, beside a
later `own` or `mut` of what it lies in, plain data's `c->at(0)` of a `Map<u64, u64>` too, and a
writable `let` of one written whole by a value that does, or a writable `let` of its root, `let w =
mut xs`, beside a later `mut w`, including sibling fields through writable names, and a writable `let`
of the place a call hands out through one beside a later change through the name), iterators with
anonymous functions, callbacks, `taskgroup` / `spawn`, and `break`, `continue`, `return` and `try` exits. The oracle is the safety
promise alone: a program `kova check` accepts must run clean. Rejections by an ownership rule are fine;
run accepted programs on the native checking heap (release unless the check warned),
and again with the Clang thread-sanitized runtime if they spawn. Native declines
are listed as unsupported, not passes or findings. A sanitizer report, a signal, a timeout or another failed run (not a panic, not an error
a `try` passed up) is a finding: its seed, its program, the run's output and a program minimised to
the same signature go to `OUT/seed-N/`.

    fuzz.py show SEED                          print the program of SEED
    fuzz.py run [--seeds A..B | --minutes M] [-j 2] [--kova PATH] [--out DIR] [--start N]
    fuzz.py replay SEED [--kova PATH] [--out DIR]   check + run SEED, print the outputs; with --out
                                               save and minimise a finding

A seed replays exactly with the same generator: `run` names it (`generator <hash of this file and
its SplitMix64>`), so an old finding replays at the commit that has that file. `run` prints a line a
finding as it is found, progress every 100 programs, and a summary at the end: programs, accepted,
runs by signature, findings, the CPU time of every child (kova, cc, the tests) and the seed range covered,
then the native declines' count and their most frequent reasons, each with its count and lowest seed.
Exit status (`run` and `replay`): 1 for a finding, and for a `run` in which the checker gave up on more
valid programs than `UNDECIDED_LIMIT` or accepted none; else 3 if any program was rejected with a code
that is no ownership verdict (`VERDICTS`), or whose check timed out, crashed or exited other than 1:
the program asked nothing, most often because the generator wrote a form the language doesn't have
(a generator bug), and the summary names each code, its count and lowest seed (`SLIP` in results.tsv); else 2 if any accepted program was declined
(it ran nothing, so it is not a pass: a coverage gap, not a soundness finding); else 0. Run it under
the host gate, a release `kova` (DIR as `tools/kova_at.py HEAD` prints it):
`heavy.sh cases -- timeout --preserve-status --kill-after=5s 565s python3 fuzz.py run --minutes 5
-j 2 --kova DIR/bin/kova --start N --out OUT` (~0.85 CPU-s a program, ~45% accepted). Repeat
with the reported next seed and a new OUT for each token. If killed before the summary, do not
credit the chunk. A finding blocks a merge that changes `checker/`'s move, view or spawn rules; a
decline does not (the gate's ownership-fuzz lane passes exit 2 and lists the reasons); exit 3 fails
the lane too. Its scratch
(packages, `TMPDIR`, `XDG_CACHE_HOME`) is a `mktemp -d` under /var/tmp, deleted at exit.
`results.tsv` in OUT has a row a seed: seed, model, verdict, codes, run, class, blocker (a
decline's reason); `model` is `valid` where the generator made no choice it knows breaks a rule (a
view kept across a change of what it views, a moved name used, two arguments that meet); a `valid`
program rejected (`STRICT?`) is a
sample for over-rejection, counted in the summary, never a finding.

The generator keeps a small model of the program it writes (the locals, what each view borrows,
what has moved, what the enclosing block holds) and mostly picks what the model allows; a program
breaks it at most once or twice, on purpose (`Gen.violate`): the checker's answer to that is the
question the program asks. Half the blocks that bind something (a `match` binding, a loop's item, a
narrowed optional) ask first whether it may be given beside a change of what it lies in, in one
call (`Gen.block`, `LEAD`): ordinary generation rarely pairs a new binding with a change to its origin.
Each program is written warning-free where it can be (an unread local left out, a `var` nothing
changes a `let`, a `mut` nothing changes through dropped), so the run is a release one. Nothing here changes `kova`.
"""

import argparse
import concurrent.futures as cf
from dataclasses import dataclass, field
import hashlib
import inspect
import os
from pathlib import Path
import re
import resource
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from dev_compiler import KOVA  # noqa: E402
from difftest import Random  # noqa: E402  SplitMix64: the seed-to-source mapping needs no Python RNG
from driver import OWNERSHIP, UNDECIDED, too_many_undecided  # noqa: E402
from kova_output import ERROR_LEFT_TEST, PANIC, blockers, diagnostic_codes  # noqa: E402
from process_group import signal_group  # noqa: E402
from no_core_dumps import no_core_dumps  # noqa: E402

# The codes a rejection may give; any other is a generator bug. Beside the ownership verdicts, the two
# that `driver.OWNERSHIP` leaves to a row's expect line: an unsafe pick writes through a read-only view
# (`b1.s = …` in an arm of a `let` subject: assign-let) or takes `own` of a view's field (own-new). A
# model-valid program rejected with either still shows among the over-rejection samples.
VERDICTS = OWNERSHIP | {"assign-let", "own-new"}

FILE = "p.test.kova"
# a seed replays with the generator that wrote it (this file and difftest's SplitMix64): runs and
# findings name this
STAMP = hashlib.sha256(Path(__file__).read_bytes() + inspect.getsource(Random).encode()).hexdigest()[:12]
TIMEOUT = 60
# The share of the valid programs that the checker may give up on. Measured: 3 of 585 (0.5 %), seeds 0..1793, 2026-12-22. A chunk
# has a few hundred of them, so a few more can be chance.
UNDECIDED_LIMIT = 0.02
# Codes that an ownership error brings: a name whose only assignment is refused has no value (only beside an ownership code), and
# a field read after its `match` ended is a field of an enum (alone too).
ALSO = {"unassigned": False, "enum-field": True}
LONG = "a text long enough that it lives on the heap"
LEAD = 50  # in 100: a block that binds something starts with a same-call alias of it (`Gen.block`)

# ---------------------------------------------------------------------------------------------
# Types and helpers

TY = {"s": "String", "l": "List<String>", "n": "Named", "e": "E", "o": "?String", "d": "Duo", "t": "Tracked",
      "m": "Map<u64, String>", "f": "F", "c": "Map<u64, u64>"}
KINDS = tuple(TY)
# the `String` fields of a struct kind; no part moves out of a `std::Cleanup` value
FIELDS = {"n": ("name",), "d": ("a", "b"), "t": ("name",)}
NO_CLONE = {"t"}  # a `std::Cleanup` type has no `clone` it doesn't write

TYPES = {
    "Named": "struct Named {\n    id: u64,\n    name: String,\n}\n",
    "E": "enum E {\n    A {\n        s: String,\n    },\n    B,\n}\n",
    # a literal of views of it is a view of what they lie in
    # a payload that is a struct: a binding of it has fields of its own (p09h)
    "F": "enum F {\n    G {\n        n: Named,\n    },\n    H,\n}\n",
    "Lists": "struct Lists {\n    a: List<String>,\n    b: List<String>,\n}\n",
    "ListCase": "enum ListCase {\n    Both {\n        a: List<String>,\n        b: List<String>,\n    },\n    Other,\n}\n",
    "Duo": "struct Duo {\n    a: String,\n    b: String,\n}\n",
    # its `cleanup` assigns the field, dropping it: a part moved out, or a second drop, is freed twice
    "Tracked": "struct Tracked implements std::Cleanup {\n    name: String,\n}\n\n"
               "fn (t: mut Tracked)->cleanup() {\n    t.name = \"\"\n}\n",
    "Fail": "enum Fail implements std::Error {\n    Bad,\n}\n",
    "LONG": f'const LONG: String = "{LONG}"\n',
}

# Each helper reads every byte a value owns (`rd_`), reallocates what it owns (`chg_`), or takes
# it (`take_`), so ASan sees a view left on freed memory. `seed` comes first: no helper is attached.
HELPERS = {
    "flag": "fn flag(seed: u64) bool {\n    return seed % 3 != 1\n}\n",
    "mk_s": 'fn mk_s(i: u64) String {\n    return "${LONG} ${i}"\n}\n',
    "rd_s": "fn rd_s(seed: u64, x: String) u64 {\n    var s = seed\n    for b in x.bytes() {\n"
            "        s += u64(b)\n    }\n    return s\n}\n",
    "chg_s": 'fn chg_s(seed: u64, x: mut String) u64 {\n    x.* = "${LONG} and then some more ${seed}"\n'
             "    return seed\n}\n",
    "mk_l": "fn mk_l(i: u64) List<String> {\n    var xs = List<String>.new()\n    xs->push(mk_s(i))\n"
            "    xs->push(mk_s(i + 1))\n    return xs\n}\n",
    "rd_l": "fn rd_l(seed: u64, x: List<String>) u64 {\n    var s = seed\n    for y in x {\n"
            "        s += rd_s(0, y)\n    }\n    return s\n}\n",
    "chg_l": "fn chg_l(seed: u64, x: mut List<String>) u64 {\n    for n in 0..<16 {\n"
             "        x->push(mk_s(u64(n)))\n    }\n    return seed\n}\n",
    "mk_n": "fn mk_n(i: u64) Named {\n    return Named{ id: i, name: mk_s(i) }\n}\n",
    "rd_n": "fn rd_n(seed: u64, x: Named) u64 {\n    return rd_s(seed + x.id, x.name)\n}\n",
    "chg_n": "fn chg_n(seed: u64, x: mut Named) u64 {\n    x.name = mk_s(seed + 100)\n    return seed\n}\n",
    "mk_e": "fn mk_e(i: u64) E {\n    if i == 99 {\n        return E.B\n    }\n    return E.A{ s: mk_s(i) }\n}\n",
    "rd_e": "fn rd_e(seed: u64, x: E) u64 {\n    match x {\n        E.A => "
            "return rd_s(seed, x.s)\n        E.B => return seed\n    }\n}\n",
    # half the time to the other variant: a view of the payload is then left on freed bytes, where a
    # new `A` in the same place would give it a live string again (an operator or a later argument)
    "chg_e": "fn chg_e(seed: u64, x: mut E) u64 {\n    if seed % 2 == 0 {\n        x.* = E.B\n        return seed\n    }\n"
             "    x.* = E.A{ s: mk_s(seed + 200) }\n    return seed\n}\n",
    "mk_o": "fn mk_o(i: u64) ?String {\n    if i == 99 {\n        return null\n    }\n    return mk_s(i)\n}\n",
    "rd_o": "fn rd_o(seed: u64, x: ?String) u64 {\n    if x == null {\n        return seed\n    }\n"
            "    return rd_s(seed, x)\n}\n",
    "chg_o": "fn chg_o(seed: u64, x: mut ?String) u64 {\n    x.* = null\n    return seed\n}\n",
    "mk_d": "fn mk_d(i: u64) Duo {\n    return Duo{ a: mk_s(i), b: mk_s(i + 1) }\n}\n",
    "rd_d": "fn rd_d(seed: u64, x: Duo) u64 {\n    return rd_s(seed, x.a) + rd_s(0, x.b)\n}\n",
    "chg_d": "fn chg_d(seed: u64, x: mut Duo) u64 {\n    x.a = mk_s(seed + 300)\n    x.b = mk_s(seed + 301)\n"
             "    return seed\n}\n",
    "mk_t": "fn mk_t(i: u64) Tracked {\n    return Tracked{ name: mk_s(i) }\n}\n",
    "rd_t": "fn rd_t(seed: u64, x: Tracked) u64 {\n    return rd_s(seed, x.name)\n}\n",
    "chg_t": "fn chg_t(seed: u64, x: mut Tracked) u64 {\n    x.name = mk_s(seed + 400)\n    return seed\n}\n",
    "mk_m": "fn mk_m(i: u64) Map<u64, String> {\n    var m = Map<u64, String>.new()\n    m->put(0, mk_s(i))\n"
            "    m->put(1, mk_s(i + 1))\n    return m\n}\n",
    "rd_m": "fn rd_m(seed: u64, x: Map<u64, String>) u64 {\n    var s = seed\n    for y in x.values() {\n"
            "        s += rd_s(0, y)\n    }\n    return s\n}\n",
    "chg_m": "fn chg_m(seed: u64, x: mut Map<u64, String>) u64 {\n    for n in 0..<64 {\n"
             "        x->put(u64(n), mk_s(u64(n)))\n    }\n    return seed\n}\n",
    "gpush": "fn gpush<T: std::Clone>(_: u64, a: mut List<T>, b: T) u64 {\n    a->clear()\n    a->push(b.clone())\n"
             "    return 0\n}\n",
    "mk_f": "fn mk_f(i: u64) F {\n    if i == 99 {\n        return F.H\n    }\n    return F.G{ n: mk_n(i) }\n}\n",
    "rd_f": "fn rd_f(seed: u64, x: F) u64 {\n    match x {\n        F.G => "
            "return rd_n(seed, x.n)\n        F.H => return seed\n    }\n}\n",
    "chg_f": "fn chg_f(seed: u64, x: mut F) u64 {\n    x.* = F.H\n    return seed\n}\n",
    "look": "fn look<T>(_: u64, x: T) T in x {\n    return x\n}\n",
    "reset": "fn (e: mut E)->reset(seed: u64) u64 {\n    e.* = E.B\n    return seed\n}\n",
    "reset_with": "fn (e: mut E)->reset_with(s: String) u64 {\n    let t = s.trim()\n    e.* = E.B\n"
                  "    return rd_s(0, t)\n}\n",
    "first": "fn first(_: u64, xs: List<String>) String in xs {\n    return xs[0]\n}\n",
    "name_of": "fn name_of(_: u64, n: Named) String in n {\n    return n.name\n}\n",
    "slot": "fn slot(_: u64, xs: mut List<String>) mut String in xs {\n    return xs[0]\n}\n",
    # a map of plain data: `c->at(0)` is a place a call hands out that no view leads from, on the
    # heap, which `chg_c` moves (64 entries: the table grows)
    "mk_c": "fn mk_c(i: u64) Map<u64, u64> {\n    var m = Map<u64, u64>.new()\n    m->put(0, i)\n"
            "    m->put(1, i + 1)\n    return m\n}\n",
    "rd_c": "fn rd_c(seed: u64, x: Map<u64, u64>) u64 {\n    var s = seed\n    for y in x.values() {\n"
            "        s += y\n    }\n    return s\n}\n",
    "chg_c": "fn chg_c(seed: u64, x: mut Map<u64, u64>) u64 {\n    for n in 0..<64 {\n"
             "        x->put(u64(n), u64(n))\n    }\n    return seed\n}\n",
    "put_u": "fn put_u(_: u64, a: mut u64, n: u64) u64 {\n    a.* += n\n    return a\n}\n",
    "put_s": 'fn put_s(_: u64, a: mut String, n: u64) u64 {\n    a.* = "${LONG} ${a} ${n}"\n    return n\n}\n',
    "apply": "fn apply(f: fn(u64) u64, seed: u64) u64 {\n    return f(seed)\n}\n",
    "apply_mut": "fn apply_mut(f: fn(u64) u64, xs: mut List<String>) u64 {\n    let r = chg_l(0, mut xs)\n"
                 "    return r + f(1)\n}\n",
    "twice": "iterator twice(f: fn(u64) u64, n: u64) u64 {\n    yield f(n)\n    yield f(n + 1)\n}\n",
    "items": "iterator items(_: u64, xs: List<String>) String in xs {\n    for x in xs {\n        yield x\n    }\n}\n",
}
# a view into the bytes a value of the kind owns: held across a change, it reads freed bytes even
# where the argument itself is the place's address, which a change in place leaves valid (p09d)
DEEP = {"s": "{}.trim()", "n": "{}.name.trim()", "d": "{}.a.trim()", "t": "{}.name.trim()"}


def held(kind, x, change):
    """The lines of a helper that read `x` (of `kind`) across `change`, then return."""
    if kind not in DEEP:
        return f"    let r = {change}\n    return r + rd_{kind}(0, {x})\n"
    return f"    let h = {DEEP[kind].format(x)}\n    let r = {change}\n    return r + rd_s(0, h)\n"


for _k in KINDS:
    HELPERS[f"take_{_k}"] = (f"fn take_{_k}(seed: u64, x: own {TY[_k]}) u64 {{\n    let y = own x\n"
                             f"    return rd_{_k}(seed, y)\n}}\n")
    # an error now and then: the `try` leaves the test, dropping what is live
    HELPERS[f"maybe_{_k}"] = (f"fn maybe_{_k}(seed: u64, x: own {TY[_k]}) ({TY[_k]})!Fail {{\n    if seed % 7 == 3 {{\n"
                              f"        return Fail.Bad\n    }}\n    return x\n}}\n")
    # a later argument that changes what an earlier one views (p50)
    HELPERS[f"after_{_k}"] = f"fn after_{_k}(_: u64, a: {TY[_k]}, n: u64) u64 {{\n    return rd_{_k}(0, a) + n\n}}\n"
    HELPERS[f"work_{_k}"] = f"fn work_{_k}(seed: u64, x: {TY[_k]}) u64 {{\n    return rd_{_k}(seed, x)\n}}\n"
    HELPERS[f"work_mut_{_k}"] = (f"fn work_mut_{_k}(seed: u64, x: mut {TY[_k]}) u64 {{\n"
                                 f"    return chg_{_k}(seed, mut x)\n}}\n")
    for _u in KINDS:
        a, b = TY[_k], TY[_u]
        # the change comes first, then the read: a view of `a` given as `b` reads freed bytes
        HELPERS[f"mix_{_k}_{_u}"] = f"fn mix_{_k}_{_u}(_: u64, a: mut {a}, b: {b}) u64 {{\n" + \
            held(_u, "b", f"chg_{_k}(0, mut a)") + "}\n"
        # the read-only one first: a read, the change, a read again
        HELPERS[f"both_{_k}_{_u}"] = f"fn both_{_k}_{_u}(_: u64, a: {a}, b: mut {b}) u64 {{\n    let q = rd_{_k}(0, a)\n" + \
            held(_k, "a", f"q + chg_{_u}(0, mut b)") + "}\n"
        HELPERS[f"give_{_k}_{_u}"] = f"fn give_{_k}_{_u}(_: u64, a: own {a}, b: {b}) u64 {{\n" + \
            held(_u, "b", f"take_{_k}(0, own a)") + "}\n"
        HELPERS[f"pair_{_k}_{_u}"] = (f"fn pair_{_k}_{_u}(_: u64, a: {a}, b: {b}) u64 {{\n    return rd_{_k}(0, a) + rd_{_u}(0, b)\n}}\n")

WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


def closure(text):
    """The helpers and type declarations `text` reaches, in a fixed order."""
    want, todo = set(), [text]
    while todo:
        for w in WORD.findall(todo.pop()):
            if w not in want and (w in HELPERS or w in TYPES):
                want.add(w)
                todo.append(HELPERS.get(w) or TYPES[w])
    return [n for n in TYPES if n in want] + [n for n in HELPERS if n in want]


# ---------------------------------------------------------------------------------------------
# The program tree


@dataclass
class Stmt:
    head: list            # lines; a block's lines follow the head
    blocks: list = field(default_factory=list)  # (statements, indent, tail lines)
    decl: str = ""        # the name it declares, if any
    scrub: bool = True    # may be left out when nothing reads `decl`
    item: str = ""        # a loop's item or a pattern's binding: `_` when nothing reads it


def render_lines(stmts, depth):
    out = []
    for s in stmts:
        pad = "    " * depth
        mine = [(pad + l, s) for l in s.head]
        for body, ind, tail in s.blocks:
            if not body and ind == 2 and mine[-1][0].endswith("=> {") and tail and tail[0].strip() == "}":
                # a match arm left empty does nothing, which it says: `=> {}`
                mine[-1] = (mine[-1][0] + "}", s)
                tail = tail[1:]
            mine += render_lines(body, depth + ind)
            mine += [(pad + l, s) for l in tail]
        out += mine
    return out


def walk(stmts):
    for s in stmts:
        yield s
        for body, _, _ in s.blocks:
            yield from walk(body)


def changed(name, lines):
    """Whether any line changes `name` (else its `var` is a `let`)."""
    n = re.escape(name)
    pat = re.compile(rf"\bmut {n}\b|\b{n}(?:\.\w+|\[[^\]]*\])*(?:\.\*)?\s*(?:\+=|=(?!=))|\b{n}(?:\.\w+|\[[^\]]*\])*->")
    return any(pat.search(l) for l in lines)


def scrub(body):
    """`body` less each local nothing reads, and the writes to it: an unused local is a warning,
    an error in --release."""
    while True:
        lines = render_lines(body, 1)
        drop = set()
        for s in walk(body):
            if not (s.decl and s.scrub and not s.blocks):
                continue
            n = re.escape(s.decl)
            pat = re.compile(rf"\b{n}\b")
            write = re.compile(rf"^\s*{n}(?:\.\w+|\[\d+\])*(?:\.\*)?\s*=(?!=)(.*)$")
            refs = [(l, o) for l, o in lines if o is not s and pat.search(l)]
            if all(not o.blocks and (m := write.match(l)) and not pat.search(m.group(1)) for l, o in refs):
                drop.add(id(s))
                drop.update(id(o) for _, o in refs)
        if not drop:
            return body
        body = prune(body, drop)


def render(prog):
    """The source of a program (`Prog`): the body, the helpers it names, imports it needs."""
    body = scrub(prog.body)
    lines = render_lines(body, 1)
    edits = {}  # id(stmt) -> edits of its head lines
    for s in walk(body):
        inside = [l for b, i, _ in s.blocks for l, _ in render_lines(b, i)]
        others = [l for l, o in lines if o is not s]
        if s.item and " mut " in s.head[0] and not changed(s.item, inside):
            # a loop whose `mut` changes nothing warns (`unchanged-mut`)
            edits.setdefault(id(s), []).append(lambda l: l.replace(" mut ", " ", 1))
        if s.item and not any(re.search(rf"\b{s.item}\b", l) for l in inside):
            item = s.item
            edits.setdefault(id(s), []).append(lambda l, item=item: re.sub(rf"\b{item}\b", "_", l))
        if s.decl and s.head[0].startswith(f"let {s.decl} = mut ") and "(" not in s.head[0] and \
                not changed(s.decl, others):
            edits.setdefault(id(s), []).append(lambda l: l.replace(" = mut ", " = ", 1))
    lines = apply(lines, edits)
    # then, with those `mut`s gone, a `var` nothing changes is a `let` (`unchanged-var`)
    edits = {}
    for s in walk(body):
        if s.decl and s.head[0].startswith(f"var {s.decl} ") and \
                not changed(s.decl, [l for l, o in lines if o is not s]):
            edits.setdefault(id(s), []).append(lambda l: l.replace("var ", "let ", 1))
    text = [l for l, _ in apply(lines, edits)]
    io = any("taskgroup" in l for l in text)
    sink = "var" if changed("sink", text) else "let"
    test = f'test "p"{" (io: std::Io)" if io else ""} {{\n    {sink} sink: u64 = 0\n' + "\n".join(text) + \
        "\n    testing::expect(sink != 12345)\n}\n"
    decls = [TYPES.get(n) or HELPERS[n] for n in closure(test)]
    imports = (["import std"] if io or any("std::" in d for d in decls) else []) + \
        (["import std::mem"] if "mem::" in test else []) + ["import std::testing"]
    return "\n".join(imports) + "\n\n" + "\n".join(decls) + "\n" + test


def apply(lines, edits):
    """`lines` with each statement's head lines edited."""
    out, seen = [], {}
    for l, owner in lines:
        k = seen[id(owner)] = seen.get(id(owner), -1) + 1
        if k < len(owner.head):
            for e in edits.get(id(owner), ()):
                l = e(l)
        out.append((l, owner))
    return out


def prune(stmts, drop):
    out = []
    for s in stmts:
        if id(s) in drop:
            continue
        if s.blocks:
            s = Stmt(s.head, [(prune(b, drop), i, t) for b, i, t in s.blocks], s.decl, s.scrub, s.item)
        out.append(s)
    return out


@dataclass
class Prog:
    body: list
    violations: int = 0
    tasks: bool = False


# ---------------------------------------------------------------------------------------------
# The generator


@dataclass
class Local:
    name: str
    kind: str          # a key of TY
    how: str           # own (a var or let that owns); view, nview (a view narrowed); wview (writable);
                       # bind, mbind (read-only or writable variant field); item, mitem (a loop's, `in mut`'s);
                       # narrowed (an owned optional tested); hold (what a loop keeps borrowed, no name)
    roots: frozenset   # the owned locals it borrows (a view) or is (an owner)
    depth: int         # the loop depth it was declared at
    owner_own: bool = False  # a narrowed variant field of a local the function owns: may be taken
    dead: bool = False       # a narrowed optional changed since its test


VIEWS = re.compile(r"\.trim\(\)$|\[1\.\.\]$|^(first|name_of|look)\(")
BORROWS = ("view", "wview", "bind", "mbind", "item", "mitem", "hold", "nview")


class Gen:
    def __init__(self, seed):
        self.r = Random(seed)
        self.n = 0
        self.scopes = [[]]
        self.moved = set()      # (root, path) moved: path "" whole, else a field
        self.loop = 0           # loop depth
        self.violations = 0
        self.tasks = False
        self.anon = False       # inside an anonymous function: reads only
        self.cap = self.pick((0, 1, 1, 1, 1, 2))  # violations this program may make
        self.focus = []         # what each enclosing block borrows (a loop's list, a match's subject)
        self.hidden = frozenset()  # names out of reach here: another variant's fields

    # -- randomness
    def chance(self, num, den=100):
        return self.r.below(den) < num

    def pick(self, items):
        return self.r.pick(items)

    def weighted(self, table):
        total = sum(w for w, _ in table)
        x = self.r.below(total)
        for w, v in table:
            if x < w:
                return v
            x -= w
        raise AssertionError

    def fresh(self, prefix):
        self.n += 1
        return f"{prefix}{self.n}"

    # -- the model
    def locals(self):
        """The locals in scope, innermost first; a `hold` is what a loop keeps borrowed, no name."""
        seen, out = set(), []
        for sc in reversed(self.scopes):
            for l in reversed(sc):
                if l.name not in seen and l.name not in self.hidden:
                    seen.add(l.name)
                    out.append(l)
        return out

    def add(self, local):
        self.scopes[-1].append(local)

    def views_of(self, root, me=None):
        return [l for l in self.locals() if l.how in BORROWS and root in l.roots and l.name != me]

    def is_moved(self, root, path=""):
        return (root, "") in self.moved or (path and (root, path) in self.moved) or \
            (not path and any(r == root for r, _ in self.moved))

    def violate(self, num):
        """Whether to break a rule here, `num` in 100, while the program's budget lasts: a program
        with one violation in otherwise valid code asks the checker one question."""
        if self.violations < self.cap and self.chance(num):
            self.violations += 1
            return True
        return False

    def choose(self, cands, safe, roots=None):
        """One of `cands`: a safe one (as the model sees it) mostly, an unsafe one now and then, as a
        violation; an unsafe one that meets what the block around borrows (`focus`) more often."""
        good = [c for c in cands if safe(c)]
        bad = [c for c in cands if not safe(c)]
        near = [c for c in bad if roots and self.focus and roots(c) & self.focus[-1]]
        if near and self.violate(30):
            return self.pick(near)
        if bad and self.violate(8 if good else 20):
            return self.pick(bad)
        return self.pick(good) if good else None

    def some_kind(self, has):
        """A kind something in scope has (`has(kind)` non-empty), mostly; any kind now and then."""
        ks = [k for k in KINDS if has(k)]
        return self.pick(ks) if ks and self.chance(85) else self.pick(KINDS)

    def k(self):
        return self.r.below(40)

    # -- what a statement can name
    def sources(self, kind):
        """Read-only arguments of `kind`: (text, roots, needs-live, the local it reads)."""
        out = []
        for l in self.locals():
            n = len(out)
            if l.how == "hold":
                continue
            # a read of what a live writable view lies in is refused while it is in use
            usable = not l.dead and not any(self.is_moved(r) for r in l.roots) and \
                not any(w.how == "wview" and w.name != l.name and w.roots & l.roots for w in self.locals())
            if l.kind == kind:
                out.append((l.name, l.roots, usable))
                if self.chance(10) and l.how not in ("narrowed", "nview"):
                    out.append((f"look(0, {l.name})", l.roots, usable))
            if l.kind in FIELDS and kind == "s":
                for f in FIELDS[l.kind]:
                    out.append((f"{l.name}.{f}", l.roots, not l.dead and
                                not any(self.is_moved(r, f) or (r, "") in self.moved for r in l.roots)))
            if l.kind == "n" and kind == "s":
                out.append((f"name_of(0, {l.name})", l.roots, usable))
            if l.kind == "l" and kind == "s":
                out.append((f"{l.name}[{self.r.below(2)}]", l.roots, usable))
                out.append((f"first(0, {l.name})", l.roots, usable))
            if l.kind == "m" and kind == "o":
                out.append((f"{l.name}.get({self.r.below(2)})", l.roots, usable))
            if l.kind == "s" and kind == "s":
                out.append((f"{l.name}.trim()", l.roots, usable))
                out.append((f"{l.name}[1..]", l.roots, usable))
            out[n:] = [c + (l.name,) for c in out[n:]]
        return out

    def places(self, kind):
        """Places of `kind` a call may change: (text, root, how)."""
        out = []
        for l in self.locals():
            if l.how == "hold":
                continue
            if l.how == "narrowed":
                # the optional itself, changed inside its test: the narrowing ends there
                if kind == "o":
                    out.append((l.name, l.roots, "own"))
                continue
            if l.kind == kind:
                out.append((l.name, l.roots, l.how))
            if l.kind in FIELDS and kind == "s":
                for f in FIELDS[l.kind]:
                    out.append((f"{l.name}.{f}", l.roots, l.how))
            if l.kind == "l" and kind == "s":
                out.append((f"{l.name}[{self.r.below(2)}]", l.roots, l.how))
        return out

    def owned(self, kind):
        """Places of `kind` that may be taken with `own`: (text, local, path)."""
        out = []
        for l in self.locals():
            if l.how == "own" and l.kind == kind:
                out.append((l.name, l, ""))
            if l.how == "own" and l.kind in FIELDS and kind == "s":
                for f in FIELDS[l.kind]:
                    out.append((f"{l.name}.{f}", l, f))
            if l.how == "bind" and l.kind == kind:
                out.append((l.name, l, "bind"))
        return out

    def pick_source(self, kind, fresh_ok=True, views=False):
        """A read-only argument; `fresh_ok`: maybe a new value; `views`: only what makes a view (a
        struct literal's part: a name there is moved)."""
        srcs = self.sources(kind)
        if views:
            srcs = [c for c in srcs if VIEWS.search(c[0]) or self.local_how(c[0]) in ("view", "item", "nview") or
                    # a variant field is a view where its subject is one, a place in an owner where not
                    self.local_how(c[0]) == "bind" and self.local_how(c[0].rsplit(".", 1)[0]) not in ("own", "wview")]
        if fresh_ok and (not srcs or self.chance(20)):
            # `.clone()` of a narrowed optional is of the optional's type: a new value of its own then
            plain = [c for c in srcs if self.local_how(c[0].split(".")[0].split("[")[0]) not in ("narrowed", "nview")
                     and kind not in NO_CLONE]
            return (f"mk_{kind}({self.k()})" if self.chance(60) or not plain
                    else f"{self.pick(plain)[0]}.clone()"), frozenset()
        c = self.choose(srcs, lambda c: c[2])
        return (c[0], c[1]) if c else None

    def conflict(self, roots, me=None):
        """A live view, writable view, binding or loop item (but `me`) borrows one of `roots`."""
        return any(self.views_of(r, me) for r in roots)

    def pick_place(self, kind, reading=frozenset(), overlap=frozenset()):
        """A place to change: not a read-only view, no view of it live, not moved (as the model sees)."""
        def safe(c):
            text, roots, how = c
            me = text if text.isidentifier() or how == "mbind" else None
            return how in ("own", "wview", "mitem", "mbind") and not self.conflict(roots, me) \
                and not any(self.is_moved(r) for r in roots) and not (roots & reading) and not self.anon

        ps = self.places(kind)
        if overlap:
            ps = [c for c in ps if c[1] & overlap]
            return self.pick(ps)[:2] if ps else None
        c = self.choose(ps, safe, lambda c: c[1])
        return (c[0], c[1]) if c else None

    def pick_owned(self, kind):
        def safe(c):
            text, l, path = c
            root = next(iter(l.roots))
            return not self.is_moved(root, path if path != "bind" else "") and \
                not self.conflict(l.roots, l.name) and (self.loop == 0 or l.depth == self.loop) and \
                not self.anon and (path != "bind" or l.owner_own) and \
                not (path not in ("", "bind") and l.kind in NO_CLONE)

        c = self.choose(self.owned(kind), safe, lambda c: c[1].roots)
        if not c:
            return None
        text, l, path = c
        self.moved.add((next(iter(l.roots)), "" if path == "bind" else path))
        return text, l

    # -- blocks
    def block(self, size, push=None, loop=False, focus=None):
        self.focus.append(focus or (self.focus[-1] if self.focus else frozenset()))
        self.scopes.append(list(push or []))
        hidden, self.hidden = self.hidden, self.hidden - {l.name for l in push or []}  # bound again here
        if loop:
            self.loop += 1
        # what the block binds (a match's binding, a loop's item, a narrowed optional) given beside a
        # change to its origin evaluated first, before another statement changes the ownership state:
        # a statement here and there asks it too rarely to find a hole in a short run
        lead = self.s_alias(push[0].name) if push and self.chance(LEAD) else None
        out = ([lead] if lead else []) + [s for s in (self.stmt(len(self.scopes)) for _ in range(size)) if s]
        if loop:
            self.loop -= 1
        self.hidden = hidden
        self.scopes.pop()
        self.focus.pop()
        # a move in a branch stays a move after it, as the checker counts it; a move in a loop body of
        # what was declared outside it the model calls unsafe (`pick_owned`)
        return out

    # -- statements
    def stmt(self, depth):
        table = [
            (10, self.s_decl), (6, self.s_view), (3, self.s_wview), (14, self.s_read), (12, self.s_change),
            (6, self.s_move), (3, self.s_replace), (10, self.s_two), (3, self.s_method), (2, self.s_try),
            (1, self.s_return), (8 if self.focus and self.focus[-1] else 2, self.s_alias), (4, self.s_handed),
        ]
        if depth < 4:
            table += [(4, self.s_if), (3, self.s_loop), (5, self.s_for), (5, self.s_match), (2, self.s_narrow),
                      (4, self.s_iter_anon), (2, self.s_iter_in), (3, self.s_callback), (3, self.s_tasks)]
        if self.loop:
            table += [(2, self.s_exit)]
        for _ in range(6):
            s = self.weighted(table)()
            if s:
                return s
        return None

    def s_decl(self, kind=None):
        kind = kind or self.pick(KINDS)
        if kind == "s" and self.chance(25):
            # `??` takes its optional (memory.md, a field of a new value)
            o = self.pick_owned("o")
            if o:
                name = self.fresh("x")
                self.add(Local(name, "s", "own", frozenset([name]), self.loop))
                return Stmt([f"var {name} = own {o[0]} ?? mk_s({self.k()})"], decl=name)
        name = self.fresh("x")
        self.add(Local(name, kind, "own", frozenset([name]), self.loop))
        return Stmt([f"var {name} = mk_{kind}({self.k()})"], decl=name)

    def s_view(self):
        kind = self.pick(("s", "s", "l", "n", "e", "d", "o"))
        if kind == "d":
            # a literal of views: a view of each place its parts lie in
            a, b = self.pick_source("s", False, True), self.pick_source("s", False, True)
            if not a or not b:
                return None
            text, roots = f"Duo{{ a: {a[0]}, b: {b[0]} }}", a[1] | b[1]
        else:
            src = self.pick_source(kind, fresh_ok=False)
            if not src:
                return None
            text, roots = src
        name = self.fresh("v")
        self.add(Local(name, kind, "view", roots, self.loop))
        return Stmt([f"let {name} = {text}"], decl=name)

    def s_wview(self):
        kind = self.pick(("s", "s", "n", "l", "e", "d"))
        if self.chance(30):
            p = self.pick_place("l")
            if not p:
                return None
            text, roots = f"slot(0, mut {p[0]})", p[1]
            kind = "s"
        else:
            p = self.pick_place(kind)
            if not p:
                return None
            text, roots = f"{p[0]}", p[1]
        name = self.fresh("w")
        self.add(Local(name, kind, "wview", roots, self.loop))
        st = Stmt([f"let {name} = mut {text}"], decl=name)
        return st

    def s_read(self):
        kind = self.some_kind(self.sources)
        if kind == "s" and self.chance(30):
            kind = self.pick(("s", "o"))
        src = self.pick_source(kind, fresh_ok=False)
        if not src:
            return None
        return Stmt([f"sink += rd_{kind}(sink, {src[0]})"])

    def s_change(self):
        kind = self.some_kind(self.places)
        if self.chance(15):
            # a whole new value for an owner; a moved one is usable again
            ls = [l for l in self.locals() if l.how == "own" and l.kind == kind and not self.anon]
            if ls:
                l = self.pick(ls)
                if not self.conflict(l.roots, l.name) or self.violate(10):
                    self.moved = {m for m in self.moved if m[0] != l.name}
                    return Stmt([f"{l.name} = mk_{kind}({self.k()})"])
        p = self.pick_place(kind)
        if not p:
            return None
        text, roots = p
        how = self.local_how(text)
        for l in self.locals():
            if l.name == text and l.how == "narrowed":
                l.dead = True
        opts = [f"sink += chg_{kind}(sink, mut {text})"]
        if kind == "l":
            opts += [f"{text}->push(mk_s({self.k()}))", f"{text}->push(mk_s({self.k()}))"]
            if self.chance(15):
                opts.append(f"{text}->clear()")
            o = self.pick_owned("s") if self.chance(40) else None
            if o:
                opts = [f"{text}->push(own {o[0]})"]
        for f in FIELDS.get(kind, ()):
            opts.append(f"{text}.{f} = mk_s({self.k()})")
        if kind == "e":
            opts.append(f"sink += {text}->reset(sink)")
        star = ".*" if how in ("wview", "mitem") else ""
        if kind == "o":
            opts.append(f"{text}{star} = null")
        if star or not text.isidentifier():
            opts.append(f"{text}{star} = mk_{kind}({self.k()})")
        return Stmt([self.pick(opts)])

    def local_how(self, name):
        for l in self.locals():
            if l.name == name:
                return l.how
        return ""

    def s_move(self):
        kind = self.some_kind(self.owned)
        o = self.pick_owned(kind)
        if not o:
            return None
        text, _ = o
        if kind == "s" and self.chance(40):
            # into a list: its storage owns it now
            p = self.pick_place("l")
            if p:
                return Stmt([f"{p[0]}->push(own {text})"])
        if self.chance(40):
            name = self.fresh("y")
            self.add(Local(name, kind, "own", frozenset([name]), self.loop))
            return Stmt([f"var {name} = own {text}"], decl=name)
        return Stmt([f"sink += take_{kind}(sink, own {text})"])

    def s_try(self):
        """`try` an error that comes one time in seven: what is live is dropped on the way out."""
        kind = self.some_kind(self.owned)
        o = self.pick_owned(kind)
        if not o:
            return None
        if self.chance(50):
            return Stmt([f"sink += rd_{kind}(sink, try maybe_{kind}(sink, own {o[0]}))"])
        name = self.fresh("y")
        self.add(Local(name, kind, "own", frozenset([name]), self.loop))
        return Stmt([f"var {name} = try maybe_{kind}(sink, own {o[0]})"], decl=name)

    def s_return(self):
        return Stmt([f"if flag(sink + {self.k()}) {{", "    return", "}"])

    def s_replace(self):
        kind = self.some_kind(self.places)
        p = self.pick_place(kind)
        if not p:
            return None
        if self.chance(30):
            q = self.pick_place(kind)
            if not q or (p[1] & q[1] and not self.chance(10)):
                return None
            if p[1] & q[1]:
                self.violations += 1
            return Stmt([f"mem::swap(mut {p[0]}, mut {q[0]})"])
        name = self.fresh("x")
        self.add(Local(name, kind, "own", frozenset([name]), self.loop))
        return Stmt([f"var {name} = mem::replace(mut {p[0]}, mk_{kind}({self.k()}))"], decl=name)

    def s_two(self):
        """One call given two arguments, one of them changed or taken (the same-call rules)."""
        a, b = self.pick(KINDS), self.pick(KINDS)
        form = self.pick(("mix", "both", "give", "pair"))
        if form == "pair":
            x, y = self.pick_source(a), self.pick_source(b)
            if not x or not y:
                return None
            return Stmt([f"sink += pair_{a}_{b}(sink, {x[0]}, {y[0]})"])
        if form == "give":
            o = self.pick_owned(a)
            y = self.pick_source(b)
            if not o or not y:
                return None
            return Stmt([f"sink += give_{a}_{b}(sink, own {o[0]}, {y[0]})"])
        # a view of the place changed, given beside it: the model calls it safe only when they don't meet
        y = self.pick_source(b)
        if not y:
            return None
        p = self.pick_place(a, overlap=y[1]) if y[1] and self.violate(25) else None
        if not p:
            p = self.pick_place(a)
            if not p or p[1] & y[1]:
                return None
        if form == "mix":
            return Stmt([f"sink += mix_{a}_{b}(sink, mut {p[0]}, {y[0]})"])
        return Stmt([f"sink += both_{b}_{a}(sink, {y[0]}, mut {p[0]})"])

    def s_alias(self, target=None):
        """One expression given a place and a view of it, the change first under the same-call rules:
        a read-only argument, a binding, an anonymous function's capture or a task's
        argument beside a `mut` or `->` of what it lies in; `target`: a view read from that local.
        Always a violation."""
        if self.violations >= self.cap or self.anon:
            return None
        near = self.focus[-1] if self.focus else frozenset()
        srcs = [(k, c) for k in KINDS for c in self.sources(k) if c[1] and (not near or c[1] & near or self.chance(20))]
        # mostly something that borrows (a view, a binding, an item): an owner beside itself is the
        # easy case (`same-value`), already in the matrix
        borrowed = [(k, c) for k, c in srcs if (c[3] == target if target else self.local_how(c[3]) in BORROWS)]
        if borrowed and (target or self.chance(70)):
            srcs = borrowed
        if not srcs:
            return None
        kb, y = self.pick(srcs)
        ps = [(k, c) for k in KINDS for c in self.places(k) if c[1] & y[1]]
        if not ps:
            return None
        ka, p = self.pick(ps)
        self.violations += 1
        forms = ["mix", "both", "expr", "after"]
        if ka == "e" and kb == "s":
            forms += ["method"] * 3
        if ka == "l":
            forms += ["apply_mut"] * 2
        if ka == "l" and kb == "s":
            forms += ["generic"]
        owner = p[0].split(".")[0]
        if self.local_how(owner) == "own" and p[0].count(".") <= 1 and "[" not in p[0] and ka not in NO_CLONE:
            forms += ["give"]
        if ka == kb and p[0] != y[0] and y[0].replace(".", "").replace("[", "").replace("]", "").isalnum() and \
                y[0] in [c[0] for c in self.places(kb)]:
            forms += ["swap"]
        forms += ["tasks"]
        form = self.pick(forms)
        if form == "after":
            return Stmt([f"sink += after_{kb}(sink, {y[0]}, chg_{ka}(sink, mut {p[0]}))"])
        if form == "generic":
            return Stmt([f"sink += gpush(sink, mut {p[0]}, {y[0]})"])
        if form == "give":
            return Stmt([f"sink += give_{ka}_{kb}(sink, own {p[0]}, {y[0]})"])
        if form == "swap":
            return Stmt([f"mem::swap(mut {p[0]}, mut {y[0]})"])
        if form == "mix":
            return Stmt([f"sink += mix_{ka}_{kb}(sink, mut {p[0]}, {y[0]})"])
        if form == "both":
            return Stmt([f"sink += both_{kb}_{ka}(sink, {y[0]}, mut {p[0]})"])
        if form == "expr":
            return Stmt([f"sink += chg_{ka}(sink, mut {p[0]}) + rd_{kb}(sink, {y[0]})"])
        if form == "method":
            return Stmt([f"sink += {p[0]}->reset_with({y[0]})"])
        if form == "apply_mut":
            return Stmt(["sink += apply_mut(", "    fn(j: u64) u64 {", f"        return j + rd_{kb}(0, {y[0]})",
                         "    },", f"    mut {p[0]},", ")"])
        self.tasks = True
        r1, r2 = self.fresh("r"), self.fresh("r")
        first, second = (f"work_{kb}(sink, {y[0]})", f"work_mut_{ka}(sink, mut {p[0]})")
        if ka == "e" and kb == "s" and self.chance(50):
            first, second = second, f"{p[0]}->reset_with({y[0]})"
            first = None
        spawns = ([Stmt([f"{r1} = spawn {first}"])] if first else []) + [Stmt([f"{r2} = spawn {second}"])]
        decls = [Stmt([f"let {r}: u64"], decl=r, scrub=False) for r in ((r1, r2) if first else (r2,))]
        return Group(decls + [Stmt(["taskgroup (io) {"], [(spawns, 1, ["}"])])] +
                     [Stmt([f"sink += {r}"]) for r in ((r1, r2) if first else (r2,))])

    def s_handed(self):
        """One call given a place a call hands out with `mut` (`slot(0, mut xs)`, `m->at(0)`, plain
        data's `c->at(0)`) or a writable `let` of one, and a later argument that moves, changes or reads its origin,
        or a writable `let` of one written whole, `w.* += take_c(sink,
        own c)`, whose value does; or the place found through a writable `let` of its root, maybe of
        another (`let w = mut xs`, `let w2 = mut w`), beside a later read or `mut` through it. A
        read is valid; a move or a change is a violation."""
        if self.anon:
            return None
        if self.chance(12):
            return self.s_handed_fields()
        cands = []  # (kind of the place, text, the local it lies in, a writable `let`)
        for k, make in (("l", lambda t: [("s", f"slot(0, mut {t})")]),
                        ("c", lambda t: [("u", f"{t}->at({self.r.below(2)})")]),
                        ("m", lambda t: [("s", f"{t}->at({self.r.below(2)})")])):
            for text, roots, how in self.places(k):
                if text.isidentifier() and how in ("own", "wview", "mitem", "mbind"):
                    cands += [(pk, t, text, False) for pk, t in make(text)]
        for l in self.locals():
            if l.how == "wview" and l.kind == "s" and len(l.roots) == 1:
                cands.append(("s", l.name, next(iter(l.roots)), True))
        cands = [c for c in cands if not self.conflict({c[2]}, c[1] if c[3] else c[2]) and not self.is_moved(c[2])]
        if not cands:
            return None
        pk, place, root, named = self.pick(cands)
        rl = next((l for l in self.locals() if l.name == root), None)
        if rl is None or rl.how == "hold":
            return None
        # Reach the place through a chain of writable names. A read through
        # that chain can overlap the destination; a write cannot.
        if not named and self.chance(35):
            via, lets = root, []
            for _ in range(1 + self.chance(40)):
                w = self.fresh("w")
                lets.append(f"let {w} = mut {via}")
                via = w
            place = re.sub(rf"\b{root}\b", via, place, count=1)
            x = f"rd_{rl.kind}(sink, {via})"
            if self.violations < self.cap and self.chance(70):
                x = f"chg_{rl.kind}(sink, mut {via})"
                self.violations += 1
                # Cover a change through the writable name followed by
                # a whole-place write through a narrower borrow.
                if self.chance(40):
                    s = self.fresh("s")
                    write = f"{s}.* += 1" if pk == "u" else f'{s}.* = "${{LONG}} ${{{s}}}"'
                    return Stmt(lets + [f"let {s}: mut {'u64' if pk == 'u' else 'String'} = mut {place}",
                                        f"sink += {x}", write])
            return Stmt(lets + [f"sink += put_{pk}(sink, mut {place}, {x})"])
        later = []
        if not named:
            later.append(f"rd_{rl.kind}(sink, {root})")  # read where the place is found: valid
        if self.violations < self.cap:
            if rl.how == "own" and (self.loop == 0 or rl.depth == self.loop):
                later += [f"take_{rl.kind}(sink, own {root})"] * 2
            later.append(f"chg_{rl.kind}(sink, mut {root})")
        if not later:
            return None
        x = self.pick(later)
        if not x.startswith("rd_"):
            self.violations += 1
            if x.startswith("take_"):
                self.moved.add((root, ""))
        # a writable `let` written whole once the value that moves or changes its root is worked out
        if not x.startswith("rd_") and self.chance(40):
            w = place if named else self.fresh("w")
            write = f"{w}.* += {x}" if pk == "u" else f'{w}.* = "${{LONG}} ${{{x}}}"'
            return Stmt(([] if named else [f"let {w} = mut {place}"]) + [write])
        return Stmt([f"sink += put_{pk}(sink, mut {place}, {x})"])

    def s_handed_fields(self):
        """Finding a place and growing a sibling list through names is valid, in one call or
        with a writable `let` of the place used after the growth. Growing the same list is a
        violation, just as through a direct place."""
        p = self.fresh("lists")
        overlap = self.violations < self.cap and self.chance(50)
        self.violations += int(overlap)
        let_form, s = self.chance(50), self.fresh("s")

        def use(place, grown):
            if let_form:
                return [f"let {s}: mut String = mut slot(0, mut {place})", f"sink += chg_l(sink, mut {grown})",
                        f'{s}.* = "${{LONG}} ${{{s}}}"']
            return [f"sink += put_s(sink, mut slot(0, mut {place}), chg_l(sink, mut {grown}))"]
        if self.chance(50):
            return Stmt([f"var {p} = ListCase.Both{{ a: mk_l(sink), b: mk_l(sink) }}",
                         f"match {p} {{", "    ListCase.Both => {"],
                        [([Stmt(use(f"{p}.a", f"{p}.{'a' if overlap else 'b'}"))],
                          2, ["    }", "    _ => {}", "}"])])
        lines = [f"var {p} = Lists{{ a: mk_l(sink), b: mk_l(sink) }}"]
        for _ in range(1 + self.chance(40)):
            w = self.fresh("w")
            lines.append(f"let {w}: mut Lists = mut {p}")
            p = w
        other = "a" if overlap else "b"
        return Stmt(lines + use(f"{p}.a", f"{p}.{other}"))

    def s_method(self):
        """`e->reset_with(s)`: a method on a `mut` E given a string, maybe a view into it."""
        y = self.pick_source("s")
        if not y:
            return None
        p = self.pick_place("e", overlap=y[1]) if y[1] and self.violate(40) else None
        if not p:
            p = self.pick_place("e")
            if not p or p[1] & y[1]:
                return None
        return Stmt([f"sink += {p[0]}->reset_with({y[0]})"])

    def s_if(self):
        then = self.block(1 + self.r.below(3))
        if not then:
            return None
        tail = ["}"]
        blocks = [(then, 1, tail)]
        if self.chance(40):
            els = self.block(1 + self.r.below(2))
            blocks = [(then, 1, ["} else {"]), (els, 1, ["}"])]
        return Stmt([f"if flag(sink) {{"], blocks)

    def s_loop(self):
        body = self.block(1 + self.r.below(3), loop=True)
        return Stmt([f"for _ in 0..<{1 + self.r.below(3)} {{"], [(body, 1, ["}"])])

    def s_exit(self):
        word = self.pick(("break", "continue", "break"))
        return Stmt([f"if flag(sink + {self.k()}) {{", f"    {word}", "}"])

    def s_for(self):
        if self.chance(50):
            p = self.pick_place("l")
            if not p:
                return None
            name = self.fresh("y")
            body = self.block(1 + self.r.below(3), [Local(name, "s", "mitem", p[1], self.loop + 1)], loop=True,
                              focus=p[1])
            if self.chance(60):
                body.insert(self.r.below(len(body) + 1), Stmt([f"{name}.* = mk_s({self.k()})"]))
            return Stmt([f"for {name} in mut {p[0]} {{"], [(body, 1, ["}"])], item=name)
        src = self.pick_source("l", fresh_ok=False)
        if not src:
            return None
        name = self.fresh("y")
        body = self.block(1 + self.r.below(3), [Local(name, "s", "view", src[1], self.loop + 1)], loop=True,
                          focus=src[1])
        return Stmt([f"for {name} in {src[0]} {{"], [(body, 1, ["}"])], item=name)

    def s_match(self):
        name = self.fresh("b")
        kind = self.pick(("e", "e", "f"))
        bk, field, arms = {"e": ("s", "s", ("E.A", "E.B")), "f": ("n", "n", ("F.G", "F.H"))}[kind]
        mut = self.chance(35)
        # If there is nothing to match, try introducing a subject.
        new = None
        if not (self.pick_place(kind) if mut else self.pick_source(kind, fresh_ok=False)) and self.chance(60):
            new = self.s_decl(kind)
        src = self.pick_place(kind) if mut else self.pick_source(kind, fresh_ok=False)
        if not src:
            return new
        subject, roots = src
        prefix = []
        if not re.fullmatch(r"\w+(?:\.\w+)*", subject):
            prefix.append(f"let {name}: {'mut ' if mut else ''}{kind.upper()} = {'mut ' if mut else ''}{subject}")
            subject = name
        projected = f"{subject}.{field}"
        bl = Local(projected, bk, "mbind" if mut else "bind", roots, self.loop)
        bl.owner_own = subject.isidentifier() and self.local_how(subject) == "own" and \
            any(l.name == subject and l.depth == self.loop for l in self.locals())
        arm = self.block(1 + self.r.below(3), [bl], focus=bl.roots)
        if mut and (prefix or self.chance(60)):
            arm.insert(self.r.below(len(arm) + 1), Stmt([f"sink += chg_{bk}(sink, mut {projected})"]))
        # the other arm narrows the subject to the other variant: an enclosing arm's fields of it are gone
        hidden, self.hidden = self.hidden, self.hidden | {l.name for l in self.locals()
                                                          if l.name.startswith(f"{subject}.")}
        other = self.block(self.r.below(2))
        self.hidden = hidden
        st = Stmt(prefix + [f"match {subject} {{", f"    {arms[0]} => {{"],
                  [(arm, 2, ["    }", f"    {arms[1]} => {{"]), (other, 2, ["    }", "}"])])
        return Group([new, st]) if new else st

    def s_narrow(self):
        ls = [l for l in self.locals() if l.kind == "o" and l.how in ("own", "view")
              and not any(self.is_moved(r) for r in l.roots)]
        if not ls:
            return None
        l = self.pick(ls)
        # a view narrowed (`m.get(0)`'s) stays a view of what it lies in
        how = "narrowed" if l.how == "own" else "nview"
        body = self.block(1 + self.r.below(3), [Local(l.name, "s", how, l.roots, self.loop)], focus=l.roots)
        return Stmt([f"if {l.name} != null {{"], [(body, 1, ["}"])])

    def anon_fn(self):
        """`fn(j: u64) u64 { return j + rd_T(0, <a capture>) }`; the reads it captures."""
        kind = self.some_kind(self.sources)
        self.anon = True
        src = self.pick_source(kind, fresh_ok=False)
        self.anon = False
        if not src:
            return None
        return [f"fn(j: u64) u64 {{", f"    return j + rd_{kind}(0, {src[0]})", "}"], src[1]

    def s_iter_anon(self):
        f = self.anon_fn()
        if not f:
            return None
        lines, roots = f
        name = self.fresh("k")
        self.scopes.append([Local(f"_cap{self.n}", "s", "hold", roots, self.loop)])  # held for the loop
        body = self.block(1 + self.r.below(3), loop=True, focus=roots)
        self.scopes.pop()
        body.append(Stmt([f"sink += {name}"]))
        head = [f"for {name} in twice("] + ["    " + l for l in lines[:-1]] + ["    },", f"    {self.k()},", ") {"]
        return Stmt(head, [(body, 1, ["}"])])

    def s_iter_in(self):
        src = self.pick_source("l", fresh_ok=False)
        if not src:
            return None
        name = self.fresh("y")
        self.scopes.append([Local(f"_rcv{self.n}", "l", "hold", src[1], self.loop)])  # the receiver, held
        body = self.block(1 + self.r.below(3), [Local(name, "s", "view", src[1], self.loop + 1)], loop=True,
                          focus=src[1])
        self.scopes.pop()
        return Stmt([f"for {name} in items(0, {src[0]}) {{"], [(body, 1, ["}"])], item=name)

    def s_callback(self):
        f = self.anon_fn()
        if not f:
            return None
        lines, roots = f
        if self.chance(40):
            p = self.pick_place("l", reading=roots)
            if not p:
                return None
            arg = f"mut {p[0]}"
            call = "apply_mut"
        else:
            arg, call = "sink", "apply"
        head = [f"sink += {call}("] + ["    " + l for l in lines[:-1]] + ["    },", f"    {arg},", ")"]
        return Stmt(head)

    def s_tasks(self):
        """A `taskgroup` of one to three tasks, each reading or changing what it is given; now and
        then two that meet, one changing what the other reads (`borrowed-by-task`)."""
        self.tasks = True
        decls, spawns, after = [], [], []
        given = []  # (roots, writes) of each task so far
        for _ in range(1 + self.r.below(3)):
            r = self.fresh("r")
            kind = self.pick(KINDS)
            seen = frozenset().union(*(g[0] for g in given))
            if self.chance(40):
                p = self.pick_place(kind, overlap=seen) if seen and self.violate(30) else None
                if not p:
                    p = self.pick_place(kind)
                    if not p or p[1] & seen:
                        continue
                call = f"work_mut_{kind}(sink, mut {p[0]})"
                if kind == "e" and self.chance(50):
                    y = self.pick_source("s", fresh_ok=False)
                    if not y:
                        continue
                    # The text is read by a task too: it may meet this one's place or an earlier task's.
                    written = p[1].union(*(g[0] for g in given if g[1]))
                    if written & y[1] and not self.violate(50):
                        continue
                    given.append((y[1], False))
                    call = f"{p[0]}->reset_with({y[0]})"
                given.append((p[1], True))
            else:
                y = self.pick_source(kind, fresh_ok=False)
                if not y:
                    continue
                if any(g[1] and g[0] & y[1] for g in given) and not self.violate(50):
                    continue
                given.append((y[1], False))
                call = f"work_{kind}(sink, {y[0]})"
            decls.append(Stmt([f"let {r}: u64"], decl=r, scrub=False))
            spawns.append(Stmt([f"{r} = spawn {call}"]))
            after.append(Stmt([f"sink += {r}"]))
        if not spawns:
            return None
        return Group(decls + [Stmt(["taskgroup (io) {"], [(spawns, 1, ["}"])])] + after)


def Group(stmts):
    """Several statements as one (a unit for the minimiser)."""
    return Stmt([], [(stmts, 0, [])])


def program(seed):
    g = Gen(seed)
    size = 4 + g.r.below(10)
    body = [s for s in (g.stmt(1) for _ in range(size)) if s]
    # a body whose every line is left out (nothing read what it declared) asks nothing: go on
    while render(Prog(body)).split('test "p"')[1].count("\n") < 8 and len(body) < 40:
        body += [s for s in (g.stmt(1) for _ in range(4)) if s]
    return Prog(body, g.violations, g.tasks)


def source(seed):
    return render(program(seed))


# ---------------------------------------------------------------------------------------------
# Checking and running

SAN = re.compile(r"(AddressSanitizer|LeakSanitizer|ThreadSanitizer|UndefinedBehaviorSanitizer|MemorySanitizer)"
                 r"[: ]+(?:detected )?(?:SEGV|[a-zA-Z-]+)")
SAN_KIND = re.compile(r"ERROR: (AddressSanitizer|LeakSanitizer|UndefinedBehaviorSanitizer): ([a-zA-Z-]+)|"
                      r"WARNING: ThreadSanitizer: ([a-z -]+?) \(|runtime error: ([a-z -]+)")
# The checking heap's reports (runtime/core/checked_heap.h): its end-of-test check, and the panics it raises
# for a bad free, resize or access. Each is a finding, whatever else the test printed (a `try` error,
# a panic): the kind is what the report says, less sizes, sites and addresses.
HEAP = re.compile(r"^\s*(?:panic: )?(heap check: [a-z ]+|double free|resize of freed memory|"
                  r"write to freed memory|read or write of freed memory|can't protect a freed block|"
                  r"\w+ of .*which is no block the heap gave out)", re.M)
# `kova test`'s native decline (status 125): the reason, then a tab and the test
DECLINES_SHOWN = 10  # the summary's most frequent decline reasons; results.tsv has every one


def call(argv, cwd, env, timeout):
    child = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, start_new_session=True)
    try:
        out, _ = child.communicate(timeout=timeout)
        return child.returncode, out.decode("utf-8", "replace")
    except BaseException as exc:
        signal_group(child.pid, signal.SIGKILL)
        out, _ = child.communicate()
        if not isinstance(exc, subprocess.TimeoutExpired):
            raise
        return None, out.decode("utf-8", "replace")


@dataclass
class Outcome:
    verdict: str        # accept | reject
    codes: str
    run: str            # pass | panic | <finding signature> | -
    finding: bool
    check_out: str = ""
    run_out: str = ""
    blocker: str = ""  # unsupported: the first native decline's reason


def classify(rc, out):
    """A run's signature, and whether it is a finding."""
    if rc is None:
        return "timeout", True
    m = SAN_KIND.search(out)
    if m:
        g = [x for x in m.groups() if x]
        if m.group(4):
            return "ubsan:" + m.group(4).strip().replace(" ", "-"), True
        if m.group(3):
            return "tsan:" + m.group(3).strip().replace(" ", "-"), True
        return f"{g[0]}:{g[1]}", True
    m = HEAP.search(out)
    if m:
        kind = "not-a-block" if m[1].endswith("gave out") else m[1].removeprefix("heap check: ")
        return "heap:" + re.sub(r"\W+", "-", kind.strip()), True
    if rc == 125 and blockers(out, 'test'):
        return "unsupported", False
    if rc == 0:
        return "pass", False
    if PANIC.search(out):
        return "panic", False
    if ERROR_LEFT_TEST.search(out):
        return "error", False
    if re.search(r"signal|SIGSEGV|SIGABRT|Segmentation|core dumped", out, re.I):
        return "signal", True
    if diagnostic_codes(out, "error"):
        return "check-error", False
    return f"exit{rc}", True


def check_and_run(kova, pkg, env, text, tasks):
    (pkg / FILE).write_text(text)
    rc, out = call([str(kova), "check", FILE], pkg, env, TIMEOUT)
    codes = sorted(diagnostic_codes(out, "error"))
    if rc != 0:
        # a rejection exits 1 with its codes; anything else (a timeout, a crash, even one after it
        # printed codes) is named too, so it is never read as an ownership verdict
        if rc != 1 or not codes:
            codes.append("timeout" if rc is None else f"signal{-rc}" if rc < 0 else f"exit{rc}")
        return Outcome("reject", ",".join(codes), "-", False, out)
    mode = [] if diagnostic_codes(out, "warning") else ["--release"]
    runs = ["--internal-checked-heap"]
    if tasks:
        runs.append("--sanitize=thread")
    sig, log, blocker = "pass", "", ""
    for route in runs:
        m = [*mode, route]
        rrc, rout = call([str(kova), "test", *m, FILE], pkg, env, TIMEOUT)
        log += f"$ kova test {' '.join(m)} {FILE}\n{rout}\n"
        s, bad = classify(rrc, rout)
        if bad:
            return Outcome("accept", "", s, True, out, log)
        if s == "unsupported" and not blocker:
            blocker = blockers(rout, 'test')[0][0]
        if s == "unsupported" or (s != "pass" and sig != "unsupported"):
            sig = s
    return Outcome("accept", "", sig, False, out, log, blocker)


def slips(o, violating):
    """The codes of a rejection that aren't ownership verdicts (`VERDICTS`), a check that timed
    out, crashed or exited other than 1 included: the program, not the rule it asks about, is wrong (a form the
    language removed, a name or type the generator got wrong), so it is a generator bug, never a pass. What the checker
    can't decide, it refuses: no bug of the generator, and for a valid program one more `STRICT?`. `ALSO` says which other
    codes come of an ownership error; a valid program has none, so there they are slips."""
    codes = o.codes.split(",") if o.verdict == "reject" else []
    also = {c for c, alone in ALSO.items() if violating and (alone or not VERDICTS.isdisjoint(codes))}
    return [c for c in codes if c not in VERDICTS and c != UNDECIDED and c not in also]


def minimise(prog, still):
    """Delete statements and unwrap blocks while `still(prog)` holds; bounded."""
    budget = [200]

    def attempt(body):
        if budget[0] <= 0:
            return False
        budget[0] -= 1
        return still(Prog(body, prog.violations, prog.tasks))

    body = prog.body
    progress = True
    while progress and budget[0] > 0:
        progress = False
        for s in list(walk(body)):
            trial = prune(body, {id(s)})
            if trial != body and attempt(trial):
                body, progress = trial, True
                break
            if s.blocks:
                for b, _, _ in s.blocks:
                    trial = replace(body, s, b)
                    if attempt(trial):
                        body, progress = trial, True
                        break
                if progress:
                    break
    return Prog(body, prog.violations, prog.tasks)


def replace(stmts, old, new):
    out = []
    for s in stmts:
        if s is old:
            out += new
            continue
        if s.blocks:
            s = Stmt(s.head, [(replace(b, old, new), i, t) for b, i, t in s.blocks], s.decl, s.scrub, s.item)
        out.append(s)
    return out


class Scratch:
    """A /var/tmp work directory: a package per worker, TMPDIR and the kova caches; deleted at exit."""

    def __init__(self):
        self.root = Path(tempfile.mkdtemp(prefix="kova-fuzz-", dir="/var/tmp"))
        (self.root / "tmp").mkdir()
        self.env = dict(os.environ, TMPDIR=str(self.root / "tmp"), XDG_CACHE_HOME=str(self.root / "cache"))
        self.free = []
        self.lock = threading.Lock()
        self.count = 0

    def take(self):
        with self.lock:
            if self.free:
                return self.free.pop()
            self.count += 1
            p = self.root / f"w{self.count}"
            p.mkdir()
            return p

    def give(self, p):
        for f in p.iterdir():
            if f.name != FILE:
                shutil.rmtree(f) if f.is_dir() else f.unlink()
        with self.lock:
            self.free.append(p)

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)


def fuzz_one(kova, scratch, seed):
    prog = program(seed)
    pkg = scratch.take()
    try:
        o = check_and_run(kova, pkg, scratch.env, render(prog), prog.tasks)
    finally:
        scratch.give(pkg)
    return seed, prog, o


def report(kova, scratch, out_dir, seed, prog, o):
    """Saves a finding: the program, its outputs, and a minimised program with the same signature."""
    d = out_dir / f"seed-{seed}"
    if d.exists():
        shutil.rmtree(d)
    d.mkdir(parents=True)
    (d / FILE).write_text(render(prog))
    (d / "check.out").write_text(o.check_out)
    (d / "run.out").write_text(o.run_out)
    pkg = scratch.take()
    last = [o]

    def still(p):
        t = check_and_run(kova, pkg, scratch.env, render(p), p.tasks)
        if t.finding and t.run == o.run:
            last[0] = t
            return True
        return False

    try:
        small = minimise(prog, still)
    finally:
        scratch.give(pkg)
    mini = d / "minimised"
    mini.mkdir()
    (mini / FILE).write_text(render(small))
    (mini / "run.out").write_text(last[0].run_out)
    (d / "finding.txt").write_text(f"seed {seed}: {o.run}\ngenerator {STAMP}\nreplay: fuzz.py replay {seed}\n")
    return d


def seed_range(value):
    m = re.fullmatch(r"([0-9]+)\.\.([0-9]+)", value)
    if not m or int(m.group(1)) > int(m.group(2)):
        raise argparse.ArgumentTypeError("expected an inclusive, ascending range A..B")
    return range(int(m.group(1)), int(m.group(2)) + 1)


def cmd_run(a):
    kova = Path(a.kova).resolve(strict=True)
    out_dir = Path(a.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    no_core_dumps()
    seeds = a.seeds if a.seeds else range(a.start, a.start + 10 ** 9)
    deadline = time.monotonic() + a.minutes * 60 if a.minutes else None
    scratch = Scratch()
    t0, c0 = time.monotonic(), resource.getrusage(resource.RUSAGE_CHILDREN)
    rows, findings, done = [], [], []
    stop = threading.Event()
    lock = threading.Lock()
    it = iter(seeds)

    def worker():
        while not stop.is_set():
            with lock:
                if deadline and time.monotonic() > deadline:
                    return
                seed = next(it, None)
            if seed is None:
                return
            seed, prog, o = fuzz_one(kova, scratch, seed)
            model = "valid" if prog.violations == 0 else "violating"
            cls = ("FINDING" if o.finding else "UNSUPPORTED" if o.run == "unsupported" else
                   "SLIP" if slips(o, prog.violations != 0) else "ok" if o.verdict == "accept" or model != "valid" else "STRICT?")
            with lock:
                done.append(seed)
                rows.append((seed, model, o.verdict, o.codes, o.run, cls, o.blocker))
                if len(rows) % 100 == 0:
                    acc = sum(1 for r in rows if r[2] == "accept")
                    print(f"  {len(rows)} programs, {acc} accepted, {len(findings)} findings", file=sys.stderr,
                          flush=True)
            if o.finding:
                d = report(kova, scratch, out_dir, seed, prog, o)
                with lock:
                    findings.append((seed, o.run, d))
                print(f"fuzz: seed {seed}: {o.run}; saved {d}", flush=True)

    # SIGINT or SIGTERM: take no more seeds, finish those started, and report them (the seeds taken
    # are in order, so what ran is one range and the next run starts after it)
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.set())
    try:
        with cf.ThreadPoolExecutor(a.j) as ex:
            for f in [ex.submit(worker) for _ in range(a.j)]:
                f.result()
    finally:
        scratch.close()
    c1 = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = (c1.ru_utime - c0.ru_utime) + (c1.ru_stime - c0.ru_stime)
    rows.sort()
    with open(out_dir / "results.tsv", "w") as f:
        f.write("seed\tmodel\tverdict\tcodes\trun\tclass\tblocker\n")
        for r in rows:
            f.write("\t".join(map(str, r)) + "\n")
    acc = sum(1 for r in rows if r[2] == "accept")
    runs = {}
    for r in rows:
        if r[2] == "accept":
            runs[r[4]] = runs.get(r[4], 0) + 1
    strict = {}
    for r in rows:
        if r[5] == "STRICT?":
            strict[r[3]] = strict.get(r[3], 0) + 1
    lo, hi = (min(done), max(done)) if done else (0, -1)
    print(f"fuzz: generator {STAMP}, seeds {lo}..{hi}: {len(rows)} programs, {acc} accepted ("
          + ", ".join(f"{k} {v}" for k, v in sorted(runs.items())) + f"), {len(findings)} findings; "
          f"{cpu:.0f} CPU-s, {time.monotonic() - t0:.0f} s wall", flush=True)
    if strict:
        print("fuzz: model-valid programs rejected (over-rejection samples): "
              + ", ".join(f"{k} {v}" for k, v in sorted(strict.items(), key=lambda kv: -kv[1])[:12]), flush=True)
    slipped = {}  # code: [count, first seed]
    for r in rows:
        if r[5] == "SLIP":
            for code in r[3].split(","):
                if code not in VERDICTS and code != UNDECIDED:
                    slipped.setdefault(code, [0, r[0]])[0] += 1
    if slipped:
        top = sorted(slipped.items(), key=lambda kv: (-kv[1][0], kv[1][1]))
        print(f"fuzz: no verdict (a generator bug, or a check that timed out or crashed): "
              f"{sum(r[5] == 'SLIP' for r in rows)} programs rejected for no ownership rule: " + ", ".join(f"{code} {n} (seed {seed})" for code, (n, seed) in top), flush=True)
    declines = {}  # reason: [count, first seed]; rows are sorted by seed
    for r in rows:
        if r[6]:
            declines.setdefault(r[6], [0, r[0]])[0] += 1
    if declines:
        print(f"fuzz: native declines (not findings): {runs['unsupported']} programs, {len(declines)} reasons"
              + (f", the top {DECLINES_SHOWN} below" if len(declines) > DECLINES_SHOWN else ""), flush=True)
        for reason, (n, seed) in sorted(declines.items(), key=lambda kv: (-kv[1][0], kv[1][1]))[:DECLINES_SHOWN]:
            print(f"fuzz: declined {n} (seed {seed}): {reason}", flush=True)
    valid = [r for r in rows if r[1] == "valid"]
    undecided = [r[0] for r in valid if r[2] == "reject" and UNDECIDED in r[3].split(",")]
    print(f"fuzz: given up as {UNDECIDED}: {len(undecided)} of {len(valid)} valid programs"
          + (f" (first seed {undecided[0]})" if undecided else ""), flush=True)
    failed = too_many_undecided(len(undecided), len(valid), sum(r[2] == "accept" for r in valid), UNDECIDED_LIMIT)
    if failed:
        print(f"fuzz: FAILED: {failed}", flush=True)
    if done:
        print(f"fuzz: the next run starts at --start {hi + 1}", flush=True)
    for seed, sig, d in sorted(findings):
        print(f"  seed {seed}: {sig}: {d}")
    return 1 if findings or failed else 3 if slipped else 2 if runs.get("unsupported") else 0


def cmd_replay(a):
    kova = Path(a.kova).resolve(strict=True)
    prog = program(a.seed)
    scratch = Scratch()
    try:
        pkg = scratch.take()
        text = render(prog)
        o = check_and_run(kova, pkg, scratch.env, text, prog.tasks)
        print(text)
        print(o.check_out)
        print(o.run_out)
        print(f"seed {a.seed}: {o.verdict} {o.codes} {o.run}{' FINDING' if o.finding else ''}")
        if slip := slips(o, prog.violations != 0):
            print(f"seed {a.seed}: no verdict: rejected with {', '.join(slip)}, no ownership rule (a generator bug, "
                  "or a check that timed out or crashed)")
        if o.finding and a.out:
            print(f"saved {report(kova, scratch, Path(a.out).resolve(), a.seed, prog, o)}")
        return 1 if o.finding else 3 if slip else 2 if o.run == "unsupported" else 0
    finally:
        scratch.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("show")
    s.add_argument("seed", type=int)
    r = sub.add_parser("run")
    r.add_argument("--seeds", type=seed_range)
    r.add_argument("--start", type=int, default=0, help="with --minutes: the first seed")
    r.add_argument("--minutes", type=float, default=0, help="stop taking seeds after this many wall minutes")
    r.add_argument("-j", type=int, default=2)
    r.add_argument("--kova", default=str(KOVA))
    r.add_argument("--out", default="fuzz-out")
    p = sub.add_parser("replay")
    p.add_argument("seed", type=int)
    p.add_argument("--kova", default=str(KOVA))
    p.add_argument("--out", default="", help="save a finding (and minimise it) here")
    a = ap.parse_args()
    if a.cmd == "show":
        sys.stdout.write(source(a.seed))
        return 0
    if a.cmd == "run":
        if not a.seeds and not a.minutes:
            ap.error("run needs --seeds or --minutes")
        return cmd_run(a)
    return cmd_replay(a)


if __name__ == "__main__":
    raise SystemExit(main())
