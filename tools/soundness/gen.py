#!/usr/bin/env python3
"""Writes the soundness matrices' programs, one directory each, with its expected verdict.

    gen.py OUT [--matrix views,moves,drops,same-call] [--only SUBSTR]

Each program is `OUT/<id>/p.test.kova` with `OUT/<id>/expect`: `accept|reject[codes] <rule>`,
the codes its reason gives (see `run.py`).
`run.py OUT` then checks, runs and compares them. The axes are tables in `kinds.py`, `views.py`,
`moves.py`, `drops.py` and `same_call.py`; the expected verdict of a row is worked out from design/, in `expect`
beside each table.
"""

import argparse
import os
from pathlib import Path
import shutil
import sys

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import kinds as K  # noqa: E402
import views as V  # noqa: E402
import moves as M  # noqa: E402
import drops as D  # noqa: E402
import same_call as S  # noqa: E402
from kinds import indent  # noqa: E402

HEADER = "import std\nimport std::mem\nimport std::testing\n"

COMMON = """
fn flag() bool {
    return true
}

fn look<T>(x: T) T in x {
    return x
}
"""

# the pull of the `pull` shapes (views.py): 1, 2, then null
PULL = """
fn twice(_: u64, n: mut u64) ?u64 {
    if n >= 2 {
        return null
    }
    n.* += 1
    return n
}
"""


def place_type(kind, holds):
    """The type of the place for a view source and its helpers."""
    k = kind.ty
    own = "" if kind.plain and holds != "List<K>" else "own "
    if holds == "K":
        # A writable name of a narrowed `?K` that sets it to null
        clearq = "" if k.startswith("?") else f"""
fn clearq(seed: u64, x: mut ?{k}) u64 {{
    x.* = null
    return seed
}}
"""
        return k, clearq + f"""
fn fresh(i: u64) {k} {{
    return fresh_k(i)
}}

fn rd(seed: u64, x: {k}) u64 {{
    return read_k(seed, x)
}}

fn bump(seed: u64, x: mut {k}) bool {{
    return bump_k(seed, mut x)
}}

fn take(seed: u64, x: {own}{k}) u64 {{
    return take_k(seed, {kind.own}x)
}}
"""
    if holds == "List<K>":
        t = f"List<{k}>"
        return t, f"""
fn fresh(i: u64) {t} {{
    var xs = List<{k}>.new()
    xs->push(fresh_k(i))
    xs->push(fresh_k(i + 1))
    return xs
}}

fn rd(seed: u64, x: {t}) u64 {{
    var s = seed
    for y in x {{
        s += read_k(0, y)
    }}
    return s
}}

fn bump(seed: u64, x: mut {t}) bool {{
    for n in 0..<64 {{
        x->push(fresh_k(u64(n)))
    }}
    return seed == 0
}}

fn take(seed: u64, x: own {t}) u64 {{
    return rd(seed, x)
}}

fn step(_: u64, xs: {t}, at: mut usize) ?{k} in xs {{
    if at >= xs.len() {{
        return null
    }}
    at.* += 1
    return xs[at - 1]
}}
"""
    if holds == "Map<u64, K>":
        t = f"Map<u64, {k}>"
        return t, f"""
fn fresh(i: u64) {t} {{
    var m = {t}.new()
    m->put(0, fresh_k(i))
    m->put(1, fresh_k(i + 1))
    return m
}}

fn rd(seed: u64, x: {t}) u64 {{
    var s = seed
    for y in x.values() {{
        s += read_k(0, y)
    }}
    return s
}}

fn bump(seed: u64, x: mut {t}) bool {{
    for n in 0..<64 {{
        x->put(u64(n), fresh_k(u64(n)))
    }}
    return seed == 0
}}

fn take(seed: u64, x: own {t}) u64 {{
    return rd(seed, x)
}}
"""
    if holds == "Wrap":
        return "Wrap", f"""
enum Wrap {{
    A {{
        v: {k},
    }},
    B,
}}

fn fresh(i: u64) Wrap {{
    return Wrap.A{{ v: fresh_k(i) }}
}}

fn rd(seed: u64, x: Wrap) u64 {{
    match x {{
        Wrap.B => return seed
        Wrap.A => return seed + read_k(0, x.v)
    }}
}}

fn bump(seed: u64, x: mut Wrap) bool {{
    x.* = Wrap.A{{ v: fresh_k(50) }}
    return seed == 0
}}

fn take(seed: u64, x: {own}Wrap) u64 {{
    return rd(seed, x)
}}
"""
    raise ValueError(holds)


