"""One writer across operands (design/memory.md): place form × mode, in both orders."""

from dataclasses import dataclass
from itertools import product

from kinds import indent


@dataclass(frozen=True)
class Form:
    name: str
    ty: str
    expr: str
    bind: str = ""
    enter: str = ""
    leave: str = ""
    no_mut: str = ""
    no_own: str = ""


# All forms are reached from the same Bag unless the row explicitly tests independent
# owners. A binding is scoped around the call; two uses of one form share the binding.
FORMS = (
    Form("place", "Bag", "{root}"),
    Form("field", "List<Cell>", "{root}.cells"),
    Form("item", "Cell", "{root}.cells[0]", no_own="move-item"),
    Form("slice", "[]Cell", "{root}.cells[0..<1]", no_own="own-view"),
    Form("let_view", "Cell", "{name}", bind="let {name} = {root}.cells[0]",
         no_mut="borrow-let", no_own="view-store"),
    Form("in_view", "Cell", "{name}", bind="let {name} = look(0, {root}.cells[0])",
         no_mut="borrow-let", no_own="view-store"),
    Form("variant_read", "String", "{name}.text",
         enter="let {name}: Cell = {root}.cells[0]\nmatch {name} {{\n    Cell.Full => {{",
         leave="    }\n    Cell.Empty => {}\n}", no_mut="borrow-let|not-place", no_own="view-store"),
    Form("variant_write", "String", "{name}.text",
         enter="let {name}: {write}Cell = {write}{root}.cells[0]\nmatch {name} {{\n    Cell.Full => {{",
         leave="    }\n    Cell.Empty => {}\n}", no_own="view-store"),
    Form("for_mut", "Cell", "{name}", enter="for {name} in mut {root}.cells {{", leave="}", no_own="move-item"),
)

PRELUDE = """
import std
import std::testing

enum Cell {
    Full {
        text: String,
    },
    Empty,
}

struct Bag {
    cells: List<Cell>,
}

fn fresh() Bag {
    var cells = List<Cell>.new()
    cells->push(Cell.Full{ text: "one".clone() })
    return Bag{ cells: own cells }
}

fn look(_: u64, x: Cell) Cell in x {
    return x
}
"""

MODES = ("read", "mut", "own")
WORD = {"read": "", "mut": "mut ", "own": "own "}
EXCLUSIVE = {"variant_write", "for_mut"}
# Read-only names made inside a `for mut` loop's body: the loop's list may be read there
# (design/control-flow.md, Loops over items), so these pairs share the loop's root.
READ_SCOPED = {"let_view", "in_view", "variant_read"}


def nested_in_loop(a, b):
    return {a.name, b.name} - READ_SCOPED == {"for_mut"} and a != b


def wrap(form, fmt, body):
    if form.bind:
        return form.bind.format(**fmt) + "\n" + body
    if form.enter:
        return form.enter.format(**fmt) + "\n" + indent(body, 2 if form.name.startswith("variant_") else 1) + "\n" + form.leave
    return body


def operands(form, mode, fmt):
    # A slice is given to `own []T` as written: a view of items that own (`own-view`).
    return ("" if form.name == "slice" and mode == "own" else WORD[mode]) + form.expr.format(**fmt)


def pair(a, ma, b, mb, disjoint):
    shared = a == b and not disjoint
    fa = dict(root="a", name="first", write="mut " if ma == "mut" or shared and mb == "mut" else "")
    fb = fa if shared else dict(root="b" if disjoint else "a", name="second", write="mut " if mb == "mut" else "")
    call = f"observe(0, {operands(a, ma, fa)}, {operands(b, mb, fb)})"
    if fb is fa:
        body = wrap(a, fa, call)
    elif b.name == "for_mut":
        # The loop outside: a read-only name made first would hold the list against it.
        body = wrap(b, fb, wrap(a, fa, call))
    else:
        body = wrap(a, fa, wrap(b, fb, call))
    setup = "var a = fresh()\n" + ("var b = fresh()\n" if disjoint else "")
    fn = f"fn observe(_: u64, _: {WORD[ma]}{a.ty}, _: {WORD[mb]}{b.ty}) {{}}"
    return f'{PRELUDE}\n{fn}\n\ntest "same call" {{\n{indent(setup + body)}\n}}\n'


def mode_error(form, mode):
    return form.no_mut if mode == "mut" else form.no_own if mode == "own" else ""


def expect(a, ma, b, mb, disjoint):
    not_place = "|".join(filter(None, (mode_error(a, ma), mode_error(b, mb))))
    if not_place:
        return f"reject[{not_place}]", "this form cannot be passed in that mode (design/memory.md, Names for places)"
    if disjoint:
        return "accept", "independent owners (design/memory.md, Borrows and parameter modes)"
    if ma == mb == "read":
        return "accept", "two readers (design/memory.md, Borrows and parameter modes)"
    if ma == mb == "mut":
        return "reject[same-place|loop-change|borrowed]", "two writers (design/memory.md, Borrows and parameter modes)"
    return "reject[same-value|borrowed|loop-change|moved]", "overlap with a write or move (design/memory.md, Borrows and parameter modes)"


