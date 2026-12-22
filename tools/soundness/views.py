"""Matrix A: a view or a binding of a place, a touch of the place while the view may be in use.

    kind of value × place × view source (the borrow) × touch × path shape

Each axis is a table. `expect` derives a verdict from the language rules, not compiler output.

A view source either binds a name with `let` (`scoped` False) or opens a scope whose name is the view:
a loop's item, a view of a narrowed variant field (`scoped` True). A loop or match source changes the type of the place:
the place holds `List<K>`, `Map<u64, K>` or `Wrap` (an enum around `K`), and the view is an item or a field of it.

`for let` binds either a view (`forlet`) or an owned item (`forpop`). A read-only `let` names
an input place or names a whole view from which the fixture reads a field (`viewfield`). A
writable `let` names a place the function can change (`letmut`); on a narrowed optional it
restores the declared type so the place can be set to null (`letmutq`). A writable `let` can
also name `mut V in m` from a call (`mutres`), or `mut V!E in m` after `try` (`mutrese`).
The `mr_*` probes cover the null and error paths. See design/memory.md, Names for places.
"""

from dataclasses import dataclass, field
from kinds import Kind, indent

# ---------------------------------------------------------------------------------------------
# View sources


@dataclass
class View:
    name: str
    # what the place holds: "K", "List<K>", "Map<u64, K>" or "Wrap"
    holds: str
    # `let` form: the expression bound to `w`, `{P}` the place; scoped form: (open, close) lines,
    # `{P}` the place, binding `w`
    bind: str = ""
    open: str = ""
    close: str = ""
    # a read of the view, a u64
    read: str = "read_k(0, w)"
    applies: object = lambda k: True
    # the borrow it holds: "view" (read-only), "mut" (a writable place)
    borrow: str = "view"
    # plain data bound with `let` is a copy (memory.md, Names for places); a loop's item is a view
    copies: object = lambda k: k.plain
    # a loop over the place: any change of the place in the body is rejected
    loop: bool = False
    # a `for let`: its head works the place out again before every pass, so a move
    # of the place in the body is a move in a loop body, and a touch that empties the
    # holder makes the next head panic; its item is a `let`, new each pass
    pulls: bool = False
    # the item owns its value (`for let w = xs->pop()`): it holds no borrow, and giving it away moves it
    owns: bool = False
    # a view of the holder whole (needs a holder): a sibling's change meets it
    whole: bool = False
    # `w` is no `K` (a slice, a struct of views, the holder): the view touches don't type
    reads_other: bool = False
    # the `K` a touch of the view gives away: `w`, or a part of it (`w.v` of a view of the holder)
    given: str = "w"
    direct_binding: bool = False  # read-only `let` of the place or its holder, not through a call
    note: str = ""


def _never(k: Kind) -> bool:
    return False