def holder_decls(h, pt, plain=False):
    """Declarations a holder needs, its fresh value and `hbump`."""
    out = []
    hf = ""
    if h.name in ("field", "mutfield", "roparam"):
        out.append(f"struct Slot {{\n    v: {pt},\n    other: u64,\n}}\n")
        out.append("fn hbump(seed: u64, h: mut Slot) bool {\n    h.v = fresh(60)\n    return seed == 0\n}\n")
        hf = "Slot{ v: fresh(61), other: 0 }"
    elif h.name == "gfield":
        out.append("struct Holder<T> {\n    v: T,\n    other: u64,\n}\n")
        out.append(f"fn hbump(seed: u64, h: mut Holder<{pt}>) bool {{\n    h.v = fresh(60)\n    return seed == 0\n}}\n")
        hf = f"Holder<{pt}>{{ v: fresh(61), other: 0 }}"
    elif h.name == "item":
        out.append(f"fn hbump(seed: u64, h: mut List<{pt}>) bool {{\n    for n in 0..<64 {{\n        h->push(fresh(u64(n)))\n"
                   "    }\n    return seed == 0\n}\n")
        hf = f"List<{pt}>.new()"
    elif h.name == "mapval":
        out.append(f"fn hbump(seed: u64, h: mut Map<String, {pt}>) bool {{\n    for n in 0..<64 {{\n"
                   f'        h->put("key ${{n}}", fresh(u64(n)))\n    }}\n    return seed == 0\n}}\n')
        hf = f"Map<String, {pt}>.new()"
    elif h.name == "hmitem":
        out.append(f"fn hbump(seed: u64, h: mut std::HandleMap<{pt}>) bool {{\n    for n in 0..<64 {{\n"
                   "        h->add(fresh(u64(n)))\n    }\n    return seed == 0\n}\n")
        hf = f"std::HandleMap<{pt}>.new()"
    elif h.name == "tested":
        own = "" if plain else "own "
        out.append(f"enum Fail implements std::Error {{\n    Bad,\n}}\n")
        out.append(f"fn ok_or(_: u64, x: {own}{pt}) {pt}!Fail {{\n    return x\n}}\n")
    elif h.name == "narrowed":
        own = "" if plain else "own "
        out.append(f"fn maybe(_: u64, x: {own}{pt}) ?{pt} {{\n    return x\n}}\n")
    ht = {"field": "Slot", "mutfield": "Slot", "roparam": "Slot", "gfield": f"Holder<{pt}>", "item": f"List<{pt}>"}.get(h.name)
    if ht:
        rv = "x[0]" if h.name == "item" else "x.v"
        out.append(f"fn rdh(seed: u64, x: {ht}) u64 {{\n    return rd(seed, {rv})\n}}\n")
    return "\n".join(out), hf


