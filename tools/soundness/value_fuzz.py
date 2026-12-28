#!/usr/bin/env python3
"""Self-checking programs for the native backend: a wrong value fails, and so does a new decline.

Each seed writes a program whose expected values the generator computes itself, by running a model
of the program in Python, and asserts them: each unit builds a digest text of everything it
computed and the test compares it with `testing::expect(got == want)` (a `main`, when the program has one,
returns 1 on a mismatch). The axes are where native lowering declined valid programs before:

- loop source: a range, a `List` (with and without its index), a user `iterator` of text or of
  arrays of numbers, whose items are read in place and through a call that lends them, `String`'s
  `lines()`, `split(",")` and `bytes()`, a `Map`'s `entries()`, `values()` and `mut ->values()`,
  a `Set`'s `items()`; one loop or two nested, the inner one reading the outer item or not;
- what the loop body changes, of a local declared before it: a scalar, a `String`, a `?Rec` holding
  a `String` (a literal stored, or a local given with `own`), a `List` pushed, a `Map` put or
  merged through a writable `get`, a `Map` of lists through `->at`, a list indexed by the outer
  range's item, a `?mut u64` from `->get` live across the loop, a view compared with each item;
  a writable `get` used and finished before the loop;
- where it runs: the test's body, a function, `main`, inside `lock` or `lock mut` of a
  `std::Mutex` or `std::ReadWriteMutex` (the data and the targets in the locked state or not), or
  in a task group, items given to a spawned function, its result added or pushed, or a spawned
  function that takes a lock;
- view-returning std calls (`Map.get` of a scalar, `->at(k)->push`, `mut ->get`) in and out of
  `lock`;
- a view returned from inside a loop (`?String in x`, `?Rec in b` through a user iterator);
- vector operations in a loop (one seed in four): wrapping, bitwise and compares, on constants from
  before the loop or written in place, the item, earlier results, and one value as both operands;
- value types: `??u64`, `String!E` with a borrowed success and `try`, `?String!E` in `for let`,
  a `[]u64` view result, interfaces (read and `mut`), `for let` over `?Rec` pops.

A run checks and tests each program (`kova test --release --internal-checked-heap .`, again under
`--sanitize=thread` if it spawns, as development code if it has vectors, and `kova run --release .` if it has a `main`), and sorts it:

- pass: every assertion held;
- FINDING: a wrong value, a panic, a sanitizer or checking-heap report, a signal, a timeout, or a
  native decline whose reason no program in `declines/` records (`declines/*/decline.txt`; a
  reason that names an iterator kind, `user iterator: …`, matches it for every kind): each
  is saved under `OUT/findings/<signature>/seed-N/` with the run's output and a program minimised
  to the same signature, the first of each signature only;
- declined (known): every declined test declined for a reason a program in `declines/` records,
  so each has a repro, and no sanitizer or heap report came with it;
- SLIP: `kova` rejected the program, or a release build failed on a warning: the generator wrote
  a program the language doesn't accept, or the checker refused a valid one; either needs a look.

    value_fuzz.py show SEED                      print the program of SEED
    value_fuzz.py run [--seeds A..B | --minutes M] [--start N] [-j 2] [--kova PATH] [--out DIR]
    value_fuzz.py replay SEED [--kova PATH] [--out DIR]
    value_fuzz.py declines [--kova PATH] [-j 2]  run the decline set (below)

Exit status of `run` and `replay`: 1 for a finding, and for a `run` in which the checker gave up on more
programs than `UNDECIDED_LIMIT` or accepted none; else 3 for a slip; else 2 if a program declined
with a known reason; else 0. `run` prints one line per finding as found, then a summary: programs,
passes, declines by reason (count, lowest seed), findings by signature, slips, CPU seconds of every
child, the seed range, and `value-fuzz: the next run starts at --start N`. A seed replays exactly
with the generator that wrote it (the summary names its hash). Scratch is a `mktemp -d` under
/var/tmp, deleted at exit.

`declines/` holds the valid programs the native backend declines today, each a package or a
standalone test target whose `decline.txt` records the reason; its tests assert their values, as a case does. `declines` runs
each with `kova test --release`: a program that declines with its recorded reason is a known gap;
one that now passes belongs in `tests/cases/` (move it, without `decline.txt`); one that declines
for another reason (a fix that exposed the next gap, or a new one) needs its `decline.txt`
rewritten; a wrong value or a crash is a finding. Exit 1 for any of the last three, else 0. A new
reason the generator finds gets a minimised program here, which makes it known.

`--route NAME` (repeatable) picks how `kova` builds each program (`ROUTES`: the flags given to
every `test` and `run`); each route checks the same assertions, and results.tsv has a row per seed
and route.
"""

import argparse
import concurrent.futures as cf
from dataclasses import dataclass, field, replace
import hashlib
import inspect
import json
import os
from pathlib import Path
import re
import resource
import shutil
import signal
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from dev_compiler import KOVA  # noqa: E402
from difftest import Random  # noqa: E402  SplitMix64: the seed-to-source mapping needs no Python RNG
from driver import UNDECIDED, too_many_undecided  # noqa: E402
from fuzz import call, classify, HEAP, SAN_KIND  # noqa: E402
from kova_output import PANIC, blockers, diagnostic_codes  # noqa: E402
from no_core_dumps import no_core_dumps  # noqa: E402

DECLINES = HERE / "declines"
STAMP = hashlib.sha256(Path(__file__).read_bytes() + inspect.getsource(Random).encode()).hexdigest()[:12]
TIMEOUT = 60
# The share of the programs that the checker may give up on, all of them valid. Measured: 0 of 1,000, seeds 0..999, 2026-12-22.
UNDECIDED_LIMIT = 0.01
# How each program is built: the flags given to every `kova test` and `kova run`.
ROUTES = {"default": ()}

# ---------------------------------------------------------------------------------------------
# Data: the inputs a unit reads, chosen per unit


def words(r, n, alphabet="abc", most=3):
    return ["".join(r.pick(alphabet) for _ in range(r.below(most + 1))) for _ in range(n)]