VIEWS = [
    View("look", "K", bind="look({P})", note="a generic call marked `in`"),
    View("lookk", "K", bind="look_k(0, {P})", note="a concrete call marked `in`"),
    View("chain", "K", bind="look(look_k(0, {P}))", note="a view of a view"),
    View("slice", "K", bind="{P}[0..]", reads_other=True, applies=lambda k: bool(k.slice_ty), copies=_never,
         note="a slice"),
    View("trim", "K", bind="{P}.trim()", reads_other=False, applies=lambda k: k.trim, copies=_never, note="a trimmed string view"),
    View("vstruct", "K", bind="Views{{ a: look({P}), n: 1 }}", read="read_k(0, w.a)", applies=lambda k: k.view_struct,
         reads_other=True,
         copies=_never, note="a struct literal of views"),
    View("variant_read", "Wrap",
         open="match {P} {{\n    Wrap.B => {{}}\n    Wrap.A => {{\n        let w: {T} = {P}.v\n", close="    }\n}",
         note="a read-only let of a narrowed variant field (control-flow.md, match)"),
    View("forin", "List<K>", open="for w in {P} {{\n", close="}", copies=_never, loop=True,
         note="a loop's item"),
    View("fori", "List<K>", open="for i, w in {P} {{\n", close="}", copies=_never, loop=True,
         note="a loop's item with its index"),
    View("chunks", "List<K>", open="for c in {P}.chunks(1) {{\n", close="}", copies=_never, read="read_k(0, c[0])",
         loop=True, note="a run of chunks"),
    View("formut", "List<K>", open="for w in mut {P} {{\n", close="}", copies=_never, loop=True,
         borrow="mut", note="for w in mut xs"),
    View("itertwin", "Map<u64, K>", open="for w in mut {P}->values() {{\n", close="}", copies=_never, loop=True,
         borrow="mut", note="a writable iterator's item (control-flow.md, Loops over items)"),
    View("variant_write", "Wrap",
         open="match {P} {{\n    Wrap.B => {{}}\n    Wrap.A => {{\n        let w: mut {T} = mut {P}.v\n        testing::expect(bump_k(0, mut w))\n", close="    }\n}",
         copies=_never, borrow="mut", note="a writable let of a narrowed variant field (control-flow.md, match)"),
    View("whole", "K", bind="look({H})", read="rdh(0, w)", copies=lambda k: k.plain, whole=True, reads_other=True,
         note="a view of what holds the place: a change to the place, or a sibling, meets it"),
    # `for let x = value { }`, the loop that pulls until null; `x` follows a `let`'s rules,
    # a view from a function marked `in p` holding `p` until its last read in the pass, and the body may
    # change the container once the item's last read is past. `step` is declared for
    # a `List<K>` place (gen.py); the pass cap ends a loop whose touch grows the list.
    View("forlet", "List<K>",
         open="var at: usize = 0\nfor let w = step(0, {P}, mut at) {{\n    if at > 3 {{\n        break\n    }}\n",
         close="}", pulls=True, note="a `for let` item from a call marked `in`"),
    # The worklist: `pop` borrows the place with `mut` for the head's call alone, and
    # the item owns its value, so the body changes the place at any point and may give the item away
    View("forpop", "List<K>",
         open="var at: usize = 0\nfor let w = {P}->pop() {{\n    at += 1\n    if at > 3 {{\n        break\n    }}\n",
         close="}", pulls=True, owns=True, copies=lambda k: True,
         note="a `for let` item popped: an owner, no borrow"),
    # `let w = place` names the place, a read-only view of it, whoever owns it (memory.md,
    # Names for places): every holder, a local's, a parameter's, an item, a value of a map; plain data
    # is copied
    View("letplace", "K", bind="{P}", direct_binding=True,
         note="a `let` of the place, memory.md Names for places"),
    # A view of what holds the place, `let q = h`, whose field is never given
    # away (`keep(q.v)`), and holds `h` whole until its last read
    View("viewfield", "K", bind="{H}", read="rdh(0, w)", whole=True, given="w.v", direct_binding=True,
         note="a field of a `let` view of what holds the place"),
    # `let w = mut place`, a writable view of a place the function may change, which
    # follows the rules in memory.md, Names for places: while
    # it is in use its place and whatever overlaps it is neither changed nor read; it is never moved out
    View("letmut", "K", bind="mut {P}", copies=_never, borrow="mut",
         note="a writable `let` of the place, memory.md Names for places"),
    # Of a narrowed optional the name has the declared type, a `?K`, and the `let`
    # ends the narrowing; each read of it sets the place to null through it (`clearq`, gen.py)
    View("letmutq", "K", bind="mut {P}", read="clearq(0, mut w)", copies=_never, borrow="mut",
         note="a writable `let` of a narrowed optional, which the name may set to null"),
    # `let w = mut put_k(0, mut place)`, a writable `let` of the place a call hands out
    # (`fn put_k(_: u64, x: mut K) mut K in x`, gen.py): the name follows a writable `let`'s rules, holding
    # what the call's `in` argument lies in (memory.md, Names for places)
    View("mutres", "K", bind="mut put_k(0, mut {P})", copies=_never, borrow="mut",
         note="a writable `let` of a writable result, memory.md Names for places"),
    # `let w = mut try put_ke(0, mut place)`, the place a call hands out beside an error (`fn put_ke(_:
    # u64, x: mut K) mut K!PutError in x`, gen.py), past its error: the same rules as `mutres`; `run` passes
    # the error up (memory.md, Names for places: "In `T!E` the value alone is the view")
    View("mutrese", "K", bind="mut try put_ke(0, mut {P})", copies=_never, borrow="mut",
         note="a writable `let` of a writable result beside an error, past it with `try`"),
]