def routes():
    """Each way a call or an expression is written, with a read-only view of `e.text` beside a
    change of `e` that frees what the binding reads."""
    start = 'var e = Cell.Full{ text: "one".clone() }\nmatch e {\n    Cell.Full => {\n        let text: String = e.text\n'
    end = '\n    }\n    Cell.Empty => {}\n}'
    common = """
fn inspect(_: u64, _: mut Cell, _: String) {}
fn (e: mut Cell)->observe(_: String) {
    e.* = Cell.Empty
}
fn (e: mut Cell)->sample() String {
    e.* = Cell.Empty
    return "".clone()
}
fn read(_: String, _: String) {}
"""
    take = "fn take(_: u64, e: own Cell) String {\n    e = Cell.Empty\n    return \"\".clone()\n}"
    # name, declarations, the use, the use with the copy its error's fix names (it compiles
    # and runs), the codes.
    cases = (
        ("method", "", "e->observe(text)", "e->observe(text.clone())", "same-value"),
        ("generic", "fn generic<T>(_: u64, _: mut Cell, _: T, _: T) {}", "generic(0, mut e, text, text)",
         "generic(0, mut e, text.clone(), text.clone())", "same-value"),
        ("interface", "fn format(_: u64, _: mut Cell, _: std::Format) {}", "format(0, mut e, text)",
         "format(0, mut e, text.clone())", "same-value"),
        ("function_value", "", "let f = inspect\nf(0, mut e, text)", "let f = inspect\nf(0, mut e, text.clone())", "same-value"),
        ("spawn", "", "taskgroup (io) {\n    spawn e->observe(text)\n}",
         "let text_copy: String = text.clone()\ntaskgroup (io) {\n    spawn e->observe(text_copy)\n}", "same-value"),
        ("later_arg", "", "read(text, e->sample())", "let y: String = text.clone()\nread(y, e->sample())", "same-value"),
        ("operator", "", "testing::expect(text != e->sample())",
         "let y: String = text.clone()\ntesting::expect(y != e->sample())", "same-value"),
        # A later operand that moves the subject frees what the binding reads, as a change does.
        ("later_arg_own", take, "read(text, take(0, own e))", "read(text, take(0, e.clone()))", "moved"),
        ("operator_own", take, "testing::expect(text != take(0, own e))", "testing::expect(text != take(0, e.clone()))", "moved"),
    )
    for name, decl, use, fixed, codes in cases:
        params = "io: std::Io" if name == "spawn" else ""
        test_io = " (io: std::Io)" if params else ""
        for suffix, code, verdict, why in (
            ("", use, f"reject[{codes}]", "a change or move overlaps a live read (design/memory.md, Borrows and parameter modes)"),
            ("_copied", fixed, "accept", "the copy lies in nothing the call changes (design/memory.md, Borrows and parameter modes)"),
        ):
            body = start + indent(code, 2) + end
            src = f'{PRELUDE}\n{common}\n{decl}\nfn run({params}) {{\n{indent(body)}\n}}\n\ntest "same call"{test_io} {{\n    run({"io" if params else ""})\n}}\n'
            yield f"same_call_route_{name}{suffix}", src, verdict, why, f"route={name}"


