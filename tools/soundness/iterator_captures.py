"""Iterator callback reads × loop-body touches.

The loop holds its arguments to the end (design/control-flow.md, Iterators),
including what an anonymous function argument borrows read-only
(design/generics.md, Function values and callbacks).
"""

from kinds import indent

HEADER = '''import std::testing

struct Slot {
    xs: List<String>,
    other: usize,
}

enum Entry {
    Empty,
    Full { text: String },
}

fn fresh() List<String> {
    return List<String>.from(["text long enough to be on the heap".clone()])
}

fn size(xs: own List<String>) usize {
    return xs.len()
}

fn replace(x: mut String) {
    x.* = "new".clone()
}

iterator mapped(f: fn(usize) usize) usize {
    yield f(1)
    yield f(2)
}

iterator mapped_t<T>(x: T, f: fn(T) usize) usize {
    yield f(x)
    yield f(x)
}

iterator (b: Slot).mapped_on(f: fn(usize) usize) usize {
    yield f(b.other)
    yield f(b.other)
}

fn apply(k: usize, f: fn(usize) usize) usize {
    return f(k)
}
'''

# The owner/holder place, setup, callback's read, and the touches that type.
# A setup ending in a match arm nests the iterator in that arm.
PLACES = (
    ("local", "var xs = fresh()", "xs[0].len()", "xs", ("clear", "assign", "move", "change")),
    ("field", "var b = Slot{ xs: fresh(), other: 0 }\nlet v = b.xs[0]", "v.len()", "b.xs", ("clear", "assign", "change")),
    ("item", "var xs = fresh()\nlet v = xs[0]", "v.len()", "xs", ("clear", "assign", "move", "change")),
    ("slice", "var xs = fresh()\nlet v = xs[0..]", "v[0].len()", "xs", ("clear", "assign", "move", "change")),
    ("trim", 'var s = " text ".clone()\nlet v = s.trim()', "v.len()", "s", ("assign-string", "change-string")),
    ("binding", 'var e = Entry.Full{ text: "text".clone() }\nmatch e {\n    Entry.Empty => {}\n    Entry.Full => {\n        let v: String = e.text',
     "v.len()", "e", ("assign-enum",)),
    ("plain", "var n: usize = 1", "n", "n", ("assign-number",)),
    ("other-path", '''var s = "old".clone()
let t = "current".clone()
let v: String
if s.len() == 0 {
    v = s.trim()
    testing::expect(v.len() == 0)
    return
} else {
    v = t.trim()
}''', "v.len()", "s", ("assign-string",)),
    ("copy", "var xs = fresh()\nlet n = xs[0].len()", "n", "xs", ("clear",)),
    ("sibling", "var b = Slot{ xs: fresh(), other: 0 }\nlet v = b.xs[0]", "v.len()", "b.other", ("assign-number",)),
    ("after", "var xs = fresh()\nlet v = xs[0]", "v.len()", "xs", ("clear",)),
)

# How the anonymous function reaches the iterator: the header of the loop, and its
# callback's body around the read `{read}`. Only "free" crosses every place and touch.
FORMS = {
    "free": ("mapped(fn(k: usize) usize {{", "}})", "return k + {read}"),
    "generic": ("mapped_t(1, fn(k: usize) usize {{", "}})", "return k + {read}"),
    "method": ("Slot{{ xs: fresh(), other: 1 }}.mapped_on(fn(k: usize) usize {{", "}})", "return k + {read}"),
    "nested": ("mapped(fn(k: usize) usize {{", "}})", "return apply(k, fn(j: usize) usize {{\n    return j + {read}\n}})"),
}
FORM_PLACES = ("item", "copy", "after")

TOUCHES = {
    "clear": "{p}->clear()",
    "assign": "{p} = fresh()",
    "move": "total += size(own {p})\n{p} = fresh()",
    "change": "replace(mut {p}[0])",
    "assign-string": '{p} = "new".clone()',
    "change-string": "replace(mut {p})",
    "assign-enum": "{p} = Entry.Empty",
    "assign-number": "{p} += 1",
}


def programs():
    for form, (start, end, ret) in FORMS.items():
        yield from form_programs(form, start, end, ret)


def form_programs(form, start, end, ret):
    for place, setup, read, owner, touches in PLACES:
        if form != "free" and place not in FORM_PLACES:
            continue
        for touch in touches if form == "free" else touches[:1]:
            body = "total += item"
            change = TOUCHES[touch].format(p=owner)
            if place != "after":
                body += "\n" + change
            loop = f'''var total: usize = 0
for item in {start.format()}
{indent(ret.format(read=read))}
{end.format()} {{
{indent(body)}
}}'''
            if place == "after":
                loop += "\n" + change
            loop += "\ntesting::expect(total > 0)"
            if place == "binding":
                loop = indent(loop, 2) + "\n    }\n}"
            test_body = indent(setup + "\n" + loop)
            src = HEADER + f'\ntest "iterator callback" {{\n{test_body}\n}}\n'
            verdict = "accept" if place in ("copy", "sibling", "after", "other-path") else "reject[loop-change]"
            why = "design/memory.md: iterator argument borrows; design/generics.md: anonymous function reads"
            pid = f"v-iterator-capture-{place}-{touch}" if form == "free" else f"v-iterator-capture-{form}-{place}-{touch}"
            yield pid, src, verdict, why, f"form={form} place={place} touch={touch}"