# ---------------------------------------------------------------------------------------------
# Places (holders)


@dataclass
class Holder:
    name: str
    # `run`'s parameter list, the call from the test (with `{F}` a fresh value of the place's type),
    # lines before the view in `run`, the place, and the holder (what holds the place, "" = itself)
    params: str
    call: str
    setup: str
    place: str
    holder: str = ""
    # can a value move out of the place?
    movable: bool = True
    # is the place a field?
    is_field: bool = False
    is_item: bool = False
    narrowed: bool = False
    # one more item, for the `grow` touch; `{H}` the holder, `{F2}` a fresh value, `g` a usize
    grow: str = "{H}->push({F2})"
    hold_type: str = ""  # the holder's type, for `hbump` and a view of it whole
    # the place where a touch or a view changes it, where it is written otherwise: a lookup's twin,
    # `m->at(h)` for `m.at(h)` (design/collections.md, The standard library); "" = `place`
    wplace: str = ""
    note: str = ""


HOLDERS = [
    Holder("local", "", "run(0)", "var v = {F}", "v"),
    Holder("field", "", "run(0)", "var h = Slot{{ v: {F}, other: 0 }}", "h.v", holder="h", is_field=True),
    Holder("gfield", "", "run(0)", "var h = Holder<{T}>{{ v: {F}, other: 0 }}", "h.v", holder="h", is_field=True,
           note="a field of a generic struct's instance"),
    Holder("item", "", "run(0)", "var xs = List<{T}>.new()\nxs->push({F})\nxs->push({F})", "xs[0]", holder="xs",
           movable=False, is_item=True),
    Holder("mutparam", "v: mut {T}", "var v = {F}\n    run(0, mut v)", "", "v", movable=False),
    Holder("ownparam", "v: own {T}", "run(0, {F})", "", "v"),
    Holder("mutfield", "h: mut Slot", "var h = Slot{{ v: {F}, other: 0 }}\n    run(0, mut h)", "", "h.v", holder="h",
           movable=False, is_field=True),
    Holder("narrowed", "", "run(0)", "var v = maybe(0, {F})\nif v == null {{\n    return 0\n}}", "v", narrowed=True,
           note="a narrowed optional"),
    Holder("mapval", "", "run(0)", 'var m = Map<String, {T}>.new()\nm->put("k".clone(), {F})\nm->put("j".clone(), {F})',
           'm.at("k")', holder="m", movable=False, is_item=True, grow='{H}->put("key ${{g}}", {F2})',
           wplace='m->at("k")', note="a Map's value"),
    Holder("hmitem", "", "run(0)", "var m = std::HandleMap<{T}>.new()\nlet hd = m->add({F})\nm->add({F})", "m.at(hd)",
           holder="m", movable=False, is_item=True, grow="{H}->add({F2})", wplace="m->at(hd)", note="a handle map's item"),
    Holder("roparam", "h: Slot", "var h = Slot{{ v: {F}, other: 0 }}\n    run(0, h)", "", "h.v", holder="h", movable=False,
           is_field=True, note="a read-only parameter's field"),
    Holder("tested", "", "run(0)", "var v = ok_or(0, {F})\nif v.error != null {{\n    return 0\n}}", "v",
           narrowed=True, note="a tested T!E"),
]

# ---------------------------------------------------------------------------------------------
# Touches


@dataclass
class Touch:
    name: str
    code: str  # `{P}` the place, `{O}` the word that takes it, `{H}` the holder, `{F2}` another fresh value of the place's type
    changes: bool  # changes, moves or borrows with mut what the view lies in
    moves: bool = False
    applies: object = lambda h: True
    expr: str = ""  # the touch as a bool expression, for the `&&` shape
    on_view: bool = False  # touches the view `w`, not the place
    note: str = ""