def lit(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def lines_of(text):
    """`String.lines()`: ended by `\\n`; a final end starts no empty line."""
    out = text.split("\n")
    return out[:-1] if out[-1] == "" else out


@dataclass
class Data:
    text: str
    csv: str
    xs: list
    ring: list
    head: int
    m: dict
    set: list
    n: int

    @staticmethod
    def make(r):
        ws = words(r, 1 + r.below(5))
        text = "\n".join(ws) + ("\n" if r.below(2) else "")
        ring = [w or "z" for w in words(r, 1 + r.below(4))]
        keys = list(dict.fromkeys(words(r, r.below(5))))
        return Data(text=text, csv=",".join(words(r, 1 + r.below(4))), xs=words(r, 1 + r.below(4)),
                    ring=ring, head=r.below(len(ring)), m={k: 1 + r.below(9) for k in keys},
                    set=list(dict.fromkeys(words(r, r.below(5)))), n=r.below(4))


# The Kova type of each datum as a parameter, and how a test builds it.
DATA_TYPE = {"text": "String", "csv": "String", "xs": "List<String>", "ring": "Ring", "m": "Map<String, u64>",
             "set": "Set<String>", "n": "usize", "grid": "Grid"}


def rows(d):
    """The items of `Grid.rows()`, arrays of numbers."""
    return [d.n, d.head + 5], [d.head + 2, d.n + 7]


def build(name, d, changed=False):
    """The test's lines that bind `name`, and the expression a state literal takes it by."""
    if name in ("text", "csv"):
        return [f"let {name}: String = {lit(getattr(d, name))}"], f"own {name}"
    if name == "xs":
        return [f"let xs = List<String>.from([{', '.join(map(lit, d.xs))}])"], "own xs"
    if name == "ring":
        return [f"let ring = Ring{{ slots: List<String>.from([{', '.join(map(lit, d.ring))}]), head: {d.head} }}"], \
            "own ring"
    if name == "m":
        return [f"{'var' if d.m or changed else 'let'} m = Map<String, u64>.new()"] \
            + [f"m->put({lit(k)}, {v})" for k, v in d.m.items()], "own m"
    if name == "set":
        return [f"{'var' if d.set else 'let'} set = Set<String>.new()"] + [f"set->add({lit(k)})" for k in d.set], "own set"
    if name == "n":
        return [f"let n: usize = {d.n}"], "n"
    if name == "grid":
        a, b = rows(d)
        return [f"let grid = Grid{{ a: {a}, b: {b} }}"], "grid"
    raise KeyError(name)


DECLS = {
    "Rec": "struct Rec {\n    name: String,\n    n: u64,\n}\n",
    "Ring": "struct Ring {\n    slots: List<String>,\n    head: usize,\n}\n\n"
            "iterator (r: Ring).each() String in r {\n    for i in 0..<r.slots.len() {\n"
            "        yield r.slots[(r.head + i) % r.slots.len()]\n    }\n}\n",
    "Grid": "struct Grid {\n    a: [2]u64,\n    b: [2]u64,\n}\n\n"
            "iterator (g: Grid).rows() [2]u64 in g {\n    yield g.a\n    yield same(g.b)\n}\n\n"
            "fn same<T>(x: T) T in x {\n    return x\n}\n",
    "weigh": "fn weigh(s: String, k: u64) u64 {\n    return u64(s.len()) * 3 + k\n}\n",
    "Tally": "struct Tally {\n    total: u64,\n}\n\n"
             "fn record(t: std::Mutex<Tally>, k: u64) {\n    lock mut t {\n        t.total += k * k\n    }\n}\n",
    "Bag": "struct Bag {\n    items: List<Rec>,\n}\n",
    "BagIter": "iterator (b: Bag).each() Rec in b {\n    for r in b.items {\n        if r.n > 0 {\n"
           "            yield r\n        }\n    }\n}\n",
}

# ---------------------------------------------------------------------------------------------
# Loop sources: what a loop reads, its head, and its items' facets: `s` a String expression (or
# None), `k` a u64 expression; the model's items are (s, k) pairs, `k` a function of the model's
# state for a writable loop.

SOURCES = {
    # name: (datum, head, weight)
    "range": ("n", "for {v} in 0..<{d}", 6),
    "list": ("xs", "for {v} in {d}", 8),
    "list_i": ("xs", "for {i}, {v} in {d}", 4),
    "useriter": ("ring", "for {v} in {d}.each()", 10),
    "arrays": ("grid", "for {v} in {d}.rows()", 4),
    "lines": ("text", "for {v} in {d}.lines()", 10),
    "split": ("csv", "for {v} in {d}.split(\",\")", 6),
    "bytes": ("text", "for {v} in {d}.bytes()", 4),
    "entries": ("m", "for {v} in {d}.entries()", 10),
    "values": ("m", "for {v} in {d}.values()", 6),
    "set": ("set", "for {v} in {d}.items()", 6),
    "mvalues": ("m", "for {v} in mut {d}->values()", 3),
}
STRING_SOURCES = ("list", "list_i", "useriter", "lines", "split", "entries", "set")


def facets(src, v, i):
    """The Kova expressions of an item's String (None if it has none) and u64."""
    return {
        "range": (None, f"u64({v})"), "list": (v, f"u64({v}.len())"), "list_i": (v, f"u64({i})"),
        "useriter": (v, f"u64({v}.len())"), "lines": (v, f"u64({v}.len())"), "split": (v, f"u64({v}.len())"),
        "arrays": (None, f"(same({v})[0] + {v}[1])"),
        "bytes": (None, f"u64({v})"), "entries": (f"{v}.key", f"{v}.value"), "values": (None, v),
        "set": (v, f"u64({v}.len())"), "mvalues": (None, v),
    }[src]


@dataclass
class Item:
    s: object       # str or None
    k: object       # int, or a function of the model for a writable loop's item
    key: object = None

    def num(self, env):
        return self.k(env) if callable(self.k) else self.k


def items(src, d):
    if src == "range":
        return [Item(None, i) for i in range(d.n)]
    if src in ("list", "useriter", "lines", "split", "set"):
        h = d.head % len(d.ring)    # `Ring.each` reads its slots from `head` modulo their count
        seq = {"list": d.xs, "useriter": d.ring[h:] + d.ring[:h], "lines": lines_of(d.text),
               "split": d.csv.split(","), "set": d.set}[src]
        return [Item(s, len(s)) for s in seq]
    if src == "list_i":
        return [Item(s, i) for i, s in enumerate(d.xs)]
    if src == "arrays":
        return [Item(None, sum(row)) for row in rows(d)]
    if src == "bytes":
        return [Item(None, b) for b in d.text.encode()]
    if src == "entries":
        return [Item(k, v) for k, v in d.m.items()]
    if src == "values":
        return [Item(None, v) for v in d.m.values()]
    if src == "mvalues":
        return [Item(None, (lambda env, k=k: env["m"][k]), k) for k in d.m]
    raise KeyError(src)


# ---------------------------------------------------------------------------------------------
# Targets: locals a loop changes, each with its declaration, its digest and its model

TARGETS = {
    # name: (type, initial Kova value, may live in locked state, initial model value)
    "acc": ("u64", "0", True, 0),
    "txt": ("String", '""', True, ""),
    "best": ("?Rec", "null", True, None),
    "out": ("List<String>", "List<String>.new()", True, []),
    "nums": ("List<u64>", "List<u64>.new()", True, []),
    "counts": ("Map<String, u64>", "Map<String, u64>.new()", True, {}),
    "lists": ("Map<String, List<u64>>", "Map<String, List<u64>>.new()", True, {}),
    "tally": ("List<u64>", None, False, None),
    "hits": ("Map<String, u64>", None, False, {"hits": 0}),
    "tasks": ("std::Mutex<Tally>", None, False, 0),
}
TARGET_ORDER = tuple(TARGETS)


def digest_lines(name, ref):
    """Kova lines appending target `name`, read as `ref`, to the digest `d`."""
    if name in ("acc", "txt"):
        return [f'd->append("{name}=${{{ref}}};")']
    if name == "best":
        return [f"if {ref} == null {{", '    d->append("best=none;")', "} else {",
                f'    d->append("best=${{{ref}.name}}/${{{ref}.n}};")', "}"]
    if name in ("out", "nums", "tally"):
        return [f'd->append("{name}=")', f"for z in {ref} {{", '    d->append("${z},")', "}", 'd->append(";")']
    if name == "counts":
        return [f'd->append("{name}=")', f"for e in {ref}.entries() {{", '    d->append("${e.key}:${e.value},")',
                "}", 'd->append(";")']
    if name == "lists":
        return [f'd->append("{name}=")', f"for e in {ref}.entries() {{", '    d->append("${e.key}:")',
                "    for z in e.value {", '        d->append("${z}.")', "    }", '    d->append(",")', "}",
                'd->append(";")']
    if name == "hits":
        return ['d->append("hits=${hits.at("hits")};")']
    if name == "m":
        return ['d->append("m=")', f"for e in {ref}.entries() {{", '    d->append("${e.key}:${e.value},")', "}",
                'd->append(";")']
    if name == "tasks":
        return ["let total: u64", "lock tasks {", "    total = tasks.total", "}", 'd->append("tasks=${total};")']
    raise KeyError(name)


def digest_model(name, v):
    if name in ("acc", "txt"):
        return f"{name}={v};"
    if name == "best":
        return "best=none;" if v is None else f"best={v[0]}/{v[1]};"
    if name in ("out", "nums", "tally"):
        return f"{name}=" + "".join(f"{x}," for x in v) + ";"
    if name in ("counts", "m"):
        return f"{name}=" + "".join(f"{k}:{x}," for k, x in v.items()) + ";"
    if name == "lists":
        return "lists=" + "".join(f"{k}:" + "".join(f"{z}." for z in x) + "," for k, x in v.items()) + ";"
    if name == "hits":
        return f"hits={v['hits']};"
    if name == "tasks":
        return f"tasks={v};"
    raise KeyError(name)


# ---------------------------------------------------------------------------------------------
# Actions: one change to targets, per item (or once, before the loops)

@dataclass
class Act:
    kind: str
    where: str          # "pre" (before the loops), "inner", "outer" (the outer body, after the inner loop)
    j: int              # a number for its own locals' names
    p: str = "a"        # a prefix or a key
    with_outer: bool = False


# kind: (targets, needs a String facet, spawn only)
ACTS = {
    "sum": (("acc",), False, False),
    "count_if": (("acc",), True, False),
    "keep": (("txt",), True, False),
    "best_lit": (("best",), True, False),
    "best_own": (("best",), True, False),
    "push": (("out",), True, False),
    "push_num": (("nums",), False, False),
    "put": (("counts",), True, False),
    "merge": (("counts",), True, False),
    "at_push": (("lists",), True, False),
    "tally": (("tally",), False, False),
    "slot": (("hits",), False, False),
    "view_cmp": (("acc",), True, False),
    "get_scalar": (("acc",), True, False),
    "bump": ((), False, False),
    "spawn_add": (("acc",), False, True),
    "spawn_push": (("nums",), False, True),
    "spawn_lock": (("tasks",), False, True),
}
# Once before the loops, with a key the data may hold.
PRE_ACTS = ("optmut_pre", "get_scalar", "merge", "at_push", "put")


class Ref:
    """How a unit names its data and targets: plain, or a field of the locked state `st`."""

    def __init__(self, state):
        self.state = state

    def __call__(self, name):
        return f"st.{name}" if name in self.state else name


def act_lines(a, ref, s, k, ok, oi):
    """Kova lines of action `a` given an item's facets `s`, `k`, the outer item's `ok` and the
    outer range's index `oi` (a usize expression)."""
    R = ref
    kk = f"{k} + {ok}" if a.with_outer and ok else k
    sc = s if s and s.startswith('"') else f"{s}.clone()"
    c = f"c{a.j}"
    if a.kind == "sum":
        return [f"{R('acc')} += {kk}"]
    if a.kind == "count_if":
        return [f"if {s}.starts_with({lit(a.p)}) {{", f"    {R('acc')} += 1", "}"]
    if a.kind == "keep":
        return [f"{R('txt')} = {s}.clone()"]
    if a.kind == "best_lit":
        b = R("best")
        return [f"if {b} == null || {kk} >= {b}.n {{", f"    {b} = Rec{{ name: {sc}, n: {kk} }}", "}"]
    if a.kind == "best_own":
        b = R("best")
        return [f"let r{a.j} = Rec{{ name: {sc}, n: {kk} }}", f"if {b} == null || r{a.j}.n >= {b}.n {{",
                f"    {b} = own r{a.j}", "}"]
    if a.kind == "push":
        return [f"{R('out')}->push({sc})"]
    if a.kind == "push_num":
        return [f"{R('nums')}->push({kk})"]
    if a.kind == "put":
        return [f"{R('counts')}->put({sc}, {kk})"]
    if a.kind == "merge":
        m = R("counts")
        return [f"let {c}: ?mut u64 = mut {m}->get({s})", f"if {c} == null {{", f"    {m}->put({sc}, {kk})",
                "} else {", f"    {c}.* += {kk}", "}"]
    if a.kind == "at_push":
        m = R("lists")
        return [f"if !{m}.contains({s}) {{", f"    {m}->put({sc}, List<u64>.new())", "}",
                f"{m}->at({s})->push({kk})"]
    if a.kind == "tally":
        return [f"tally[{oi}] += {kk}"]
    if a.kind == "slot":
        return ["if slot != null {", f"    slot.* += {kk}", "}"]
    if a.kind == "view_cmp":
        return [f"if {s} == first {{", f"    {R('acc')} += 10", "}"]
    if a.kind == "get_scalar":
        return [f"{R('acc')} += {R('m')}.get({s}) ?? 0"]
    if a.kind == "bump":
        return [f"{k}.* += 1"]
    if a.kind == "spawn_add":
        return [f"{R('acc')} += spawn weigh({s or lit(a.p)}, {kk})"]
    if a.kind == "spawn_push":
        return [f"{R('nums')}->push(spawn weigh({s or lit(a.p)}, {kk}))"]
    if a.kind == "spawn_lock":
        return [f"spawn record(tasks, {kk})"]
    if a.kind == "optmut_pre":
        return [f"let {c}: ?mut u64 = mut hits->get(\"hits\")", f"if {c} != null {{", f"    {c}.* += 5", "}"]
    raise KeyError(a.kind)


def act_model(a, env, it, outer, oi, first):
    s = a.p if it is None or it.s is None else it.s
    k = it.num(env) if it else 2
    kk = k + outer.num(env) if a.with_outer and outer is not None else k
    if a.kind == "sum":
        env["acc"] += kk
    elif a.kind == "count_if":
        env["acc"] += s.startswith(a.p)
    elif a.kind == "keep":
        env["txt"] = s
    elif a.kind in ("best_lit", "best_own"):
        if env["best"] is None or kk >= env["best"][1]:
            env["best"] = (s, kk)
    elif a.kind == "push":
        env["out"].append(s)
    elif a.kind == "push_num":
        env["nums"].append(kk)
    elif a.kind == "put":
        env["counts"][s] = kk
    elif a.kind == "merge":
        env["counts"][s] = env["counts"].get(s, 0) + kk
    elif a.kind == "at_push":
        env["lists"].setdefault(s, []).append(kk)
    elif a.kind == "tally":
        env["tally"][oi] += kk
    elif a.kind == "slot":
        env["hits"]["hits"] += kk
    elif a.kind == "view_cmp":
        env["acc"] += 10 * (s == first)
    elif a.kind == "get_scalar":
        env["acc"] += env["m"].get(s, 0)
    elif a.kind == "bump":
        env["m"][it.key] += 1
    elif a.kind in ("spawn_add", "spawn_push"):
        w = len(s) * 3 + kk
        if a.kind == "spawn_add":
            env["acc"] += w
        else:
            env["nums"].append(w)
    elif a.kind == "spawn_lock":
        env["tasks"] += kk * kk
    elif a.kind == "optmut_pre":
        env["hits"]["hits"] += 5
    else:
        raise KeyError(a.kind)


# ---------------------------------------------------------------------------------------------
# Units: one function each (or the test's body), returning its digest

CONTEXTS = {"plain": 40, "lock": 10, "lockmut": 12, "rwlock": 6, "rwlockmut": 8, "spawn": 20}


@dataclass
class LoopUnit:
    data: Data
    context: str
    inner: str
    outer: object                 # a source name or None
    acts: list
    in_state: frozenset = frozenset()   # data and targets that live in the locked state

    def tags(self):
        return {"unit": "loop", "context": self.context, "inner": self.inner, "outer": self.outer or "-",
                "acts": sorted({a.kind for a in self.acts}),
                "reads_outer": any(a.with_outer or a.kind == "tally" for a in self.acts if a.where == "inner")
                and self.outer is not None,
                "state": sorted(self.in_state)}

    def targets(self):
        used = {t for a in self.acts for t in (ACTS[a.kind][0] if a.kind in ACTS else ("hits",))}
        if any(a.kind in ("view_cmp",) for a in self.acts):
            used.add("acc")
        return [t for t in TARGET_ORDER if t in used]

    def data_used(self):
        used = {SOURCES[self.inner][0]} | ({SOURCES[self.outer][0]} if self.outer else set())
        if any(a.kind == "get_scalar" for a in self.acts) or self.inner == "mvalues":
            used.add("m")
        if any(a.kind == "view_cmp" for a in self.acts):
            used.add("xs")
        return [n for n in DATA_TYPE if n in used]

    def lock_type(self):
        return "std::ReadWriteMutex" if self.context.startswith("rw") else "std::Mutex"

    def writes(self):
        return self.context.endswith("mut")

    def decls(self):
        out = {"Rec"} if "best" in self.targets() else set()
        if "ring" in self.data_used():
            out.add("Ring")
        if "grid" in self.data_used():
            out.add("Grid")
        if any(a.kind in ("spawn_add", "spawn_push") for a in self.acts):
            out.add("weigh")
        if "tasks" in self.targets():
            out.add("Tally")
        return out

    def state_decl(self, name):
        if not self.context.startswith(("lock", "rw")):
            return ""
        fields = [f"    {n}: {DATA_TYPE[n]}," for n in self.data_used() if n in self.in_state]
        fields += [f"    {n}: {TARGETS[n][0]}," for n in self.targets() if n in self.in_state]
        return f"struct State{name} {{\n" + "\n".join(fields) + "\n}\n"

    def params(self, name):
        out = []
        if self.context not in ("plain", "spawn"):
            out.append(("st", f"{self.lock_type()}<State{name}>"))
        for n in self.data_used():
            if n in self.in_state:
                continue
            t = DATA_TYPE[n]
            if n == "m" and self.inner == "mvalues":
                t = "mut " + t
            out.append((n, t))
        if self.context == "spawn":
            out.append(("io", "std::Io"))
        return out

    def body(self, name):
        ref = Ref(self.in_state)
        lines = ['var d = ""']
        targets = self.targets()
        for t in targets:
            typ, init, _, _ = TARGETS[t]
            if t in self.in_state:
                continue
            if t == "tally":
                size = self.data.n if self.outer == "range" else 1
                lines += ["var tally = List<u64>.new()"]
                if size:
                    lines += [f"for _ in 0..<{size} {{", "    tally->push(0)", "}"]
            elif t == "hits":
                lines += ["var hits = Map<String, u64>.new()", 'hits->put("hits", 0)']
            elif t == "tasks":
                lines += ["let tasks = std::Mutex<Tally>.new(Tally{ total: 0 })"]
            elif init == "null" or typ in ("u64", "String"):
                lines.append(f"var {t}: {typ} = {init}")
            else:
                lines.append(f"var {t} = {init}")
        inner_lines = []
        pre = [a for a in self.acts if a.where == "pre"]
        for a in pre:
            s = lit(a.p)
            inner_lines += act_lines(a, ref, s, "2", None, "0")
        if any(a.kind == "slot" for a in self.acts):
            inner_lines.append('let slot: ?mut u64 = mut hits->get("hits")')
        if any(a.kind == "view_cmp" for a in self.acts):
            inner_lines.append(f"let first: String = {ref('xs')}[0]")
        loop = self.loops(ref)
        if self.context == "spawn":
            inner_lines += ["taskgroup (io) {"] + ind(loop) + ["}"]
        else:
            inner_lines += loop
        if self.context in ("plain", "spawn"):
            lines += inner_lines
        else:
            kw = "lock mut" if self.writes() else "lock"
            lines += [f"{kw} st {{"] + ind(inner_lines) + ["}"]
        # what the loops changed: the targets, and the map a writable loop changed
        shown = targets + (["m"] if self.inner == "mvalues" else [])
        held = [t for t in shown if t in self.in_state]
        if held:
            for t in held:
                typ = DATA_TYPE["m"] if t == "m" else TARGETS[t][0]
                lines.append(f"let s_{t}: {typ}")
            lines.append("lock st {")
            for t in held:
                lines.append(f"    s_{t} = st.{t}" + ("" if t == "acc" else ".clone()"))
            lines.append("}")
        for t in shown:
            lines += digest_lines(t, f"s_{t}" if t in self.in_state else t)
        return lines

    def loops(self, ref):
        ov, iv = "o", "x"
        inner_acts = [a for a in self.acts if a.where == "inner"]
        outer_acts = [a for a in self.acts if a.where == "outer"]
        s, k = facets(self.inner, iv, "i")
        ok = oi = None
        if self.outer:
            os_, ok = facets(self.outer, ov, "oi")
            oi = ov if self.outer == "range" else "0"
        body = []
        for a in inner_acts:
            body += act_lines(a, ref, s, k, ok, oi or "0")
        src = "list" if self.inner == "list_i" and unread("i", body) == "_" else self.inner
        head = SOURCES[src][1].format(v=unread(iv, body), i="i", d=ref(SOURCES[src][0]))
        if src == "list_i" and unread(iv, body) == "_":
            head = f"for i in 0..<{ref('xs')}.len()"    # only the index: a range counts it
        loop = [head + " {"] + ind(body) + ["}"]
        if not self.outer:
            return loop
        for a in outer_acts:
            loop += act_lines(a, ref, os_, ok, None, "0")
        head = SOURCES[self.outer][1].format(v=unread(ov, loop), i=unread("oi", loop), d=ref(SOURCES[self.outer][0]))
        return [head + " {"] + ind(loop) + ["}"]

    def expected(self):
        env = {t: copy(TARGETS[t][3]) for t in self.targets()}
        d = self.data
        if "tally" in env:
            env["tally"] = [0] * (d.n if self.outer == "range" else 1)
        env["m"] = dict(d.m)
        first = d.xs[0]
        for a in self.acts:
            if a.where == "pre":
                act_model(a, env, None, None, 0, first)
        outer_items = items(self.outer, d) if self.outer else [None]
        for oi, o in enumerate(outer_items):
            idx = oi if self.outer == "range" else 0
            for it in items(self.inner, d):
                for a in self.acts:
                    if a.where == "inner":
                        act_model(a, env, it, o, idx, first)
            for a in self.acts:
                if a.where == "outer":
                    act_model(a, env, o, None, 0, first)
        shown = self.targets() + (["m"] if self.inner == "mvalues" else [])
        return "".join(digest_model(t, env[t]) for t in shown)

    def setup(self, name):
        """The test's lines that build the arguments, and the arguments."""
        lines, args, state = [], [], []
        for n in self.data_used():
            got, take = build(n, self.data, n == "m" and self.inner == "mvalues" and n not in self.in_state)
            lines += got
            if n in self.in_state:
                state.append(f"{n}: {take}")
        for t in self.targets():
            if t in self.in_state:
                state.append(f"{t}: {TARGETS[t][1]}")
        for p, t in self.params(name):
            if p == "st":
                lines.append(f"let st = {t}.new(State{name}{{ {', '.join(state)} }})")
            args.append(f"mut {p}" if t.startswith("mut ") else p)
        return lines, args


USER_TYPES = ("Ring", "Bag", "Grid")


def fn_head(name, params, ret):
    """A function's head; one whose first parameter is a struct of the program is declared on it."""
    text = lambda ps: ", ".join(f"{p}: {t}" for p, t in ps)  # noqa: E731
    if params and params[0][1] in USER_TYPES:
        return f"fn ({text(params[:1])}).{name}({text(params[1:])}) {ret}"
    return f"fn {name}({text(params)}) {ret}"


def fn_call(name, params, args):
    if params and params[0][1] in USER_TYPES:
        return f"{args[0]}.{name}({', '.join(args[1:])})"
    return f"{name}({', '.join(args)})"


def unread(name, lines):
    """`name`, or `_` where `lines` never read it."""
    return name if re.search(rf"\b{name}\b", "\n".join(lines)) else "_"


def copy(v):
    return dict(v) if isinstance(v, dict) else list(v) if isinstance(v, list) else v


def ind(lines, n=1):
    return ["    " * n + x if x else x for x in lines]


@dataclass
class FindUnit:
    """A view returned from inside a loop: `?String in x`, or `?Rec in b` through a user iterator."""
    data: Data
    src: str            # a String source, or "bag" / "bag_list"
    outer: bool         # the loop sits in a range loop whose item the condition reads
    prefixes: tuple
    bag: tuple = ()     # (name, n) pairs for "bag" sources

    def tags(self):
        return {"unit": "find", "inner": self.src, "outer": "range" if self.outer else "-", "context": "plain",
                "acts": ["return_view"], "reads_outer": self.outer, "state": []}

    def datum(self):
        return "bag" if self.src.startswith("bag") else SOURCES[self.src][0]

    def decls(self):
        if self.datum() == "bag":
            return {"Rec", "Bag"} | ({"BagIter"} if self.src == "bag" else set())
        return {"Ring"} if self.src == "useriter" else set()

    def params(self, name):
        d = self.datum()
        out = [(d, "Bag" if d == "bag" else DATA_TYPE[d])]
        return out + ([("n", "usize")] if self.outer else [])

    def finder_params(self):
        d = self.datum()
        return [("b", "Bag") if d == "bag" else (d, DATA_TYPE[d])] + ([("n", "usize")] if self.outer else []) \
            + [("p", "String")]

    def state_decl(self, name):
        return ""

    def finder(self, name):
        d = self.datum()
        rec = d == "bag"
        ret = "?Rec" if rec else "?String"
        head = ("for r in b.each()" if self.src == "bag" else "for r in b.items") if rec else \
            SOURCES[self.src][1].format(v="x", i="i", d=d)
        s = "r.name" if rec else facets(self.src, "x", "i")[0]
        hit = "r" if rec else s
        cond = f"{s}.starts_with(p)" + (f" && {s}.len() >= k" if self.outer else "")
        inner = [head + " {", f"    if {cond} {{", f"        return {hit}", "    }", "}"]
        loop = ["for k in 0..<n {"] + ind(inner) + ["}"] if self.outer else inner
        return (fn_head(f"find{name}", self.finder_params(), f"{ret} in {'b' if rec else d}") + " {\n"
                + "\n".join(ind(loop)) + "\n    return null\n}\n")

    def body(self, name):
        d = self.datum()
        lines = ['var d = ""']
        for j, p in enumerate(self.prefixes):
            args = [d] + (["n"] if self.outer else []) + [lit(p)]
            t = "?Rec" if d == "bag" else "?String"
            lines += [f"let r{j}: {t} = {fn_call(f'find{name}', self.finder_params(), args)}", f"if r{j} == null {{",
                      '    d->append("none;")',
                      "} else {",
                      f'    d->append("${{r{j}.name}}/${{r{j}.n}};")' if d == "bag" else f'    d->append("${{r{j}}};")',
                      "}"]
        return lines

    def expected(self):
        d = self.data
        if self.datum() == "bag":
            seq = [(nm, n) for nm, n in self.bag if self.src == "bag_list" or n > 0]
        else:
            seq = [(it.s, None) for it in items(self.src, d)]
        out = ""
        for p in self.prefixes:
            hit = None
            for k in (range(d.n) if self.outer else [0]):
                hit = next(((s, n) for s, n in seq if s.startswith(p) and len(s) >= k), None)
                if hit:
                    break
            out += "none;" if hit is None else (f"{hit[0]}/{hit[1]};" if self.datum() == "bag" else f"{hit[0]};")
        return out

    def setup(self, name):
        d = self.datum()
        if d == "bag":
            recs = ", ".join(f"Rec{{ name: {lit(nm)}, n: {n} }}" for nm, n in self.bag)
            lines = [f"let bag = Bag{{ items: List<Rec>.from([{recs}]) }}"]
        else:
            lines = build(d, self.data)[0]
        if self.outer:
            lines += build("n", self.data)[0]
        return lines, [p for p, _ in self.params(name)]


# Value units: fixed functions over a chosen String source and random data.
VALUE_DECLS = {
    "opt2": "fn setting(cfg: Map<String, ?u64>, key: String) u64 {\n    let v: ??u64 = cfg.get(key)\n"
            "    if v == null {\n        return 0\n    }\n    return v ?? 1\n}\n",
    "result": "enum FieldError implements std::Error {\n    Missing,\n}\n\n"
              "fn field(line: String, i: usize) String!FieldError in line {\n    var at: usize = 0\n"
              "    for part in line.split(\",\") {\n        if at == i {\n            return part\n        }\n"
              "        at += 1\n    }\n    return FieldError.Missing\n}\n",
    "optres": "enum LexError implements std::Error {\n    BadByte,\n}\n\n"
              "fn next_token(s: String, pos: mut usize) ?String!LexError in s {\n"
              "    for pos < s.len() && s[pos] == ' ' {\n        pos.* += 1\n    }\n"
              "    if pos >= s.len() {\n        return null\n    }\n    let start: usize = pos\n"
              "    for pos < s.len() && s[pos] != ' ' {\n        if s[pos] == '!' {\n"
              "            return LexError.BadByte\n        }\n        pos.* += 1\n    }\n    return s[start..<pos]\n}\n\n"
              "fn longest(s: String) usize!LexError {\n    var pos: usize = 0\n    var best: usize = 0\n"
              "    for let tok = try next_token(s, mut pos) {\n        if tok.len() > best {\n"
              "            best = tok.len()\n        }\n    }\n    return best\n}\n",
    "slice": "struct Series {\n    points: List<u64>,\n}\n\n"
             "fn (s: Series).window(at: usize, n: usize) []u64 in s {\n    if at + n > s.points.len() {\n"
             "        return s.points[at..]\n    }\n    return s.points[at..<(at + n)]\n}\n",
    "iface": "interface Sink {\n    fn (s: mut Self)->write(text: String)\n}\n\n"
             "struct Buffer implements Sink {\n    lines: List<String>,\n    bytes: usize,\n}\n\n"
             "fn (b: mut Buffer)->write(text: String) {\n    b.lines->push(text.clone())\n    b.bytes += text.len()\n}\n",
    "iread": "interface Weigh {\n    fn (w: Self).weight() u64\n}\n\n"
             "struct Word implements Weigh {\n    text: String,\n}\n\n"
             "fn (w: Word).weight() u64 {\n    return u64(w.text.len()) * 2 + 1\n}\n\n"
             "fn heavier(w: Weigh, than: u64) bool {\n    return w.weight() > than\n}\n",
    "pop": "",
}


@dataclass
class ValueUnit:
    data: Data
    what: str
    src: str            # the String source its loop reads
    extra: tuple = ()   # per-kind random data

    def tags(self):
        return {"unit": "value:" + self.what, "inner": self.src, "outer": "-", "context": "plain",
                "acts": [self.what], "reads_outer": False, "state": []}

    def datum(self):
        return SOURCES[self.src][0]

    def decls(self):
        out = {"V:" + self.what}
        if self.src == "useriter":
            out.add("Ring")
        if self.what == "pop":
            out.add("Rec")
        return out

    def state_decl(self, name):
        return ""

    def params(self, name):
        d = self.datum()
        return [(d, DATA_TYPE[d])]

    def copy_params(self):
        d = self.datum()
        return [(d, DATA_TYPE[d]), ("out", "mut Sink")]

    def setup(self, name):
        return build(self.datum(), self.data)[0], [self.datum()]

    def head(self, v="x"):
        return SOURCES[self.src][1].format(v=v, i="i", d=self.datum())

    def body(self, name):
        s = facets(self.src, "x", "i")[0]
        L = ['var d = ""']
        w = self.what
        if w == "opt2":
            L += ["var cfg = Map<String, ?u64>.new()"]
            L += [f"cfg->put({lit(k)}, {'null' if v is None else v})" for k, v in self.extra]
            L += ["var acc: u64 = 0", self.head() + " {", f"    acc += setting(cfg, {s})", "}", 'd->append("${acc}")']
        elif w == "result":
            i = self.extra[0]
            L += ["var got = List<String>.new()", "var failed: bool = false",
                  self.head() + " {", f"    let f: String!FieldError = field({s}, {i})", "    if f.error != null {",
                  "        failed = true", "        break", "    }", "    got->push(f.clone())", "}",
                  'd->append("${failed}:")', "for z in got {", '    d->append("${z},")', "}"]
        elif w == "optres":
            L += ["var best: usize = 0", "var bad: u64 = 0", self.head() + " {",
                  f"    let r: usize!LexError = longest({s})", "    if r.error != null {", "        bad += 1",
                  "    } else if r > best {", "        best = r", "    }", "}", 'd->append("${best}/${bad}")']
        elif w == "slice":
            pts, n = self.extra
            L += [f"let series = Series{{ points: List<u64>.from([{', '.join(map(str, pts))}]) }}",
                  "var best: u64 = 0", "var at: usize = 0", self.head() + " {",
                  f"    if at < series.points.len() {{", "        var sum: u64 = 0",
                  f"        for v in series.window(at, {n}) {{", "            sum += v", "        }",
                  "        if sum > best {", "            best = sum", "        }", "    }",
                  f"    at += {s}.len() % 3 + 1", "}", 'd->append("${best}")']
        elif w == "iface":
            L += ["var buf = Buffer{ lines: List<String>.new(), bytes: 0 }", fn_call(f"copy{name}", self.copy_params(), [self.datum(), "mut buf"]),
                  'd->append("${buf.bytes}:")', "for z in buf.lines {", '    d->append("${z},")', "}"]
        elif w == "iread":
            L += ["var n: u64 = 0", self.head() + " {", f"    let w = Word{{ text: {s}.clone() }}",
                  f"    if heavier(w, {self.extra[0]}) {{", "        n += 1", "    }", "}", 'd->append("${n}")']
        elif w == "pop":
            L += ["var slots = List<?Rec>.new()", self.head() + " {", f"    if {s}.len() % 2 == 0 {{",
                  "        slots->push(null)", "    } else {", f"        slots->push(Rec{{ name: {s}.clone(), n: 1 }})",
                  "    }", "}", "var total: u64 = 0", "var gaps: u64 = 0", "for let slot = slots->pop() {",
                  "    if slot == null {", "        gaps += 1", "    } else {",
                  "        total += slot.n + u64(slot.name.len())", "    }", "}", 'd->append("${total}/${gaps}")']
        return L

    def helper(self, name):
        if self.what == "iface":
            return (fn_head(f"copy{name}", self.copy_params(), "").rstrip() + " {\n"
                    f"    {self.head()} {{\n        out->write({facets(self.src, 'x', 'i')[0]})\n    }}\n}}\n")
        return ""

    def expected(self):
        seq = [it.s for it in items(self.src, self.data)]
        w = self.what
        if w == "opt2":
            cfg = dict(self.extra)
            return str(sum(0 if s not in cfg else (1 if cfg[s] is None else cfg[s]) for s in seq))
        if w == "result":
            got, failed = [], False
            for s in seq:
                parts = s.split(",")
                if self.extra[0] >= len(parts):
                    failed = True
                    break
                got.append(parts[self.extra[0]])
            return f"{'true' if failed else 'false'}:" + "".join(f"{x}," for x in got)
        if w == "optres":
            best = bad = 0
            for s in seq:
                toks = [x for x in s.split(" ") if x]
                if any("!" in x for x in toks):
                    bad += 1
                else:
                    best = max([best] + [len(x) for x in toks])
            return f"{best}/{bad}"
        if w == "slice":
            pts, n = self.extra
            best, at = 0, 0
            for s in seq:
                if at < len(pts):
                    best = max(best, sum(pts[at:at + n]))
                at += len(s) % 3 + 1
            return str(best)
        if w == "iface":
            return f"{sum(len(s) for s in seq)}:" + "".join(f"{s}," for s in seq)
        if w == "iread":
            return str(sum(len(s) * 2 + 1 > self.extra[0] for s in seq))
        if w == "pop":
            slots = [None if len(s) % 2 == 0 else s for s in seq]
            total = gaps = 0
            for s in reversed(slots):
                if s is None:
                    gaps += 1
                else:
                    total += 1 + len(s)
            return f"{total}/{gaps}"
        raise KeyError(w)


VECTORS = {"u8": 16, "i8": 16, "u16": 8, "i16": 8, "u32": 4, "i32": 4}
WRAPPING = {"+%": lambda a, b: a + b, "-%": lambda a, b: a - b,
            "&": lambda a, b: a & b, "|": lambda a, b: a | b, "^": lambda a, b: a ^ b}
COMPARES = {"<": lambda a, b: a < b, "<=": lambda a, b: a <= b, ">": lambda a, b: a > b, ">=": lambda a, b: a >= b,
            "==": lambda a, b: a == b, "!=": lambda a, b: a != b}


@dataclass
class VectorUnit:
    """Vector operations in a loop, on its item, constants from before the loop or written in place, and earlier results."""
    lane: str
    xs: tuple           # whole vectors
    before: tuple       # the constants defined before the loop
    steps: tuple        # (operator, left, right), an operand: ("x" | "before" | "place" | "step", index or value)

    def tags(self):
        return {"unit": "vector:" + self.lane, "inner": "-", "outer": "-", "context": "plain",
                "acts": [op for op, _, _ in self.steps], "reads_outer": False, "state": [],
                "equal": any(a == b for _, a, b in self.steps)}

    def decls(self):
        return set()

    def state_decl(self, name):
        return ""

    def params(self, name):
        return [("lanes", f"[]{self.lane}")]

    def setup(self, name):
        return [f"let lanes: [_]{self.lane} = [{', '.join(map(str, self.xs))}]"], ["lanes"]

    def body(self, name):
        n = VECTORS[self.lane]
        ty = f"{self.lane}x{n}"

        def text(o):
            return {"x": "x", "before": f"c{o[1]}", "place": f"{ty}.filled({o[1]})", "step": f"v{o[1]}"}[o[0]]

        used = sorted({o[1] for _, *pair in self.steps for o in pair if o[0] == "before"})
        L = ['var d = ""', *(f"let c{i} = {ty}.filled({self.before[i]})" for i in used),
             f"var acc = {ty}.filled(0)", "var at: usize = 0", "for at < lanes.len() {",
             f"    let x = {ty}.load(lanes[at..<(at + {n})])", "    acc = acc ^ x"]
        for i, (op, a, b) in enumerate(self.steps):
            value = f"{text(a)} {op} {text(b)}"
            if op in COMPARES:
                value = f"({value}).select(x, {ty}.filled(1))"
            L += [f"    let v{i}: {ty} = {value}", f"    acc = (acc +% acc) ^ v{i}"]
        return [*L, f"    at += {n}", "}", 'd->append("${acc}")']

    def expected(self):
        bits, n = int(self.lane[1:]), VECTORS[self.lane]

        def wrap(v):
            v &= (1 << bits) - 1
            return v - (1 << bits) if self.lane[0] == "i" and v >> (bits - 1) else v

        acc = [0] * n
        for at in range(0, len(self.xs), n):
            x, done = self.xs[at:at + n], []
            acc = [wrap(p ^ q) for p, q in zip(acc, x)]
            for op, *pair in self.steps:
                a, b = ({"x": lambda _: x, "before": lambda i: [self.before[i]] * n, "place": lambda c: [c] * n,
                         "step": lambda i: done[i]}[o[0]](o[1]) for o in pair)
                if op in COMPARES:
                    v = [q if COMPARES[op](s, t) else 1 for s, t, q in zip(a, b, x)]
                else:
                    v = [wrap(WRAPPING[op](s, t)) for s, t in zip(a, b)]
                done.append(v)
                acc = [wrap(wrap(p + p) ^ q) for p, q in zip(acc, v)]
        return f"[{', '.join(map(str, acc))}]"


# ---------------------------------------------------------------------------------------------
# Programs

@dataclass
class Prog:
    units: list
    placement: list     # per unit: "fn" or "test"
    main: bool = False

    def tags(self):
        return [u.tags() | {"placement": p, "main": self.main} for u, p in zip(self.units, self.placement)]

    def spawns(self):
        return any(getattr(u, "context", "") == "spawn" for u in self.units)

    def vectors(self):
        return any(isinstance(u, VectorUnit) for u in self.units)

    def io(self, u):
        return getattr(u, "context", "") == "spawn"


def weighted(r, table):
    total = sum(table.values())
    x = r.below(total)
    for k, w in table.items():
        if x < w:
            return k
        x -= w
    raise AssertionError


def gen_loop(r, d):
    context = weighted(r, CONTEXTS)
    inner = weighted(r, {k: v[2] for k, v in SOURCES.items()})
    outer = None
    if r.below(100) < 50:
        outer = weighted(r, {"range": 10, "list": 3, "lines": 3, "entries": 3, "useriter": 3, "arrays": 3, "set": 1})
    if inner == "mvalues" and (outer in ("entries", "values") or context in ("lock", "rwlock", "spawn")):
        inner = "values"
    has_s = facets(inner, "x", "i")[0] is not None
    acts = []
    kinds = [k for k, (_, need_s, sp) in ACTS.items()
             if (has_s or not need_s) and not sp and k != "bump" and (k != "get_scalar" or inner != "mvalues")]
    if context == "spawn":
        acts.append(Act(r.pick(["spawn_add", "spawn_add", "spawn_push", "spawn_lock"]), "inner", 0, r.pick(["a", "bc"])))
        # a spawn's result lands at the group's end: nothing else in the group may change its target
        kinds = [k for k in kinds if not set(ACTS[k][0]) & set(ACTS[acts[0].kind][0])]
    if inner == "mvalues":
        acts.append(Act("bump", "inner", len(acts)))
    for _ in range(1 + r.below(3) - (1 if acts else 0)):
        k = r.pick(kinds)
        # after one store the checker knows `best` holds a value: a second test of it is an error
        if not (k.startswith("best") and any(a.kind.startswith("best") for a in acts)):
            acts.append(Act(k, "inner", len(acts), r.pick(["a", "b", "ab"])))
    for a in acts:
        a.with_outer = outer is not None and r.below(100) < 50 and a.kind not in ("bump", "spawn_lock")
    if outer and r.below(100) < 25:
        os_ = facets(outer, "o", "oi")[0]
        okinds = [k for k, (_, need_s, sp) in ACTS.items()
                  if (os_ is not None or not need_s) and not sp and k not in ("bump", "tally", "slot", "get_scalar")
                  and (context != "spawn" or k in kinds)]
        acts.append(Act(r.pick(okinds), "outer", len(acts), "a"))
    if r.below(100) < 35:
        k = r.pick(PRE_ACTS)
        if k != "get_scalar" or inner != "mvalues":
            acts.insert(0, Act(k, "pre", 90 + len(acts), r.pick(list(d.m) or ["a"]) if k == "get_scalar" else r.pick(["a", "b"])))
    u = LoopUnit(d, context, inner, outer, acts)
    if context in ("lock", "lockmut", "rwlock", "rwlockmut"):
        state = {n for n in u.data_used() if r.below(100) < 70} or set(u.data_used()[:1])
        if u.writes():
            held = [t for t in u.targets() if TARGETS[t][2]]
            state |= {t for t in held if r.below(100) < 50}
            if not (state & set(held) or (inner == "mvalues" and "m" in state)):
                if held:
                    state.add(held[0])
                else:
                    u.context = context[:-3]    # nothing to change: read the lock
        u.in_state = frozenset(state)
    return u


def gen_find(r, d):
    src = r.pick(["list", "useriter", "lines", "split", "entries", "set", "bag", "bag_list"])
    bag = tuple((w or "z", r.below(3)) for w in words(r, 1 + r.below(4)))
    return FindUnit(d, src, r.below(100) < 35, tuple(r.pick(["a", "b", "ab", "c"]) for _ in range(2)), bag)


def gen_value(r, d):
    what = r.pick(["opt2", "result", "optres", "slice", "iface", "iread", "pop"])
    src = r.pick(["list", "useriter", "lines", "split", "entries", "set"])
    extra = ()
    if what == "opt2":
        extra = tuple((w, None if r.below(3) == 0 else r.below(9)) for w in dict.fromkeys(words(r, 1 + r.below(4))))
    elif what == "result":
        rows = [",".join(words(r, 1 + r.below(3))) for _ in range(1 + r.below(4))]
        d = replace(d, xs=rows, ring=[x or "z" for x in rows], text="\n".join(rows) + "\n", set=list(dict.fromkeys(rows)),
                    m={x: 1 for x in rows}, csv="|".join(rows))
        if src == "split":
            src = "lines"
        extra = (r.below(3),)
    elif what == "optres":
        rows = [" ".join(words(r, 1 + r.below(3), "ab!", 3)) for _ in range(1 + r.below(3))]
        d = replace(d, xs=rows, ring=[x or "z" for x in rows], text="\n".join(rows) + "\n", set=list(dict.fromkeys(rows)),
                    m={x: 1 for x in rows})
        if src == "split":
            src = "lines"
    elif what == "slice":
        extra = (tuple(r.below(10) for _ in range(1 + r.below(5))), 1 + r.below(3))
    elif what == "iread":
        extra = (r.below(6),)
    return ValueUnit(d, what, src, extra)


def gen_vector(r):
    lane = r.pick(list(VECTORS))
    bits = int(lane[1:])
    low = -(1 << (bits - 1)) if lane[0] == "i" else 0
    high = low + (1 << bits) - 1

    def number():
        return r.pick([low, low + 1, 0, 1, 34, high // 2, high - 1, high, low + r.below(1 << bits), low + r.below(1 << bits)])

    steps = []

    def operand():
        kind = r.pick(["x", "before", "before", "place", "step"])
        if kind == "step" and not steps:
            kind = "before"
        return (kind, {"x": lambda: 0, "before": lambda: r.below(3), "place": number,
                       "step": lambda: r.below(len(steps))}[kind]())

    for _ in range(2 + r.below(5)):
        a = operand()
        op = r.pick([*WRAPPING, *COMPARES])
        steps.append((op, a, a if r.below(100) < 20 else operand()))
    xs = tuple(number() for _ in range(VECTORS[lane] * (1 + r.below(3))))
    return VectorUnit(lane, xs, tuple(number() for _ in range(3)), tuple(steps))


def program(seed):
    r = Random(seed)
    n = 1 + (r.below(100) < 30)
    units = []
    for _ in range(n):
        d = Data.make(r)
        x = r.below(100)
        units.append(gen_loop(r, d) if x < 65 else gen_find(r, d) if x < 80 else gen_value(r, d))
    placement = ["test" if r.below(100) < 25 else "fn" for _ in units]
    main = n == 1 and placement[0] == "fn" and r.below(100) < 12
    if seed % 4 == 0:
        # Its own numbers, so that the units before it stay as they were.
        units.append(gen_vector(Random(seed ^ 0x7665_6374_6F72)))
        placement.append("fn")
    return Prog(units, placement, main)


def render(prog):
    """The program's files: `main.kova` (types, units, `main`) and `p.test.kova` (its tests)."""
    decls, fns, tests, main_lines = {}, [], [], []
    for i, (u, place) in enumerate(zip(prog.units, prog.placement)):
        name = str(i + 1)
        for key in sorted(u.decls()):
            decls[key] = VALUE_DECLS[key[2:]] if key.startswith("V:") else DECLS[key]
        if sd := u.state_decl(name):
            fns.append(sd)
        if isinstance(u, FindUnit):
            fns.append(u.finder(name))
        if isinstance(u, ValueUnit) and (h := u.helper(name)):
            fns.append(h)
        setup, args = u.setup(name)
        want = u.expected()
        io = prog.io(u)
        if place == "fn":
            params = u.params(name)
            fns.append(fn_head(f"unit{name}", params, "String") + " {\n"
                       + "\n".join(ind(u.body(name) + ["return d"])) + "\n}\n")
            call_ = fn_call(f"unit{name}", params, args)
            tests.append(f'test "unit {name}"{" (io: std::Io)" if io else ""} {{\n'
                         + "\n".join(ind(setup + [f"testing::expect({call_} == {lit(want)})"])) + "\n}\n")
            if prog.main:
                main_lines += setup + [f"if {call_} != {lit(want)} {{", "    return 1", "}"]
        else:
            tests.append(f'test "unit {name}"{" (io: std::Io)" if io else ""} {{\n'
                         + "\n".join(ind(setup + u.body(name)
                                         + [f"testing::expect(d == {lit(want)})"])) + "\n}\n")
    if prog.main:
        io = prog.spawns()
        fns.append(f"fn main({'io: std::Io' if io else ''}) u8 {{\n" + "\n".join(ind(main_lines + ["return 0"])) + "\n}\n")
    main = "\n".join([*decls.values(), *fns])
    if re.search(r"\bstd::", main):
        main = "import std\n\n" + main
    test = "\n".join(tests)
    test = ("import std\n" if re.search(r"\bstd::(?!testing)", test) else "") + "import std::testing\n\n" + test
    return {"main.kova": main, "p.test.kova": test}


def source(seed):
    files = render(program(seed))
    return "".join(f"// {name}\n{text}\n" for name, text in files.items())


# ---------------------------------------------------------------------------------------------
# Running

def site(reason):
    """A decline's site: lowering names the iterator kind before one reason of one site."""
    return re.sub(r"^(?:user|std|std container) iterator: ", "", reason)


def known_declines():
    """The decline sites `declines/` records, each with the program that records it."""
    return {site(p.read_text().strip()): p.parent.name for p in sorted(DECLINES.glob("*/decline.txt"))}


@dataclass
class Outcome:
    cls: str        # pass | declined | FINDING | SLIP
    sig: str        # what happened: pass, `decline: REASON`, wrong-value, `panic: …`, a sanitizer's kind, …
    log: str = ""


def declines_in(out):
    """Each distinct reason a run gave for declining, in order: one per declined test."""
    return list(dict.fromkeys(reason.strip() for reason, _ in blockers(out)))


def signature(rc, out, verb):
    """A run's signature: its first decline's reason only if it declined with no sanitizer or heap report."""
    if rc == 125 and (reasons := declines_in(out)) and not (SAN_KIND.search(out) or HEAP.search(out)):
        return "decline: " + reasons[0]
    sig, _ = classify(rc, out)
    if sig == "pass":
        return "pass"
    if sig == "check-error":
        return "slip: " + ",".join(sorted(diagnostic_codes(out)))
    panic = PANIC.search(out)
    if (panic and panic[1].startswith(("expect failed", "expectation failed"))) or (verb == "run" and rc == 1 and sig == "exit1"):
        return "wrong-value"
    if sig == "panic":
        return "panic: " + re.sub(r"\d+", "N", panic[1] if panic else "?")
    return sig


def write_package(pkg, files):
    (pkg / 'src').mkdir()
    (pkg / 'kova.toml').write_text('name = "value_fuzz"\nversion = "0.1.0"\n')
    for name, text in files.items():
        (pkg / 'src' / name).write_text(text)


def check_and_run(kova, pkg, env, files, spawns, has_main, route, known, facts=None, vectors=False):
    actions = []

    def invoke(argv):
        if facts is None:
            return call([str(kova), *argv], pkg, env, TIMEOUT)
        # The reference build enabled lowered verification at compile time.
        if argv[0] != 'check':
            argv = [argv[0], '--internal-verify-lowered', *argv[1:]]
        reports = facts / str(len(actions))
        reports.mkdir()
        rc, out = call([str(kova), *argv], pkg, dict(env, KOVA_INTERNAL_FACTS_CENSUS=str(reports)), TIMEOUT)
        actions.append(dict(argv=argv, rc=rc, output=out))
        (facts / 'actions.json').write_text(json.dumps(dict(input=str(pkg.resolve()), actions=actions)))
        return rc, out

    write_package(pkg, files)
    # a development check formats the files, so the release builds below take what it accepted
    rc, out = invoke(["check", "."])
    log = f"$ kova check .\n{out}\n"
    codes = sorted(diagnostic_codes(out))
    if rc == 1 and set(codes) == {UNDECIDED}:
        return Outcome("undecided", UNDECIDED, log)  # a valid program the checker can't decide: a gap, no wrong value
    if rc != 0 or codes:
        return Outcome("SLIP", "slip: " + ",".join(codes or ["timeout" if rc is None else f"exit{rc}"]), log)
    flags = list(ROUTES[route])
    runs = [["test", "--release", "--internal-checked-heap", *flags, "."]]
    if spawns:
        runs.append(["test", "--release", "--sanitize=thread", *flags, "."])
    if vectors:
        runs.append(["test", *flags, "."])  # development code selects vector constants its own way
    if has_main:
        runs.append(["run", "--release", *flags, "."])
    for argv in runs:
        rc, out = invoke(argv)
        log += f"$ kova {' '.join(argv)}\n{out}\n"
        sig = signature(rc, out, argv[0])
        if sig == "pass":
            continue
        return sort_run(sig, out, known, log)
    return Outcome("pass", "pass", log)


def sort_run(sig, out, known, log=""):
    """A run that didn't pass: a slip, a finding, or declined for known reasons only."""
    if sig.startswith("decline: "):
        # each declined test must decline for a known reason: a known one never hides a new one
        new = [r for r in declines_in(out) if site(r) not in known]
        return Outcome("FINDING", "decline: " + new[0], log) if new else Outcome("declined", sig, log)
    return Outcome("SLIP" if sig.startswith("slip: ") else "FINDING", sig, log)


class Scratch:
    """A /var/tmp work directory: a package directory per worker, TMPDIR and the kova caches."""

    def __init__(self):
        self.root = Path(tempfile.mkdtemp(prefix="kova-value-fuzz-", dir="/var/tmp"))
        (self.root / "tmp").mkdir()
        self.env = dict(os.environ, TMPDIR=str(self.root / "tmp"), XDG_CACHE_HOME=str(self.root / "cache"))
        self.free, self.count, self.lock = [], 0, threading.Lock()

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
            shutil.rmtree(f) if f.is_dir() else f.unlink()
        with self.lock:
            self.free.append(p)

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)


def attempt(kova, scratch, prog, route, known, facts=None):
    if facts is not None:
        facts.mkdir()
        # A report from another seed must never match this package.
        pkg = scratch.root / facts.name
        pkg.mkdir()
    else:
        pkg = scratch.take()
    try:
        return check_and_run(kova, pkg, scratch.env, render(prog), prog.spawns(), prog.main, route, known, facts,
                             prog.vectors())
    finally:
        if facts is None:
            scratch.give(pkg)
        else:
            shutil.rmtree(pkg)


def smaller(prog):
    """Programs one step smaller than `prog` that still check themselves."""
    us, pl = prog.units, prog.placement
    if len(us) > 1:
        for i in range(len(us)):
            yield Prog(us[:i] + us[i + 1:], pl[:i] + pl[i + 1:], prog.main)
    if prog.main:
        yield replace(prog, main=False)
    for i, (u, p) in enumerate(zip(us, pl)):
        def put(v, place=p):
            return Prog(us[:i] + [v] + us[i + 1:], pl[:i] + [place] + pl[i + 1:], prog.main)
        if p == "test":
            yield put(u, "fn")
        if isinstance(u, LoopUnit):
            inner = [a for a in u.acts if a.where == "inner"]
            for a in u.acts:
                if a.where != "inner" or len(inner) > 1:
                    if not (a.kind == "bump" and u.inner == "mvalues"):
                        yield put(replace(u, acts=[b for b in u.acts if b is not a]))
            if u.outer:
                acts = [replace(a, with_outer=False) for a in u.acts if a.where != "outer"]
                yield put(replace(u, outer=None, acts=acts))
            for a in u.acts:
                if a.with_outer:
                    yield put(replace(u, acts=[replace(b, with_outer=False) if b is a else b for b in u.acts]))
            if u.context != "plain":
                acts = [a for a in u.acts if not ACTS.get(a.kind, ((), False, False))[2]]
                if any(a.where == "inner" for a in acts) and not (u.inner == "mvalues" and u.context == "spawn"):
                    yield put(replace(u, context="plain", acts=acts, in_state=frozenset()))
            for n in sorted(u.in_state):
                if len(u.in_state) > 1:
                    yield put(replace(u, in_state=u.in_state - {n}))
        if isinstance(u, FindUnit):
            if u.outer:
                yield put(replace(u, outer=False))
            if len(u.prefixes) > 1:
                yield put(replace(u, prefixes=u.prefixes[:1]))
        if isinstance(u, VectorUnit):
            n = VECTORS[u.lane]
            if len(u.steps) > 1:
                yield put(replace(u, steps=u.steps[:-1]))
            if len(u.xs) > n:
                yield put(replace(u, xs=u.xs[:n]))


def minimise(kova, scratch, prog, route, known, sig, budget=40):
    """The smallest program reached by single steps that keeps signature `sig`."""
    last = None
    progress = True
    while progress and budget > 0:
        progress = False
        for cand in smaller(prog):
            if budget <= 0:
                break
            budget -= 1
            o = attempt(kova, scratch, cand, route, known)
            if o.sig == sig:
                prog, last, progress = cand, o, True
                break
    return prog, last


def slug(sig):
    return re.sub(r"[^a-z0-9]+", "-", sig.lower()).strip("-")[:80]


def save(out_dir, seed, prog, o, mini=None, mini_o=None):
    d = out_dir / "findings" / slug(o.sig) / f"seed-{seed}"
    if d.exists():
        shutil.rmtree(d)
    d.mkdir(parents=True)
    write_package(d, render(prog))
    (d / "run.out").write_text(o.log)
    (d / "finding.txt").write_text(f"seed {seed}: {o.sig}\ngenerator {STAMP}\nreplay: value_fuzz.py replay {seed}\n"
                                   + "".join(f"unit: {t}\n" for t in prog.tags()))
    if mini is not None:
        m = d / "minimised"
        m.mkdir()
        write_package(m, render(mini))
        if mini_o:
            (m / "run.out").write_text(mini_o.log)
    return d


def seed_range(value):
    m = re.fullmatch(r"([0-9]+)\.\.([0-9]+)", value)
    if not m or int(m.group(1)) > int(m.group(2)):
        raise argparse.ArgumentTypeError("expected an inclusive, ascending range A..B")
    return range(int(m.group(1)), int(m.group(2)) + 1)


def cpu_seconds():
    c = resource.getrusage(resource.RUSAGE_CHILDREN)
    return c.ru_utime + c.ru_stime


def cmd_run(a):
    kova = Path(a.kova).resolve(strict=True)
    out_dir = Path(a.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    if a.facts:
        with kova.open('rb') as binary:
            digest = hashlib.file_digest(binary, 'sha256').hexdigest()
        a.facts.mkdir()
        identity = dict(compiler=digest, runtime=str(kova.with_name('kova-runtime').resolve(strict=True)),
                        generator=STAMP)
        (a.facts / 'identity.json').write_text(json.dumps(identity))
    no_core_dumps()
    known = known_declines()
    routes = a.route or ["default"]
    seeds = a.seeds if a.seeds else range(a.start, a.start + 10 ** 9)
    deadline = time.monotonic() + a.minutes * 60 if a.minutes else None
    scratch = Scratch()
    t0, c0 = time.monotonic(), cpu_seconds()
    rows, done, first = [], [], {}    # first: signature -> lowest seed saved
    stop, lock = threading.Event(), threading.Lock()
    it = iter(seeds)

    def worker():
        while not stop.is_set():
            with lock:
                if deadline and time.monotonic() > deadline:
                    return
                seed = next(it, None)
            if seed is None:
                return
            prog = program(seed)
            for route in routes:
                o = attempt(kova, scratch, prog, route, known, a.facts / str(seed) if a.facts else None)
                with lock:
                    rows.append((seed, route, o.cls, o.sig))
                    new = o.cls == "FINDING" and o.sig not in first
                    if new:
                        first[o.sig] = seed
                if o.cls == "FINDING":
                    mini, mo = minimise(kova, scratch, prog, route, known, o.sig) if new else (None, None)
                    d = save(out_dir, seed, prog, o, mini, mo)
                    print(f"value-fuzz: seed {seed} ({route}): {o.sig}; saved {d}", flush=True)
            with lock:
                done.append(seed)
                if len(done) % 100 == 0:
                    print(f"  {len(done)} programs", file=sys.stderr, flush=True)

    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.set())
    try:
        with cf.ThreadPoolExecutor(a.j) as ex:
            for f in [ex.submit(worker) for _ in range(a.j)]:
                f.result()
    finally:
        scratch.close()
    rows.sort()
    with open(out_dir / "results.tsv", "w") as f:
        f.write("seed\troute\tclass\tsignature\n")
        for r in rows:
            f.write("\t".join(map(str, r)) + "\n")
    return summarise(rows, done, t0, c0, known)


def summarise(rows, done, t0, c0, known):
    by = {}
    for seed, _, cls, sig in rows:
        n = by.setdefault((cls, sig), [0, seed])
        n[0] += 1
    count = {c: sum(n for (k, _), (n, _) in by.items() if k == c) for c in ("pass", "undecided", "declined", "FINDING", "SLIP")}
    lo, hi = (min(done), max(done)) if done else (0, -1)
    print(f"value-fuzz: generator {STAMP}, seeds {lo}..{hi}: {len(done)} programs, {count['pass']} passed, "
          f"{count['declined']} declined (known), {count['FINDING']} findings, {count['SLIP']} slips; "
          f"{cpu_seconds() - c0:.0f} CPU-s, {time.monotonic() - t0:.0f} s wall", flush=True)
    for cls, what in (("FINDING", "finding"), ("SLIP", "slip"), ("undecided", "given up"), ("declined", "declined")):
        for (c, sig), (n, seed) in sorted(by.items(), key=lambda kv: (-kv[1][0], kv[1][1])):
            if c == cls:
                extra = f" (repro: declines/{known[site(sig[9:])]})" if cls == "declined" else ""
                print(f"value-fuzz: {what} {n} (seed {seed}): {sig}{extra}", flush=True)
    print(f"value-fuzz: given up as {UNDECIDED}: {count['undecided']} of {len(rows)} valid programs", flush=True)
    failed = too_many_undecided(count["undecided"], len(rows), count["pass"] + count["declined"] + count["FINDING"], UNDECIDED_LIMIT)
    if failed:
        print(f"value-fuzz: FAILED: {failed}", flush=True)
    if done:
        print(f"value-fuzz: the next run starts at --start {hi + 1}", flush=True)
    return 1 if count["FINDING"] or failed else 3 if count["SLIP"] else 2 if count["declined"] else 0


def cmd_replay(a):
    kova = Path(a.kova).resolve(strict=True)
    prog = program(a.seed)
    known = known_declines()
    scratch = Scratch()
    worst = 0
    try:
        for name, text in render(prog).items():
            print(f"// {name}\n{text}")
        for route in a.route or ["default"]:
            o = attempt(kova, scratch, prog, route, known)
            print(o.log)
            print(f"seed {a.seed} ({route}): {o.cls} {o.sig}")
            if o.cls == "FINDING" and a.out:
                mini, mo = minimise(kova, scratch, prog, route, known, o.sig)
                print(f"saved {save(Path(a.out).resolve(), a.seed, prog, o, mini, mo)}")
            worst = max(worst, {"pass": 0, "undecided": 2, "declined": 2, "SLIP": 3, "FINDING": 4}[o.cls])
    finally:
        scratch.close()
    return {4: 1}.get(worst, worst)


def recorded(sig, out, want):
    """A decline-set program's run against its recorded reason `want`: (class, what)."""
    reasons = declines_in(out) if sig.startswith("decline: ") else []
    if reasons == [want]:
        return "known", want
    if sig == "pass":
        return "PASSES", "builds and passes now: move it to tests/cases/"
    if reasons:
        return "CHANGED", "declines with another reason: " + " | ".join(r for r in reasons if r != want)
    return "FINDING", sig


def cmd_declines(a):
    """Each program of `declines/`: does it still decline as `decline.txt` records?"""
    kova = Path(a.kova).resolve(strict=True)
    progs = sorted(p.parent for p in DECLINES.glob("*/decline.txt"))
    scratch = Scratch()
    t0, c0 = time.monotonic(), cpu_seconds()

    def one(job):
        d, route = job
        want = (d / "decline.txt").read_text().strip()
        cwd = scratch.take()
        try:
            rc, out = call([str(kova), "test", "--release", *ROUTES[route], str(d)], cwd, scratch.env, TIMEOUT)
        finally:
            scratch.give(cwd)
        return (d.name, route, *recorded(signature(rc, out, "test"), out, want), out)

    try:
        with cf.ThreadPoolExecutor(a.j) as ex:
            got = list(ex.map(one, [(d, r) for d in progs for r in a.route or ["default"]]))
    finally:
        scratch.close()
    bad = [g for g in got if g[2] != "known"]
    for name, route, cls, what, out in bad:
        print(f"declines: {name} ({route}): {cls}: {what}")
        if cls == "FINDING":
            print("".join("    " + line + "\n" for line in out.splitlines()[-20:]))
    print(f"declines: {len(got)} programs: {len(got) - len(bad)} declined as recorded, {len(bad)} not; "
          f"{cpu_seconds() - c0:.0f} CPU-s, {time.monotonic() - t0:.0f} s wall", flush=True)
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("show")
    s.add_argument("seed", type=int)
    r = sub.add_parser("run")
    r.add_argument("--seeds", type=seed_range)
    r.add_argument("--start", type=int, default=0, help="with --minutes: the first seed")
    r.add_argument("--minutes", type=float, default=0, help="stop taking seeds after this many wall minutes")
    p = sub.add_parser("replay")
    p.add_argument("seed", type=int)
    p.add_argument("--out", default="", help="save a finding (and minimise it) here")
    dcl = sub.add_parser("declines")
    for x in (r, p, dcl):
        x.add_argument("--kova", default=str(KOVA))
        x.add_argument("--route", action="append", choices=sorted(ROUTES), help="how kova builds (repeatable)")
    for x in (r, dcl):
        x.add_argument("-j", type=int, default=2)
    r.add_argument("--facts", type=Path, help="record each default-route invocation and its facts report")
    r.add_argument("--out", default="value-fuzz-out")
    a = ap.parse_args()
    if a.cmd == "show":
        sys.stdout.write(source(a.seed))
        return 0
    if a.cmd == "run":
        if not a.seeds and not a.minutes:
            ap.error("run needs --seeds or --minutes")
        return cmd_run(a)
    if a.cmd == "declines":
        return cmd_declines(a)
    return cmd_replay(a)


if __name__ == "__main__":
    raise SystemExit(main())