def views_program(kind, h, v, t, s):
    pt, pt_helpers = place_type(kind, v.holds)
    hdecls, hf = holder_decls(h, pt, V.pt_plain(kind, v))
    # `{WO}`: the word before the view `w` where it owns what it holds, a `for let` item popped; `{W}`
    # what a touch of the view gives away, `w` or a part of it.
    fmt = dict(P=h.place, O="" if V.pt_plain(kind, v) else "own ", WO=kind.own if v.owns else "", W=v.given, H=h.holder, F2="fresh(2)", HF=hf, K={"mapval": '"k"', "hmitem": "hd"}.get(h.name, ""),
               T=kind.ty)
    fmt["G"] = h.grow.format(**fmt)
    # A place written through a lookup's twin, `m->at(hd)`, whole with `.*`.
    wplace = h.wplace or h.place
    wfmt = dict(fmt, P=wplace + ".*" if h.wplace and t.name == "assign" else wplace)
    touch = t.code.format(**(wfmt if t.changes and not t.moves else fmt))
    vfmt = dict(fmt, P=wplace) if v.borrow == "mut" or "{P}->" in v.open + v.bind else fmt
    read = f"testing::expect({v.read} == w0)"
    if v.bind:
        before = f"let w = {v.bind.format(**vfmt)}\nlet w0 = {v.read}"
    else:
        before = ""
    expr = t.expr.format(**(wfmt if t.changes and not t.moves else fmt))
    body_core = s.code.format(T=indent(touch).strip("\n").lstrip(), R=read, E=expr)
    # re-indent multi-line touches inside the shape: format put the first line at the slot's
    # indentation, so indent the rest to match
    body_core = _reindent_slots(s.code, touch, read, expr)
    if v.bind:
        body = before + "\n" + body_core
    else:
        opened = v.open.format(**vfmt)
        inner = f"let w0 = {v.read}\n" + body_core
        depth = 2 if v.holds == "Wrap" else 1
        body = opened + indent(inner, depth) + "\n" + v.close
    setup = h.setup.format(F="fresh(1)", T=pt)
    params = h.params.format(T=pt)
    run_body = "var sink: u64 = seed\n" + (setup + "\n" if setup else "") + K.whole_writes(body, params) + "\nreturn sink"
    call = h.call.format(F="fresh(1)", T=pt)
    extra = ""
    if v.name == "vstruct":
        extra = f"struct Views {{\n    a: {kind.ty},\n    n: u64,\n}}\n"
    look_k = f"fn look_k(_: u64, x: {kind.ty}) {kind.ty} in x {{\n    return x\n}}\n"
    if v.name == "mutres":
        look_k += f"\nfn put_k(_: u64, x: mut {kind.ty}) mut {kind.ty} in x {{\n    return x\n}}\n"
    # For a place beside an error, `run` passes the error up, and the test passes it on
    fails = v.name == "mutrese"
    if fails:
        # an optional before `!` is in parentheses (errors.md)
        value = f"({kind.ty})" if kind.ty.startswith("?") else kind.ty
        look_k += (f"\nenum PutError implements std::Error {{\n    Gone,\n}}\n\nfn put_ke(seed: u64, x: mut {kind.ty}) mut {value}!PutError in x {{\n"
                   f"    if seed == 7 {{\n        return PutError.Gone\n    }}\n    return x\n}}\n")
    call_lines = call.split("\n")
    call_lines[-1] = call_lines[-1].strip()
    if fails:
        call_lines[-1:] = [f"let got = try {call_lines[-1]}", "testing::expect(got != 12345)"]
    else:
        call_lines[-1] = f"testing::expect({call_lines[-1]} != 12345)"
    test_body = "\n".join(l.strip() for l in call_lines)
    src = "\n".join([
        HEADER if "import std\n" not in kind.decls else "import std::mem\nimport std::testing\n",
        kind.decls,
        kind.helpers(),
        COMMON,
        PULL,
        look_k,
        pt_helpers,
        hdecls,
        extra,
        f"fn run(seed: u64{", " if params else ""}{params}) u64{"!PutError" if fails else ""} {{\n{indent(run_body)}\n}}\n",
        f'test "p" {{\n{indent(test_body)}\n}}\n',
    ])
    return src


def _reindent_slots(code, touch, read, expr):
    """Formats a shape, indenting each multi-line slot to the column its `{T}` or `{R}` stands at."""
    out = []
    for line in code.format(T="\0T", R="\0R", E=expr).split("\n"):
        stripped = line.lstrip()
        pad = line[: len(line) - len(stripped)]
        if stripped == "\0T":
            out.extend(pad + l for l in touch.split("\n"))
        elif stripped == "\0R":
            out.extend(pad + l for l in read.split("\n"))
        else:
            out.append(line)
    return "\n".join(out)


def write(out, pid, src, verdict, why, meta):
    d = os.path.join(out, pid)
    os.mkdir(d)  # A duplicate ID must not overwrite another program.
    with open(os.path.join(d, "p.test.kova"), "w") as f:
        f.write(src)
    with open(os.path.join(d, "expect"), "w") as f:
        f.write(f"{verdict} {why}\n{meta}\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--inventory", type=Path, help="record the expected rows and native modes before checking")
    ap.add_argument("--matrix", default="views,moves,drops,same-call")
    ap.add_argument("--only", default="", help="only programs whose id contains this")
    ap.add_argument("--full", action="store_true", help="the whole product, not the plan's slices")
    a = ap.parse_args()
    if os.path.isdir(a.out):
        shutil.rmtree(a.out)
    os.makedirs(a.out)
    inventory = {}
    if a.inventory:
        import slices
        from packs import shape
    n = 0
    for m in a.matrix.split(","):
        mod = {"views": V, "moves": M, "drops": D, "same-call": S}[m]
        for pid, src, verdict, why, meta in mod.programs(full=a.full):
            if a.only and a.only not in pid:
                continue
            write(a.out, pid, src, verdict, why, meta)
            if a.inventory:
                expected = verdict.partition('[')[0]
                key = shape(pid, expected, src.encode())
                inventory[pid] = dict(digest=slices.row_digest(Path(a.out) / pid, lambda: False),
                                      expected=expected, expect=verdict, group=key.group, modes=key.modes)
            n += 1
    if a.inventory:
        slices.atomic_write(a.inventory, slices.json_text(inventory))
    print(f"{n} programs in {a.out}")


if __name__ == "__main__":
    main()