TOUCHES = [
    Touch("read", "sink += rd(0, {P})", changes=False),
    Touch("assign", "{P} = {F2}", changes=True),
    Touch("mut", "bump(0, mut {P})", changes=True, expr="bump(0, mut {P})"),
    Touch("move", "let moved = {O}{P}\nsink += rd(0, moved)", changes=True, moves=True),
    Touch("own", "sink += take(0, {O}{P})", changes=True, moves=True),
    Touch("replace", "let old = mem::replace(mut {P}, {F2})\nsink += rd(0, old)", changes=True),
    Touch("swap", "var other = {F2}\nmem::swap(mut {P}, mut other)\nsink += rd(0, other)", changes=True),
    Touch("grow", "for g in 0..<64 {{\n    {G}\n}}", changes=True, applies=lambda h: h.is_item),
    Touch("remove", "{H}->remove({K})", changes=True, applies=lambda h: h.name in ("mapval", "hmitem")),
    Touch("hassign", "{H} = {HF}", changes=True, applies=lambda h: bool(h.holder)),
    Touch("hmut", "hbump(0, mut {H})", changes=True, applies=lambda h: bool(h.holder)),
    Touch("sibling", "{H}.other += 1", changes=False, applies=lambda h: h.is_field,
          note="a sibling field changes freely"),
    # Touches of the view itself, not the place: a view is never stored, given to `own` or moved
    # Plain data bound by `let` is a copy, which can be given away.
    Touch("vown", "sink += take_k(0, {WO}{W})", changes=False, on_view=True),
    Touch("vstore", "var out = List<{T}>.new()\nout->push({WO}{W})\nsink += read_k(0, out[0])", changes=False, on_view=True),
]

# ---------------------------------------------------------------------------------------------
# Path shapes: where the touch stands relative to the view's next read. `{T}` the touch, `{R}` a read
# of the view. `live`: the view is read after the touch on some path.


@dataclass
class Shape:
    name: str
    code: str
    live: bool
    loops: bool = False  # the touch stands in a loop's body
    loop_exit: bool = False  # the loop is left after the touch (break/return)
    returns: bool = False  # the function is left after the touch: a `for let`'s head isn't run again
    needs_expr: bool = False
    note: str = ""


SHAPES = [
    Shape("straight", "{T}\n{R}", live=True),
    Shape("before", "{R}\n{T}", live=False, note="the view's last read is before the touch"),
    Shape("branch", "if flag() {{\n    {T}\n}}\n{R}", live=True),
    Shape("else", "if flag() {{\n    {T}\n}} else {{\n    {R}\n}}", live=False,
          note="read on the other path only"),
    Shape("return", "if flag() {{\n    {T}\n    return sink\n}}\n{R}", live=False, returns=True,
          note="the path leaves"),
    Shape("nested", "if flag() {{\n    if flag() {{\n        {T}\n    }}\n}}\n{R}", live=True),
    Shape("arm", "match sink {{\n    0 => {{\n        {T}\n    }}\n    _ => {{}}\n}}\n{R}", live=True),
    Shape("next", "for _ in 0..<2 {{\n    {R}\n    {T}\n}}", live=True, loops=True,
          note="the next pass reads the view"),
    Shape("break", "for _ in 0..<2 {{\n    {R}\n    {T}\n    break\n}}", live=False, loops=True,
          loop_exit=True),
    Shape("continue", "for n in 0..<2 {{\n    {R}\n    if n == 0 {{\n        {T}\n        continue\n    }}\n}}",
          live=True, loops=True, note="continue goes to the next pass, which reads the view"),
    # a `for let` body: its pull runs twice (`twice`, gen.py), so the view's read after the
    # loop, or in the next pass, follows the touch at run time too
    Shape("pull", "var qn: u64 = 0\nfor let q = twice(0, mut qn) {{\n    sink += q\n    {T}\n}}\n{R}", live=True,
          loops=True, note="read after the `for let`, which leaves by its head's null"),
    Shape("pullnext", "var qn: u64 = 0\nfor let q = twice(0, mut qn) {{\n    {R}\n    sink += q\n    {T}\n}}", live=True,
          loops=True, note="the `for let`'s next pass reads the view"),
    Shape("andand", "if flag() && {E} {{\n    sink += 1\n}}\n{R}", live=True, needs_expr=True,
          note="the right of && counts as run"),
]

# ---------------------------------------------------------------------------------------------
# The expected verdict, from design/ alone.


def pt_plain(k: Kind, v: View) -> bool:
    """Is the place's type plain data? `List<K>` never is; `Wrap` is when K is."""
    return v.holds in ("K", "Wrap") and k.plain


