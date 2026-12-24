"""Matrix C: drops on every way out of a scope.

    kind of value × what happened to it (whole, moved, part moved, on one path …) × exit × nesting

Every program is expected to compile (a few are rejected by rule, named in `expect`); each runs under
the sanitizers, which see a drop missed (LeakSanitizer) or made twice (double free, use after free).
As described in design/memory.md (Ownership and drops), every owned value is dropped once: at the end of its scope, when assigned over, and
at a `return`, `break`, `continue` or `try` that leaves it, and not after it moved, in one branch or every one.
"""

from dataclasses import dataclass
from kinds import Kind, indent


@dataclass
class State:
    name: str
    code: str
    needs: str = ""  # "struct": K is a struct or an enum (for `indirect`)
    note: str = ""


STATES = [
    State("whole", "var v = fresh(1)\nsink += rd(0, v)"),
    State("moved", "var v = fresh(1)\nsink += take(0, own v)"),
    State("movedbranch", "var v = fresh(1)\nif flag() {\n    sink += take(0, own v)\n}"),
    State("movednot", "var v = fresh(1)\nif !flag() {\n    sink += take(0, own v)\n}"),
    State("reassigned", "var v = fresh(1)\nsink += rd(0, v)\nv = fresh(2)"),
    State("reassignmoved", "var v = fresh(1)\nsink += take(0, own v)\nv = fresh(2)"),
    State("partial", "var h = Pair{ a: fresh(1), b: fresh(2), n: 0 }\nsink += take(0, own h.a)"),
    State("partialbranch", "var h = Pair{ a: fresh(1), b: fresh(2), n: 0 }\nif flag() {\n    sink += take(0, own h.a)\n}"),
    State("partialnot", "var h = Pair{ a: fresh(1), b: fresh(2), n: 0 }\nif !flag() {\n    sink += take(0, own h.a)\n}",
          note="`flag()` is true: the run takes the path the part stays on"),
    State("partialboth", "var h = Pair{ a: fresh(1), b: fresh(2), n: 0 }\nsink += take(0, own h.a)\nsink += take(0, own h.b)"),
    State("partialrefill", "var h = Pair{ a: fresh(1), b: fresh(2), n: 0 }\nsink += take(0, own h.a)\nh.a = fresh(3)"),
    State("partialdeep", "var h = Outer{ p: Pair{ a: fresh(1), b: fresh(2), n: 0 }, c: fresh(3) }\n"
          "sink += take(0, own h.p.a)"),
    State("partialmid", "var h = Outer{ p: Pair{ a: fresh(1), b: fresh(2), n: 0 }, c: fresh(3) }\n"
          "let p = own h.p\nsink += take(0, own p.b)"),
    State("narrowedpart", "var h = maybe_pair(0, Pair{ a: fresh(1), b: fresh(2), n: 0 })\nif h == null {\n"
          "    return sink\n}\nsink += take(0, own h.a)", note="move a field after testing the tag"),
    State("narrowedwhole", "var o = maybe(0, fresh(1))\nif o != null {\n    sink += take(0, own o)\n}"),
    State("resultpart", "var h = pair_or(0, Pair{ a: fresh(1), b: fresh(2), n: 0 })\nif h.error != null {\n"
          "    return sink\n}\nsink += take(0, own h.a)", note="move a field after testing the tag"),
    State("trypart", "var h = try pair_or(0, Pair{ a: fresh(1), b: fresh(2), n: 0 })\nsink += take(0, own h.a)"),
    State("variant", "let e = Wrap.A{ v: fresh(1), w: fresh(2) }\nmatch e {\n    Wrap.B => {}\n"
          "    Wrap.A => sink += take(0, own e.v)\n}", note="a partial move of a narrowed variant field"),
    State("varianttwo", "let e = Wrap.A{ v: fresh(1), w: fresh(2) }\nmatch e {\n    Wrap.B => {}\n"
          "    Wrap.A => {\n        sink += take(0, own e.w)\n        sink += rd(0, e.v)\n    }\n}"),
    State("replaced", "var xs = List<K>.new()\nxs->push(fresh(1))\nxs->push(fresh(2))\n"
          "let old = mem::replace(mut xs[0], fresh(3))\nsink += take(0, own old)"),
    State("swapped", "var a = fresh(1)\nvar b = fresh(2)\nmem::swap(mut a, mut b)\nsink += take(0, own a)"),
    State("coalesce", "let o = maybe(0, fresh(1))\nlet z = own o ?? fresh(2)\nsink += rd(0, z)"),
    State("coalescefield", "let z = (maybe_pair(0, Pair{ a: fresh(1), b: fresh(2), n: 0 }) ?? "
          "Pair{ a: fresh(3), b: fresh(4), n: 0 }).a\nsink += rd(0, z)", note="a field moves out of a temporary; its siblings drop"),
    State("newfield", "let z = make_pair(0).a\nsink += rd(0, z)", note="a field moves out of a temporary; its siblings drop"),
    State("litfield", "let z = Pair{ a: fresh(1), b: fresh(2), n: 0 }.b\nsink += rd(0, z)"),
    State("indirectpart", "var h = Ind{ a: fresh(1), b: fresh(2) }\nsink += take(0, own h.a)", needs="struct",
          note="a partial move through an indirect field"),
    State("indirectrefill", "var h = Ind{ a: fresh(1), b: fresh(2) }\nsink += take(0, own h.a)\nh.a = fresh(3)",
          needs="struct"),
    State("indirectassign", "var h = Ind{ a: fresh(1), b: fresh(2) }\nh.a = fresh(3)", needs="struct",
          note="overwriting an indirect field drops its old value"),
    State("indirectswap", "var h = Ind{ a: fresh(1), b: fresh(2) }\nvar o = fresh(3)\nmem::swap(mut h.a, mut o)",
          needs="struct"),
    State("listed", "var xs = List<K>.new()\nxs->push(fresh(1))\nlet m = xs->pop()\nif m != null {\n"
          "    sink += take(0, own m)\n}"),
]