# A narrowed variant's field path given directly beside a later operand that replaces the
# variant (design/control-flow.md, Variant narrowing: the narrowing ends where the subject is
# borrowed whole). Each `Cell.Raw` word is 0x4141414141414141, so a place found in the old
# variant after the change reads a wild address.
NARROWED = """
import std
import std::testing

enum Cell {
    Full {
        text: String,
        items: List<String>,
        n: usize,
        ns: List<usize>,
        grid: List<List<String>>,
        bs: List<bool>,
    },
    Raw {
        a: u64,
        b: u64,
        c: u64,
        d: u64,
    },
}

fn fresh() Cell {
    var items = List<String>.new()
    items->push("one".clone())
    var ns = List<usize>.new()
    ns->push(1)
    var grid = List<List<String>>.new()
    grid->push(items.clone())
    var bs = List<bool>.new()
    bs->push(true)
    return Cell.Full{ text: "text".clone(), items: own items, n: 1, ns: own ns, grid: own grid, bs: own bs }
}

fn (c: mut Cell)->end() usize {
    c.* = Cell.Raw{ a: 4702111234474983745, b: 4702111234474983745, c: 4702111234474983745, d: 4702111234474983745 }
    return 0
}

fn (c: mut Cell)->ended() bool {
    c.* = Cell.Raw{ a: 4702111234474983745, b: 4702111234474983745, c: 4702111234474983745, d: 4702111234474983745 }
    return true
}

fn (c: mut Cell)->sample() String {
    c.* = Cell.Raw{ a: 4702111234474983745, b: 4702111234474983745, c: 4702111234474983745, d: 4702111234474983745 }
    return "".clone()
}

fn slot(xs: mut List<String>) mut String in xs {
    return xs[0]
}

fn slotn(xs: mut List<usize>) mut usize in xs {
    return xs[0]
}

fn flag(xs: mut List<bool>) mut bool in xs {
    return xs[0]
}

fn pick(xs: mut List<String>) mut List<String> in xs {
    return xs
}

fn pickn(xs: mut List<usize>) mut List<usize> in xs {
    return xs
}

fn pick_grid(xs: mut List<List<String>>) mut List<List<String>> in xs {
    return xs
}

fn read(_: String, _: usize) usize {
    return 1
}

fn readn(n: usize, _: usize) usize {
    return n
}

fn readb(_: bool, _: usize) usize {
    return 1
}

fn put(s: mut String, _: usize) usize {
    s.* = "written"
    return 1
}

fn putn(n: mut usize, _: usize) usize {
    n.* = 3
    return 1
}

fn take(_: own String, _: usize) usize {
    return 1
}
"""


@dataclass(frozen=True)
class Path:
    name: str
    expr: str
    sink: str
    code: str  # the error it gives; "" = accepted
    inside: bool = False  # the path's own index ends the narrowing


# name, the operand, the call it is given to, the code. A primitive read is copied at its turn
# (design/memory.md, Borrows and parameter modes), so only those compile.
PATHS = (
    Path("text", "c.text", "read", "same-value"),
    Path("item", "c.items[0]", "read", "same-value"),
    Path("slot", "slot(mut c.items)", "read", "same-value"),
    Path("n", "c.n", "readn", ""),
    Path("slotn", "slotn(mut c.ns)", "readn", ""),
    Path("flag", "flag(mut c.bs)", "readb", ""),
    Path("mut_text", "mut c.text", "put", "narrowing-ended"),
    Path("mut_item", "mut c.items[0]", "put", "same-value"),
    Path("mut_slot", "mut slot(mut c.items)", "put", "same-value"),
    Path("mut_pick_item", "mut pick(mut c.items)[0]", "put", "same-value"),
    Path("mut_n", "mut c.n", "putn", "narrowing-ended"),
    Path("mut_slotn", "mut slotn(mut c.ns)", "putn", "same-value"),
    Path("own_text", "own c.text", "take", "moved"),
    # The index ends the narrowing the path was found through.
    Path("item_at", "c.items[c->end()]", "read", "same-value", inside=True),
    Path("n_at", "c.ns[c->end()]", "readn", "same-value", inside=True),
    Path("mut_item_at", "mut c.items[c->end()]", "put", "narrowing-ended", inside=True),
    Path("pick_item_at", "pick(mut c.items)[c->end()]", "read", "same-value", inside=True),
    # A writable item of a handed-out list: the list is found before the index replaces the
    # variant, so the item is looked up in freed storage.
    Path("mut_pick_item_at", "mut pick(mut c.items)[c->end()]", "put", "borrowed", inside=True),
    Path("mut_pickn_item_at", "mut pickn(mut c.ns)[c->end()]", "putn", "borrowed", inside=True),
)

# A statement that ends the narrowing inside the place it changes or borrows, or keeps the
# narrowing: name, the use, the code ("" = accepted).
STATEMENTS = (
    ("assign_add", "c.n += c->end()", "narrowing-ended"),
    ("assign_slot", "slot(mut c.items).* = c->sample()", "narrowing-ended"),
    ("assign_slotn", "slotn(mut c.ns).* += c->end()", "narrowing-ended"),
    ("push", "c.items->push(c->sample())", "narrowing-ended"),
    ("assign_pick_item_at", 'pick(mut c.items)[c->end()] = "v".clone()', "borrowed"),
    ("let_pick_item_at", 'let w = mut pick(mut c.items)[c->end()]\nw.* = "v".clone()', "borrowed"),
    ("receiver_pick_item_at", 'pick_grid(mut c.grid)[c->end()]->push("x".clone())', "borrowed"),
    ("loop_pick_item_at", 'for x in mut pick_grid(mut c.grid)[c->end()] {\n    x.* = "v".clone()\n}', "borrowed"),
    # An index that leaves the subject alone, or worked out before the `match`.
    ("pick_item_other", 'testing::expect(put(mut pick(mut c.items)[ys.len() - 1], 0) == 1)\ntesting::expect(c.items[0] == "written")', ""),
    ("pick_item_before", 'testing::expect(put(mut pick(mut c.items)[k], 0) == 1)\ntesting::expect(c.items[0] == "written")', ""),
)