def expect(k: Kind, h: Holder, v: View, t: Touch, s: Shape):
    """(verdict, why) for one row."""
    verdict, why = _rules(k, h, v, t, s)
    empties = t.name == "remove" or (t.name == "hassign" and h.is_item)
    if verdict == "accept" and v.pulls and empties and not s.returns:
        return "panic", ("the `for let`'s next head reads the place the touch emptied: an index out of range, "
                         "a missing key, a stale handle")
    return verdict, why


def _rules(k: Kind, h: Holder, v: View, t: Touch, s: Shape):
    if v.name == "letmutq":
        # the `let` ended the narrowing: the place is a `?K` again, which every touch but an
        # assignment uses as a `K`; an assignment is a change, met by the name while it is in use
        if t.name != "assign":
            return ("reject[narrowing-ended|maybe-null|optional-value|borrowed|type-mismatch]",
                    "the writable `let` ended the narrowing: the place may be null")
        if s.live:
            return "reject[borrowed]", "a change to the place while a writable name of it is in use (memory.md, Names for places)"
        return "accept", "an assignment after the name's last use narrows the place again"
    if t.on_view and v.borrow == "mut":
        # a writable name is the place itself: read as plain data, a copy; else never moved out
        if k.plain:
            return "accept", "a writable view of plain data read: a copy"
        if v.name == "itertwin":
            return "reject[move-item|move-field]", "a writable iterator's item is borrowed (control-flow.md, Loops over items)"
        return "reject[move-field]", "a writable name is never moved out (memory.md, Names for places)"
    if t.on_view:
        if v.owns and not k.plain:
            # the item is a `let` owning its value, new each pass
            if s.live or (s.loops and not s.loop_exit):
                return "reject[moved]", "the item given away, then read or given again"
            return "accept", "an owned item given away after its last read"
        if v.copies(k) and not (v.whole and h.name == "item"):
            return "accept", "plain data bound by `let` is a copy, which moves as a value"
        return "reject[view-store]", "a view is never stored, given to `own` or moved"
    # a move of plain data is a copy: a read
    changes = t.changes and not (t.moves and pt_plain(k, v))
    if v.whole:
        # a view of the holder: a sibling field's change is a change to what it lies in; plain data
        # bound by let is a copy (a Slot or Holder of plain data is plain; a List never is)
        if t.moves and not pt_plain(k, v) and not h.movable:
            return "reject[move-item|move-field|move-parameter|view-store]", "a move out of a borrowed place or an item, or a view"
        if t.name == "sibling":
            changes = True
        if not changes:
            return "accept", "a read, or a move of plain data, a copy"
        if not s.live:
            return "accept", "the view's last read is before the touch on every path"
        if k.plain and h.name != "item" and v.holds == "K":
            return "accept", "plain data bound by `let` is a copy"
        return "reject[borrowed]", "a change to a part of what a view lies in before the view's last read"
    if v.name == "itertwin":
        if t.name == "sibling":
            return "accept", "a sibling field does not overlap the iterator's receiver"
        if changes:
            return "reject[loop-change]", "the writable iterator holds the receiver to the loop's end (control-flow.md, Loops over items)"
        return "reject[loop-borrow]", "the receiver cannot be read during a writable iteration (control-flow.md, Loops over items)"
    if t.moves and not pt_plain(k, v):
        if not h.movable:
            return "reject[move-item|move-field|move-parameter|view-store]", "a move out of a borrowed place or an item, or a view"
        if (s.loops and not s.loop_exit) or (v.pulls and not s.returns):
            # The move also breaks the loan of a loop's view that is still in use, at the same place. One of the two is reported.
            held = "|loop-change" if v.loop else "|borrowed" if v.pulls and s.live else ""
            return f"reject[moved{held}]", "a move in a loop body, a `for let`'s head too"
    if v.loop and changes:
        return "reject[loop-change]", "a change to the list in the loop's body"
    if v.borrow == "mut" and not v.loop and s.live and (t.name == "read" or t.moves):
        # a move of plain data copies it: a read too
        return "reject[borrowed]", "the holder read while its writable field is in use (memory.md, Names for places)"
    if not changes:
        return "accept", "a read, or a sibling field"
    if not s.live:
        return "accept", "the view's last read is before the touch on every path"
    if v.copies(k):
        return "accept", "plain data bound by `let` is a copy (memory.md, Names for places)"
    return "reject[borrowed]", "a change to what a view lies in before the view's last read"