@dataclass
class Exit:
    name: str
    code: str
    nest: str = ""  # needs this nesting ("loop")


EXITS = [
    Exit("end", ""),
    Exit("return", "if flag() {\n    return sink\n}"),
    Exit("tryfail", "try fails(0, flag())"),
    Exit("trypass", "try fails(0, !flag())"),
    Exit("break", "if flag() {\n    break\n}", nest="loop"),
    Exit("continue", "if flag() {\n    continue\n}", nest="loop"),
    Exit("panicnot", "if !flag() {\n    panic(\"never\")\n}"),
]


@dataclass
class Nest:
    name: str
    open: str
    close: str


NESTS = [
    Nest("none", "", ""),
    Nest("if", "if flag() {", "}"),
    Nest("loop", "for _ in 0..<2 {", "}"),
    Nest("arm", "match sink {\n    0 => {", ""),
    Nest("loop2", "for _ in 0..<2 {\n    for _ in 0..<2 {", "    }\n}"),
    # The state's struct is an item an iterator gives, not a local
    Nest("loopitem", "", "}"),
]


def is_struct(k: Kind) -> bool:
    return k.ty[0].isupper() and k.ty != "String" and not k.ty.startswith("List")


# The first line of a state that moves parts of a struct, and the loop that gives such a struct
ITEMS = {
    "var h = Pair{ a: fresh(1), b: fresh(2), n: 0 }\n": "for h in pairs(2) {\n",
    "var h = Outer{ p: Pair{ a: fresh(1), b: fresh(2), n: 0 }, c: fresh(3) }\n": "for h in outers(2) {\n",
}


def as_item(s: State) -> str:
    """The state with its struct given by an iterator, up to the loop's `}`; "" where it isn't one, or is written to."""
    for line, loop in ITEMS.items():
        if s.code.startswith(line) and "h.a = " not in s.code:
            return loop + indent(s.code.removeprefix(line))
    return ""


def expect(k: Kind, s: State, e: Exit, n: Nest):
    return "accept", "a valid program: every owned value dropped once on each way out"


