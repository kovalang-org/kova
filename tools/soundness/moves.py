"""Matrix B: moves and partial moves, and what each path may do after.

    kind of value × source place × move form × use after × path shape

Every accepted program runs under the sanitizers, so a part moved out on one path and dropped on
another (each owned value drops once) is checked as well as the verdict.
"""

from dataclasses import dataclass
from kinds import Kind, indent, whole_writes


@dataclass
class Source:
    name: str
    params: str  # run's parameters after `seed`
    call: str  # the test's lines; `{F}` a fresh value of what `make` gives
    setup: str  # run's lines before the move
    place: str  # what moves
    whole: str  # the local the place is part of ("" = the place itself)
    sibling: str = ""  # a field beside the place
    mid: str = ""  # a field between the whole and the place
    movable: bool = True
    cleanup_part: bool = False  # a part of a std::Cleanup value
    var: bool = True  # can the whole be assigned?
    note: str = ""
    loop: str = ""  # the loop head, if the source is an item bound for a pass


SOURCES = [
    Source("local", "", "run(0)", "var v = fresh(1)", "v", ""),
    Source("field", "", "run(0)", "var h = Pair{ a: fresh(1), b: fresh(2), n: 0 }", "h.a", "h", sibling="h.b"),
    Source("field2", "", "run(0)", "var h = Outer{ p: Pair{ a: fresh(1), b: fresh(2), n: 0 }, c: fresh(3) }",
           "h.p.a", "h", sibling="h.p.b", mid="h.p"),
    Source("ownparam", "v: own {K}", "run(0, fresh(1))", "", "v", ""),
    Source("ownfield", "h: own Pair", "run(0, Pair{ a: fresh(1), b: fresh(2), n: 0 })", "", "h.a", "h",
           sibling="h.b"),
    Source("narrowed", "", "run(0)", "var v = maybe(0, fresh(1))\nif v == null {\n    return 0\n}", "v", "",
           note="a narrowed optional"),
    Source("narrowedfield", "", "run(0)",
           "var h = maybe_pair(0, Pair{ a: fresh(1), b: fresh(2), n: 0 })\nif h == null {\n    return 0\n}",
           "h.a", "h", sibling="h.b", note="a narrowed optional field"),
    Source("resultfield", "", "run(0)",
           "var h = pair_or(0, Pair{ a: fresh(1), b: fresh(2), n: 0 })\nif h.error != null {\n    return 0\n}",
           "h.a", "h", sibling="h.b", note="a field of a tested T!E"),
    Source("cleanupfield", "", "run(0)", "var h = Guard{ a: fresh(1), b: fresh(2) }", "h.a", "h", sibling="h.b",
           cleanup_part=True, note="a field of a value that implements std::Cleanup"),
    Source("mutparam", "v: mut {K}", "var v = fresh(1)\nrun(0, mut v)", "", "v", "", movable=False),
    Source("mutfield", "h: mut Pair", "var h = Pair{ a: fresh(1), b: fresh(2), n: 0 }\nrun(0, mut h)", "", "h.a",
           "h", sibling="h.b", movable=False),
    Source("roparam", "v: {K}", "run(0, fresh(1))", "", "v", "", movable=False, var=False),
    Source("item", "", "run(0)", "var xs = List<{K}>.new()\nxs->push(fresh(1))", "xs[0]", "xs", movable=False),
    Source("itertwin", "", "run(0)", "var m = Map<u64, {K}>.new()\nm->put(1, fresh(1))\nm->put(2, fresh(2))",
           "v", "", movable=False, note="a writable iterator's item (control-flow.md, Loops over items)",
           loop="for v in mut m->values()"),
]


@dataclass
class Form:
    name: str
    code: str  # `{P}` the place, `{O}` the word that takes it
    expr: str = ""  # as a bool expression, for `&&`


FORMS = [
    Form("let", "let z = {O}{P}\nsink += rd(0, z)"),
    Form("own", "sink += take(0, {O}{P})", expr="takeb(0, {O}{P})"),
    Form("lit", "let z = Wrap1{{ v: {O}{P} }}\nsink += rd(0, z.v)"),
    Form("push", "var out = List<{K}>.new()\nout->push({O}{P})\nsink += rd(0, out[0])"),
]


@dataclass
class After:
    name: str
    code: str
    uses: str  # what it uses: "place", "whole", "sibling", "mid", "none"; "reassign" gives the place anew
    needs: str = ""  # a source attribute it needs


AFTERS = [
    After("none", "", "none"),
    After("read", "sink += rd(0, {P})", "place"),
    After("again", "sink += take(0, {O}{P})", "place"),
    After("mut", "bump(0, mut {P})", "place"),
    After("whole", "sink += rdw(0, {W})", "whole", needs="whole"),
    After("sibling", "sink += rd(0, {S})", "sibling", needs="sibling"),
    After("mid", "sink += rdm(0, {M})", "mid", needs="mid"),
    After("reassign", "{P} = fresh(5)\nsink += rd(0, {P})", "reassign"),
    After("wholeassign", "{W} = {WF}\nsink += rdw(0, {W})", "wholeassign", needs="whole"),
]


