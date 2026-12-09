"""The kinds of value the soundness matrices put in a place.

Each kind is a type `K` with the helpers every generated program calls:

    fresh_k(i)              a new value, its heap parts (if any) on the heap
    read_k(seed, x)         a deep read: every byte the value owns, so ASan sees a dead one
    bump_k(seed, mut x)     a change that reallocates what the value owns (a bool, for `&&`)
    take_k(seed, own x)     takes the value and drops it

`seed` comes first so no helper is "attached" to `K` (the `attach` rule). A row adds a kind by adding
an entry here; nothing else names one.
"""

import re
from dataclasses import dataclass, field

LONG = "a text long enough that it lives on the heap"


@dataclass
class Kind:
    name: str  # short id, used in program names
    ty: str  # the type as written
    decls: str  # the type's declarations (and anything it needs)
    fresh_body: str  # body of `fn fresh_k(i: u64) K`
    read_body: str  # body of `fn read_k(seed: u64, x: K) u64`
    bump_body: str  # body of `fn bump_k(seed: u64, x: mut K) bool`, before `return true`
    plain: bool  # plain data (design/memory.md, Copies and moves): copied, never moved
    cleanup: bool = False  # implements std::Cleanup: no part moves out
    slice_ty: str = ""  # the type of `x[0..]`, if it has slices
    trim: bool = False  # has `.trim()`
    view_struct: bool = False  # may be a field of a struct literal of views
    read_ty: str = ""  # the parameter type of read_k, if not `ty` (a slice reads one)
    tags: set = field(default_factory=set)

    @property
    def own(self) -> str:
        """The word before a place of this kind whose value is taken: none on plain data, which is
        copied (design/memory.md, Names for places)."""
        return "" if self.plain else "own "

    def helpers(self) -> str:
        rt = self.read_ty or self.ty
        return f"""
fn fresh_k(i: u64) {self.ty} {{
{indent(self.fresh_body)}
}}

fn read_k(seed: u64, x: {rt}) u64 {{
{indent(self.read_body)}
}}

fn bump_k(seed: u64, x: mut {self.ty}) bool {{
{indent(self.bump_body)}
    return seed == 0
}}

fn take_k(seed: u64, x: {"" if self.plain else "own "}{self.ty}) u64 {{
    let y = {self.own}x
    return seed + read_k(seed, y)
}}
"""


def indent(s: str, n: int = 1) -> str:
    pad = "    " * n
    return "\n".join(pad + line if line else line for line in s.strip("\n").split("\n"))


BYTES = """var s: u64 = seed
for b in {x}.bytes() {{
    s += u64(b)
}}
return s"""

KINDS = [
    Kind("u64", "u64", "", "return i + 7", "return seed + x", "x.* += 1", plain=True),
    Kind(
        "small",
        "Small",
        "struct Small {\n    a: u64,\n    b: u64,\n}\n",
        "return Small{ a: i, b: i + 1 }",
        "return seed + x.a + x.b",
        "x.a += 1",
        plain=True,
    ),
    Kind(
        "big",
        "Big",
        "struct Big {\n    a: [8]u64,\n    b: u64,\n}\n",
        "return Big{ a: [i, i, i, i, i, i, i, i + 1], b: i }",
        "var s = seed + x.b\nfor v in x.a {\n    s += v\n}\nreturn s",
        "x.a[7] += 1",
        plain=True,
    ),
    Kind(
        "string",
        "String",
        "",
        f'return "{LONG} ${{i}}"',
        BYTES.format(x="x"),
        f'x.* = "{LONG}, and then some more of it"',
        plain=False,
        slice_ty="String",
        trim=True,
        view_struct=True,
    ),
    Kind(
        "list",
        "List<u64>",
        "",
        "var xs = List<u64>.new()\nxs->push(i)\nxs->push(i + 1)\nreturn xs",
        "var s = seed\nfor v in x {\n    s += v\n}\nreturn s",
        "for n in 0..<64 {\n    x->push(u64(n))\n}",
        plain=False,
        slice_ty="[]u64",
        read_ty="[]u64",
    ),
    Kind(
        "named",
        "Named",
        "struct Named {\n    id: u64,\n    name: String,\n}\n",
        f'return Named{{ id: i, name: "{LONG} ${{i}}" }}',
        BYTES.format(x="x.name") .replace("var s: u64 = seed", "var s: u64 = seed + x.id"),
        f'x.name = "{LONG}, and then some more of it"',
        plain=False,
    ),
    Kind(
        "optstring",
        "?String",
        "",
        f'if i == 99 {{\n    return null\n}}\nreturn "{LONG} ${{i}}"',
        "if x == null {\n    return seed\n}\n" + BYTES.format(x="x"),
        f'x.* = "{LONG}, and then some more of it"',
        plain=False,
        view_struct=True,
    ),
    # A nullable record: a view of it, or a copy out of it, starts at a place that may hold null
    Kind(
        "optnamed",
        "?Named",
        "struct Named {\n    id: u64,\n    name: String,\n}\n",
        f'if i == 99 {{\n    return null\n}}\nreturn Named{{ id: i, name: "{LONG} ${{i}}" }}',
        "if x == null {\n    return seed\n}\n"
        + BYTES.format(x="x.name").replace("var s: u64 = seed", "var s: u64 = seed + x.id"),
        f'x.* = Named{{ id: 9, name: "{LONG}, and then some more of it" }}',
        plain=False,
    ),
    Kind(
        "shape",
        "Shape",
        "enum Shape {\n    Dot,\n    Text {\n        s: String,\n    },\n}\n",
        f'if i == 99 {{\n    return Shape.Dot\n}}\nreturn Shape.Text{{ s: "{LONG} ${{i}}" }}',
        "match x {\n    Shape.Dot => return seed\n    Shape.Text => {\n"
        + indent(BYTES.format(x="x.s"), 2)
        + "\n    }\n}",
        f'x.* = Shape.Text{{ s: "{LONG}, and then some more of it" }}',
        plain=False,
    ),
    Kind(
        "tracked",
        "Tracked",
        "import std\n\nstruct Tracked implements std::Cleanup {\n    name: String,\n}\n\n"
        "fn (t: mut Tracked)->cleanup() {\n    t.name = \"\"\n}\n",
        f'return Tracked{{ name: "{LONG} ${{i}}" }}',
        BYTES.format(x="x.name"),
        f'x.name = "{LONG}, and then some more of it"',
        plain=False,
        cleanup=True,
    ),
    Kind(
        "node",
        "Node",
        "struct Node {\n    v: u64,\n    next: Tail,\n}\n\nenum Tail {\n    End,\n    More {\n"
        "        n: indirect Node,\n    },\n}\n",
        "return Node{ v: i, next: Tail.More{ n: Node{ v: i + 1, next: Tail.End } } }",
        "let s = seed + x.v\nmatch x.next {\n    Tail.End => return s\n    Tail.More => "
        "return s + x.next.n.v\n}",
        "x.next = Tail.More{ n: Node{ v: 9, next: Tail.More{ n: Node{ v: 10, next: Tail.End } } } }",
        plain=False,
    ),
]

BY_NAME = {k.name: k for k in KINDS}


def whole_writes(code: str, params: str) -> str:
    """`code` with each whole write of a `mut` parameter of `params`, `v = …` or `v += …`, written
    through it, `v.* = …` (design/memory.md, Names for places)."""
    for name in re.findall(r"(\w+): mut\b", params):
        code = re.sub(rf"^(\s*){name}(\s*(?:[-+*/%&|^]|<<|>>)?=(?!=))", rf"\1{name}.*\2", code, flags=re.M)
    return code