def program(k: Kind, s: State, e: Exit, n: Nest) -> str:
    from gen import HEADER, COMMON

    inner = s.code.replace("List<K>", f"List<{k.ty}>") + ("\n" + e.code if e.code else "")
    if n.name == "none":
        body = inner
    elif n.name == "arm":
        body = "match sink {\n    0 => {\n" + indent(inner, 2) + "\n    }\n    _ => {}\n}"
    elif n.name == "loopitem":
        body = as_item(s) + ("\n" + indent(e.code) if e.code else "") + "\n}"
    elif n.name == "loop2":
        body = "for _ in 0..<2 {\n    for _ in 0..<2 {\n" + indent(inner, 2) + "\n    }\n}"
    else:
        body = n.open + "\n" + indent(inner) + "\n" + n.close
    run_body = "var sink: u64 = seed\n" + body + "\nreturn sink"
    own = "" if k.plain else "own "
    ind = ""
    if is_struct(k) and k.ty != "String":
        ind = f"struct Ind {{\n    a: indirect {k.ty},\n    b: {k.ty},\n}}\n"
    decls = f"""
fn fresh(i: u64) {k.ty} {{
    return fresh_k(i)
}}

fn rd(seed: u64, x: {k.ty}) u64 {{
    return read_k(seed, x)
}}

fn take(seed: u64, x: {own}{k.ty}) u64 {{
    return take_k(seed, {own}x)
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

enum Wrap {{
    A {{
        v: {k.ty},
        w: {k.ty},
    }},
    B,
}}

{ind}
enum Fail implements std::Error {{
    Bad,
}}

fn fails(_: u64, yes: bool) !Fail {{
    if yes {{
        return Fail.Bad
    }}
}}

fn maybe(_: u64, x: {own}{k.ty}) ?{k.ty} {{
    return x
}}

fn maybe_pair(_: u64, x: own Pair) ?Pair {{
    return x
}}

fn pair_or(_: u64, x: own Pair) Pair!Fail {{
    return x
}}

fn make_pair(i: u64) Pair {{
    return Pair{{ a: fresh(i), b: fresh(i + 1), n: 0 }}
}}

iterator pairs(n: u64) Pair {{
    for i in 0..<n {{
        yield make_pair(i)
    }}
}}

iterator outers(n: u64) Outer {{
    for i in 0..<n {{
        yield Outer{{ p: make_pair(i), c: fresh(3) }}
    }}
}}
"""
    imports = HEADER if "import std\n" not in k.decls else "import std::mem\nimport std::testing\n"
    return "\n".join([
        imports,
        k.decls,
        k.helpers(),
        COMMON,
        decls,
        f"fn run(seed: u64) u64!Fail {{\n{indent(run_body)}\n}}\n",
        'test "p" {\n    let r = run(0)\n    if r.error == null {\n        testing::expect(r != 12345)\n    }\n}\n',
    ])


def rows(full=False):
    from kinds import KINDS

    owners = [k for k in KINDS if not k.plain]
    for k in owners:
        for s in STATES:
            if s.needs == "struct" and not is_struct(k):
                continue
            if s.name in ("narrowedpart", "narrowedwhole", "coalesce", "coalescefield") and k.ty.startswith("?"):
                continue
            for e in EXITS:
                for n in NESTS:
                    if e.nest and not n.name.startswith("loop"):
                        continue
                    if n.name == "loopitem" and not as_item(s):
                        continue
                    if not full and n.name in ("if", "loop2", "loopitem") and k.name not in ("string", "tracked"):
                        continue
                    yield k, s, e, n


def programs(full=False):
    yield from literal_loops()
    yield from literal_loop_refusals()
    for k, s, e, n in rows(full):
        verdict, why = expect(k, s, e, n)
        pid = f"d-{k.name}-{s.name}-{e.name}-{n.name}"
        meta = f"kind={k.name} state={s.name} exit={e.name} nest={n.name}"
        yield pid, program(k, s, e, n), verdict, why, meta


# The borrowed parameter and the two fresh owners are literal parts, not locals of
# the body: continue must keep them all, but every exit from the loop drops the owners.
LITERAL_EXITS = [
    ("end", "", False),
    ("break", "break", True),
    ("continue", "continue", False),
    ("return", "return sum", True),
    ("tryfail", "try fail_at(0, i)", True),
]