@dataclass
class Path:
    name: str
    code: str  # {M} the move, {A} the use after
    moved_after: bool  # is the place moved where the use after stands, on some path?
    loops: bool = False  # the move stands in a loop body that goes round again
    needs_expr: bool = False


PATHS = [
    Path("straight", "{M}\n{A}", True),
    Path("branch", "if flag() {{\n    {M}\n}}\n{A}", True),
    Path("else", "if flag() {{\n    {M}\n}} else {{\n    {A}\n}}", False),
    Path("return", "if flag() {{\n    {M}\n    return sink\n}}\n{A}", False),
    Path("arm", "match sink {{\n    0 => {{\n        {M}\n    }}\n    _ => {{}}\n}}\n{A}", True),
    Path("loop", "for _ in 0..<2 {{\n    {M}\n}}\n{A}", True, loops=True),
    Path("loopassign", "for _ in 0..<2 {{\n    {M}\n    {P} = fresh(6)\n}}\n{A}", False),
    Path("loopbreak", "for _ in 0..<2 {{\n    {M}\n    break\n}}\n{A}", True),
    Path("andand", "if flag() && {E} {{\n    sink += 1\n}}\n{A}", True, needs_expr=True),
    Path("orelse", "if !flag() || {E} {{\n    sink += 1\n}}\n{A}", True, needs_expr=True),
]


def expect(k: Kind, s: Source, f: Form, a: After, p: Path):
    if k.plain:
        return "accept", "plain data is copied, never moved"
    if s.loop:
        return "reject[move-item|move-field]", "a writable iterator yields a borrowed place, not an owner (control-flow.md, Loops over items)"
    if not s.movable:
        return "reject[move-item|move-field|move-parameter]", "a move out of a borrowed parameter or an item"
    if s.cleanup_part:
        return "reject[move-field]", "no part moves out of a std::Cleanup value"
    if p.loops:
        return "reject[moved]", "a move in a loop body, not given a new value before the next pass"
    if not p.moved_after:
        return "accept", "the use after stands on no path where the place moved"
    if a.uses in ("none", "sibling", "reassign"):
        return "accept", "nothing moved is used: a sibling, or the place given a new value"
    if a.uses == "wholeassign":
        return "accept", "the whole value given a new value"
    if a.uses in ("place", "whole", "mid"):
        return "reject[moved]", "a use of a moved value, or of one a part moved out of"
    raise ValueError(a.uses)


def program(k: Kind, s: Source, f: Form, a: After, p: Path) -> str:
    from gen import HEADER, COMMON

    fmt = dict(P=s.place, O=k.own, W=s.whole, S=s.sibling, M=s.mid, K=k.ty, WF=_whole_fresh(s).replace("List<K>", f"List<{k.ty}>"))
    move = f.code.format(**fmt)
    after = a.code.format(**fmt)
    body = _slots(p.code, fmt, move, after, f.expr.format(**fmt))
    params = s.params.replace("{K}", k.ty)
    setup = s.setup.replace("{K}", k.ty)
    body = whole_writes(body, params)
    if s.loop:
        body = f"{s.loop} {{\n{indent(whole_writes(body, s.place + ': mut'))}\n}}"
    run_body = "var sink: u64 = seed\n" + (setup + "\n" if setup else "") + body + "\nreturn sink"
    call = s.call.replace("{K}", k.ty).split("\n")
    call[-1] = f"testing::expect({call[-1]} != 12345)"
    own = "" if k.plain else "own "
    ownp = "own "  # Pair holds K; plain K makes Pair plain
    if k.plain:
        ownp = ""
    decls = f"""
fn fresh(i: u64) {k.ty} {{
    return fresh_k(i)
}}

fn rd(seed: u64, x: {k.ty}) u64 {{
    return read_k(seed, x)
}}

fn bump(seed: u64, x: mut {k.ty}) bool {{
    return bump_k(seed, mut x)
}}

fn take(seed: u64, x: {own}{k.ty}) u64 {{
    return take_k(seed, {own}x)
}}

fn takeb(seed: u64, x: {own}{k.ty}) bool {{
    return take_k(seed, {own}x) != 12345
}}

struct Pair {{
    a: {k.ty},
    b: {k.ty},
    n: u64,
}}

struct Outer {{
    p: Pair,
    c: {k.ty},
}}

struct Wrap1 {{
    v: {k.ty},
}}

struct Guard implements std::Cleanup {{
    a: {k.ty},
    b: {k.ty},
}}

fn (g: mut Guard)->cleanup() {{
    g.b = fresh(9)
}}

enum Fail implements std::Error {{
    Bad,
}}

fn maybe(_: u64, x: {own}{k.ty}) ?{k.ty} {{
    return x
}}

fn maybe_pair(_: u64, x: {ownp}Pair) ?Pair {{
    return x
}}

fn pair_or(_: u64, x: {ownp}Pair) Pair!Fail {{
    return x
}}

fn rdp(seed: u64, x: Pair) u64 {{
    return seed + read_k(0, x.a) + read_k(0, x.b)
}}

fn rdm(seed: u64, x: Pair) u64 {{
    return rdp(seed, x)
}}
"""
    rdw = _rdw(s, k)
    imports = HEADER if "import std\n" not in k.decls else "import std::mem\nimport std::testing\n"
    return "\n".join([
        imports,
        k.decls,
        k.helpers(),
        COMMON,
        decls,
        rdw,
        f"fn run(seed: u64{', ' if params else ''}{params}) u64 {{\n{indent(run_body)}\n}}\n",
        'test "p" {\n' + indent("\n".join(c.strip() for c in call)) + "\n}\n",
    ])