# The plan: slices of the product, so the count stays in hand while every pair of axes meets.
REPRESENTATIVE = ["u64", "big", "string", "named", "list"]


def rows(full=False):
    from kinds import KINDS

    def ok(k, h, v, t, s):
        if not v.applies(k) or not t.applies(h):
            return False
        if s.needs_expr and not t.expr:
            return False
        if h.narrowed and k.ty.startswith("?"):
            return False
        if t.name == "remove" and h.name == "hmitem" and s.loops and not s.loop_exit:
            return False  # a second remove of one handle panics
        if v.whole and (not h.holder or h.name in ("mapval", "hmitem")):
            return False
        # A variant narrows a named subject only. An item or a lookup needs a separate
        # name for the whole Wrap, which would itself hold the container in these probes.
        if v.holds == "Wrap" and h.is_item:
            return False
        if h.name == "tested" and k.ty.startswith("?"):
            return False
        if h.name == "ownparam" and pt_plain(k, v):
            return False  # `own` on plain data doesn't compile
        # a read-only parameter is viewed by a `let` of a place alone (the other views of it are
        # the parameter rules'), and nothing in the body changes it
        if h.name == "roparam" and (not v.direct_binding or not (t.on_view or t.name == "read")):
            return False
        if v.name == "viewfield" and not (h.is_field and h.holder):
            return False
        # Only the narrowed optional exercises a writable `let` that restores the declared type.
        if v.name in ("letmut", "mutres", "mutrese") and h.narrowed:
            return False
        if v.name == "letmutq" and (h.name != "narrowed" or t.on_view):
            return False
        if t.on_view and (not (v.bind or v.pulls or v.name == "itertwin") or v.reads_other):
            return False
        return True

    seen = set()
    plan = []
    if full:
        plan.append((KINDS, HOLDERS, VIEWS, TOUCHES, SHAPES))
    else:
        main_shapes = [s for s in SHAPES if s.name in ("straight", "before")]
        # An exclusive receiver stays borrowed even after the item's last use. Exercise an owner
        # and a copyable item, on a whole local and a field (with a disjoint sibling).
        twins = [v for v in VIEWS if v.name == "itertwin"]
        views = [v for v in VIEWS if v.name != "itertwin"]
        plan.append(([k for k in KINDS if k.name in ("u64", "string")], HOLDERS[:2], twins, TOUCHES, main_shapes))
        # every kind × view × touch, on a local, straight and dead
        plan.append((KINDS, [HOLDERS[0]], views, TOUCHES, main_shapes))
        # every place × view × touch, on representative kinds
        reps = [k for k in KINDS if k.name in REPRESENTATIVE]
        plan.append((reps, HOLDERS, views, TOUCHES, main_shapes))
        # every shape × view × touch, on a plain and an owner kind, a local and an item
        two = [k for k in KINDS if k.name in ("big", "named")]
        plan.append((two, [HOLDERS[0], HOLDERS[3]], views, TOUCHES, SHAPES))
        # every kind × place × shape, the generic view
        plan.append((KINDS, HOLDERS, [VIEWS[0]], TOUCHES, [s for s in SHAPES if s.name in ("branch", "else", "next", "break", "continue", "pull", "pullnext")]))
    for ks, hs, vs, ts, ss in plan:
        for k in ks:
            for h in hs:
                for v in vs:
                    for t in ts:
                        for s in ss:
                            key = (k.name, h.name, v.name, t.name, s.name)
                            if key in seen or not ok(k, h, v, t, s):
                                continue
                            seen.add(key)
                            yield k, h, v, t, s


def programs(full=False):
    from gen import views_program
    from iterator_captures import programs as iterator_capture_programs

    yield from iterator_capture_programs()
    for k, h, v, t, s in rows(full):
        verdict, why = expect(k, h, v, t, s)
        pid = f"v-{k.name}-{h.name}-{v.name}-{t.name}-{s.name}"
        meta = f"kind={k.name} place={h.name} view={v.name} touch={t.name} shape={s.name}"
        yield pid, views_program(k, h, v, t, s), verdict, why, meta