def literal_loops():
    from kinds import KINDS

    for k in KINDS:
        if k.name not in ("string", "named", "tracked", "list"):
            continue
        for exit_name, code, first_only in LITERAL_EXITS:
            ident = f"d-{k.name}-literal-loop-{exit_name}"
            # Exit on the first pass, while the two new parts are still live.
            result = "run(0, a)"
            extra = ""
            ret = "u64"
            before = ""
            if exit_name == "tryfail":
                extra = """enum Fail implements std::Error {
    Gone,
}

fn fail_at(want: usize, at: usize) !Fail {
    if want == at {
        return Fail.Gone
    }
}
"""
                ret = "u64!Fail"
                before = "i, "
                assertion = f"testing::expect({result}.error != null)"
            else:
                expected = "read_k(0, a)"
                if not first_only:
                    expected += " + read_k(0, fresh_k(2)) + read_k(0, fresh_k(3))"
                assertion = f"testing::expect({result} == {expected})"
            imports = "import std::testing" if "import std\n" in k.decls else "import std\nimport std::testing"
            src = f"""{imports}

{k.decls}
{k.helpers()}
{extra}
fn run(seed: u64, a: {k.ty}) {ret} {{
    var sum = seed
    for {before}x in [a, fresh_k(2), fresh_k(3)] {{
        sum += read_k(0, x)
{indent(code, 2)}
    }}
    return sum
}}

test "p" {{
    let a = fresh_k(1)
    {assertion}
}}
"""
            yield ident, src, "accept", "literal borrows last through the loop; drop new parts on exit", f"kind={k.name} exit={exit_name}"


def literal_loop_refusals():
    # Fresh parts make the backing storage end with the loop regardless of the
    # lifetime of the borrowed parameter.
    loop = 'for x in [a, "${a}!", "${a}?"]'
    cases = {
        "change": ("a: own String", "usize", f'{loop} {{\n    a = "changed"\n    return x.len()\n}}\nreturn a.len()'),
        "move": ("a: own String", "String", f'{loop} {{\n    if x.len() > 0 {{\n        return a\n    }}\n}}\nreturn a'),
        "struct": ("a: String", "Saved", f'{loop} {{\n    return Saved{{ text: x }}\n}}\nreturn Saved{{ text: "" }}'),
        "list": ("a: String", "List<String>", f'var xs = List<String>.new()\n{loop} {{\n    xs->push(x)\n}}\nreturn xs'),
        "spawn-own": ("a: String, io: std::Io", "", f'taskgroup (io) {{\n    {loop} {{\n        spawn keep(own x)\n    }}\n}}'),
        "spawn-borrow": ("a: String, io: std::Io", "", f'taskgroup (io) {{\n    {loop} {{\n        spawn read(x)\n    }}\n}}'),
        "view": ("a: String", "String in a", f'{loop} {{\n    return x\n}}\nreturn a'),
    }
    helpers = {
        "struct": "struct Saved {\n    text: String,\n}\n\n",
        "spawn-own": "import std\nimport std::testing\n\nfn keep(x: own String) {\n    let saved = own x\n    testing::expect(saved.len() > 0)\n}\n\n",
        "spawn-borrow": "import std\nimport std::testing\n\nfn read(x: String) {\n    testing::expect(x.len() > 0)\n}\n\n",
    }
    codes = {
        "change": "loop-change", "move": "loop-change", "struct": "view-return", "list": "view-store",
        "spawn-own": "view-store", "spawn-borrow": "spawn-borrow", "view": "view-lies",
    }
    for case, (args, ret, body) in cases.items():
        src = f"{helpers.get(case, '')}fn run({args}) {ret + ' ' if ret else ''}{{\n{indent(body)}\n}}\n\n"
        if not ret:
            src += 'test "p" (sim: testing::World) {\n    let io: std::Io = sim.io()\n    run("a", io)\n}\n'
        else:
            arg = '"a".clone()' if args == "a: own String" else '"a"'
            src += f'test "p" {{\n    let _result = run({arg})\n}}\n'
        yield f"d-string-literal-loop-{case}", src, f"reject[{codes[case]}]", "a loop's borrowed parts cannot change, move or escape", f"case={case}"