def _whole_fresh(s: Source) -> str:
    return {
        "field": "Pair{ a: fresh(7), b: fresh(8), n: 0 }",
        "field2": "Outer{ p: Pair{ a: fresh(7), b: fresh(8), n: 0 }, c: fresh(3) }",
        "ownfield": "Pair{ a: fresh(7), b: fresh(8), n: 0 }",
        "narrowedfield": "Pair{ a: fresh(7), b: fresh(8), n: 0 }",
        "resultfield": "Pair{ a: fresh(7), b: fresh(8), n: 0 }",
        "cleanupfield": "Guard{ a: fresh(7), b: fresh(8) }",
        "mutfield": "Pair{ a: fresh(7), b: fresh(8), n: 0 }",
        "item": "List<K>.new()",
    }.get(s.name, "")


def _rdw(s: Source, k: Kind) -> str:
    t = {
        "field": "Pair", "ownfield": "Pair", "narrowedfield": "Pair", "resultfield": "Pair", "mutfield": "Pair",
        "field2": "Outer", "cleanupfield": "Guard", "item": f"List<{k.ty}>",
    }.get(s.name)
    if not t:
        return ""
    if t == "Outer":
        body = "return seed + rdp(0, x.p) + read_k(0, x.c)"
    elif t == "Guard":
        body = "return seed + read_k(0, x.a) + read_k(0, x.b)"
    elif t.startswith("List"):
        body = "var s = seed\nfor y in x {\n    s += read_k(0, y)\n}\nreturn s"
    else:
        body = "return rdp(seed, x)"
    return f"fn rdw(seed: u64, x: {t}) u64 {{\n{indent(body)}\n}}\n"


def _slots(code, fmt, move, after, expr):
    out = []
    for line in code.format(M="\0M", A="\0A", E=expr, P=fmt["P"]).split("\n"):
        st = line.lstrip()
        pad = line[: len(line) - len(st)]
        if st == "\0M":
            out.extend(pad + l for l in move.split("\n"))
        elif st == "\0A":
            out.extend(pad + l for l in after.split("\n") if l)
        else:
            out.append(line)
    return "\n".join(out)


def rows(full=False):
    from kinds import KINDS

    def ok(k, s, f, a, p):
        if s.name.startswith("narrowed") and k.ty.startswith("?"):
            return False
        if a.needs and not getattr(s, a.needs):
            return False
        if a.name == "wholeassign" and not s.var:
            return False
        if p.needs_expr and not f.expr:
            return False
        if k.plain and s.name in ("ownparam", "ownfield"):
            return False  # `own` on plain data doesn't compile
        if not s.var and (p.name == "loopassign" or a.name == "reassign"):
            return False  # a read-only parameter isn't assigned
        return True

    by = {k.name: k for k in KINDS}
    plan = []
    if full:
        plan.append((KINDS, SOURCES, FORMS, AFTERS, PATHS))
    else:
        movable = [s for s in SOURCES if s.movable]
        # one owner kind meets everything
        plan.append(([by["string"]], SOURCES, FORMS, AFTERS, PATHS))
        # four other owners, every movable source × use after × path, moved by `let`
        others = [by[n] for n in ("named", "tracked", "optstring", "optnamed")]
        plan.append((others, movable, [FORMS[0]], AFTERS, PATHS))
        # every kind × source × form, nothing used after, on four paths
        four = [p for p in PATHS if p.name in ("straight", "branch", "loop", "loopassign")]
        plan.append((KINDS, SOURCES, FORMS, [AFTERS[0]], four))
        # plain kinds: every use after, on two paths
        plain = [k for k in KINDS if k.plain]
        plan.append((plain, movable, [FORMS[0]], AFTERS, [PATHS[0], PATHS[5]]))
    seen = set()
    for ks, ss, fs, as_, ps in plan:
        for k in ks:
            for s in ss:
                for f in fs:
                    for a in as_:
                        for p in ps:
                            key = (k.name, s.name, f.name, a.name, p.name)
                            if key in seen or not ok(k, s, f, a, p):
                                continue
                            seen.add(key)
                            yield k, s, f, a, p


def programs(full=False):
    for k, s, f, a, p in rows(full):
        verdict, why = expect(k, s, f, a, p)
        pid = f"m-{k.name}-{s.name}-{f.name}-{a.name}-{p.name}"
        meta = f"kind={k.name} source={s.name} form={f.name} after={a.name} path={p.name}"
        yield pid, program(k, s, f, a, p), verdict, why, meta