POSITIONS = ("call", "operator", "compare", "interpolation", "index")

# The later operand beside a read: a value of the read's type where the path's own index ends the
# narrowing, else a call that replaces the variant and returns one.
LATER = {"read": ('"x"', "c->sample()"), "readn": ("0", "c->end()"), "readb": ("true", "c->ended()")}

# A primitive read beside the later operand: joined by an operator, then compared with `==`, each
# true when the primitive was copied before the change, as the language orders it; and the text of
# their interpolation. Only a primitive read has a `compare` position: the other operator rows
# already compare.
PRIMITIVE = {
    "readn": ("{p} + {o} == 1", "{p} == {o} + 1", "10"),
    "readb": ("{p} && {o}", "{p} == {o}", "truetrue"),
}


def narrowed_use(p, pos):
    """`p` at `pos`, with the later operand that ends the narrowing; none where the path's own
    index ends it."""
    later = "0" if p.inside else "c->end()"
    call = f"{p.sink}({p.expr}, {later})"
    if pos == "call":
        return call
    if pos == "index":
        return f"{p.sink}({p.expr}, ys[{later}])"
    if p.sink in LATER:
        # The read itself is the operand; the later one has its type.
        other = LATER[p.sink][not p.inside]
        if pos == "operator" and p.sink == "read":
            return f"testing::expect({p.expr} != {other})"
        if pos in ("operator", "compare"):
            return f"testing::expect({PRIMITIVE[p.sink][pos == 'compare'].format(p=p.expr, o=other)})"
        if p.inside:
            return f'let s = "${{{p.expr}}}"'
        text = f'\ntesting::expect(s == "{PRIMITIVE[p.sink][2]}")' if p.sink in PRIMITIVE else ""
        return f'let s = "${{{p.expr}}}${{{other}}}"' + text
    # A writable or moved operand is a call's argument; the call stands in the operator.
    return f"testing::expect({call} == 1)" if pos == "operator" else f'let s = "${{{call}}}"'


def narrowed_program(use):
    setup = ""
    if "ys" in use:
        setup += "var ys = List<usize>.new()\nys->push(0)\n"
    if "[k]" in use:
        setup += "var first = fresh()\nlet k = first->end()\n"
    setup += "var c = fresh()\n"
    body = setup + "match c {\n    Cell.Full => {\n" + indent(use, 2) + "\n    }\n    Cell.Raw => {}\n}"
    return f'{NARROWED}\ntest "narrowed path" {{\n{indent(body)}\n}}\n'


def narrowed_paths():
    """A narrowed variant's field path given directly, not through a `let`, beside a later operand
    that replaces the variant: in a call, an operator, interpolation and an index."""
    ends = ("a later operand or the path's own index replaces the variant the path was found in "
            "(design/memory.md, Borrows and parameter modes)")
    copied = "a primitive is copied at its turn, before the change (design/memory.md, Borrows and parameter modes)"
    for p in PATHS:
        for pos in POSITIONS:
            if p.inside and pos == "index" or pos == "compare" and p.sink not in PRIMITIVE:
                continue
            verdict = f"reject[{p.code}]" if p.code else "accept"
            yield (f"same_call_narrowed_{p.name}_{pos}", narrowed_program(narrowed_use(p, pos)), verdict,
                   ends if p.code else copied, f"path={p.name} position={pos}")
    for name, use, code in STATEMENTS:
        verdict = f"reject[{code}]" if code else "accept"
        why = ends if code else "the index leaves the subject alone (design/memory.md, Borrows and parameter modes)"
        yield f"same_call_narrowed_{name}", narrowed_program(use), verdict, why, f"statement={name}"


def programs(*, full=False):
    for a, b, ma, mb in product(FORMS, FORMS, MODES, MODES):
        # Test an invalid mode alone, and don't require two different exclusive
        # scopes on the same holder just to construct arguments of both forms.
        disjoint = bool(mode_error(a, ma) or mode_error(b, mb) or
                         (a != b and (a.name in EXCLUSIVE or b.name in EXCLUSIVE) and a.enter != b.enter and
                         ((a.bind or a.enter) and (b.bind or b.enter)) and not nested_in_loop(a, b)))
        name = f"{a.name}_{ma}__{b.name}_{mb}"
        src = pair(a, ma, b, mb, disjoint)
        verdict, why = expect(a, ma, b, mb, disjoint)
        meta = f"left={a.name}/{ma} right={b.name}/{mb} roots={'separate' if disjoint else 'shared'}"
        yield f"same_call_{name}", src, verdict, why, meta
    yield from routes()
    yield from narrowed_paths()
