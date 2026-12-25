"""Seeded declaration mutations of Kova sources, by text over top-level declarations.

Each candidate records a description and a deferred edit. Only chosen candidates need file copies.
Top-level declarations are found by column: formatted Kova starts each at column 0
(its marks on the lines above), and its body closes with a `}` at column 0.
"""
import os
from pathlib import Path
import re

KINDS = ["rename", "rename-all", "retype", "delete", "add-same-name", "import", "mark", "const", "implements", "hook", "constraint", "add-field", "field-order", "variant-order", "field-default", "line", "interface", "local-name"]

DECL = re.compile(r"^(?:pub |export |c )*(fn|struct|enum|interface|const|test|type|iterator|builtin)\b")
INT_TYPES = ["u8", "u16", "u32", "u64", "i32", "i64", "usize"]
HOOKS = ("format", "hash", "clone", "cleanup")
IFACES = ["std::Equality", "std::Format", "std::Hash", "std::Order", "std::Clone"]


class Decl:
    def __init__(self, path, lines, start, head, end):
        self.path, self.start, self.head, self.end = path, start, head, end
        self.text = "".join(lines[start:end])
        h = lines[head]
        m = DECL.match(h)
        self.kind = m.group(1)
        self.pub = h.startswith("pub ")
        self.header = h
        self.name = None
        self.receiver = None
        if self.kind in ("fn", "iterator"):
            m2 = re.match(r"^(?:pub |export |c )*(?:fn|iterator) (?:([\w<>, :]+)\.(\w+)\(|\(\w+: (?:mut |own )?([\w<>, :]+)\)(?:(?:\.|->)(\w+)| (\S+) \()|(\w+))", h)
            if m2:
                self.receiver = m2.group(1) or m2.group(3)
                self.name = m2.group(2) or m2.group(4) or m2.group(5) or m2.group(6)
        elif self.kind == "test":
            self.name = None
        else:
            m2 = re.match(r"^(?:pub |export |c )*\w+ (\w+)", h)
            self.name = m2.group(1) if m2 else None


def scan(path, text):
    lines = text.splitlines(keepends=True)
    decls = []
    i = 0
    n = len(lines)
    while i < n:
        l = lines[i]
        if l.startswith("#") or DECL.match(l):
            start = i
            while i < n and lines[i].startswith("#"):
                i += 1
            if i >= n or not DECL.match(lines[i]):
                i += 1
                continue
            head = i
            # One line, or up to the `}` at column 0.
            if lines[i].rstrip().endswith("{") or lines[i].rstrip().endswith("(") or lines[i].rstrip().endswith(","):
                j = i + 1
                while j < n and not (lines[j].startswith("}") or lines[j].startswith(")")):
                    j += 1
                # `) T {` header continuation, then the body.
                while j < n and lines[j].startswith(")") and lines[j].rstrip().endswith("{"):
                    j += 1
                    while j < n and not lines[j].startswith("}"):
                        j += 1
                end = j + 1
            else:
                end = i + 1
            decls.append(Decl(path, lines, start, head, end))
            i = end
        else:
            i += 1
    return lines, decls


class Tree:
    """The .kova files under `root` (a package's src, or std), by path relative to the workspace."""

    def __init__(self, ws, sub, *, tests):
        self.std = sub == 'std'
        self.files = {}
        base = Path(ws) / sub
        if not self.std and (base / 'src').is_dir():
            base /= 'src'
        for d, dirs, names in os.walk(base):
            dirs[:] = sorted(x for x in dirs if x != "testdata")
            for nm in sorted(names):
                if nm.endswith('.kova') and (tests or not nm.endswith('.test.kova')):
                    p = os.path.relpath(os.path.join(d, nm), ws)
                    self.files[p] = (Path(ws) / p).read_text()
        self.decls = {}
        self.lines = {}
        for p, t in self.files.items():
            self.lines[p], self.decls[p] = scan(p, t)

    def all_decls(self):
        return [d for ds in self.decls.values() for d in ds]

    def replaced(self, d, new_text):
        lines = self.lines[d.path]
        return lambda: "".join(lines[: d.start]) + new_text + "".join(lines[d.end :])


def word_sub(text, old, new):
    return re.sub(r"(?<![\w$])" + re.escape(old) + r"(?!\w)", new, text)


def body_split(d):
    """Header text and body text of a fn decl (the body from the header line's `{`)."""
    k = d.text.find("{\n", d.text.find(d.header))
    if k < 0:
        return d.text, ""
    return d.text[: k + 2], d.text[k + 2 :]


def mutations(tree, kind, rng, modules):
    """Candidate mutations of `kind`; the caller picks one."""
    out = []
    decls = [d for d in tree.all_decls() if d.kind != "test" and d.name]
    if kind == "rename":
        for d in decls:
            if d.kind in ("fn", "struct", "enum", "const", "interface", "type") and d.receiver is None or (d.kind == "fn" and d.receiver and re.match(r"\w", d.name)):
                new = d.text.replace(d.header, word_sub(d.header, d.name, d.name + "_mx"), 1)
                out.append(("rename", f"{d.path}: {d.kind} {d.name} -> {d.name}_mx", {d.path: tree.replaced(d, new)}))
    elif kind == "rename-all":
        for d in decls:
            if d.kind in ("fn", "struct", "enum", "const", "type") and re.match(r"\w", d.name) and len(d.name) > 3:
                out.append((kind, f"{d.path}: {d.kind} {d.name} -> {d.name}_mx everywhere", d.name))
    elif kind == "retype":
        for d in decls:
            if d.kind == "fn":
                head, body = body_split(d)
                for m in re.finditer(r"\b(" + "|".join(INT_TYPES) + r")\b", head):
                    new_t = rng.choice([t for t in INT_TYPES if t != m.group(1)])
                    new = head[: m.start()] + new_t + head[m.end() :] + body
                    out.append(("retype", f"{d.path}: fn {d.name} signature {m.group(1)} -> {new_t} at {m.start()}", {d.path: tree.replaced(d, new)}))
            elif d.kind in ("struct", "enum"):
                for m in re.finditer(r"^(    \w+: )(" + "|".join(INT_TYPES) + r")\b", d.text, re.M):
                    new_t = rng.choice([t for t in INT_TYPES if t != m.group(2)])
                    new = d.text[: m.start(2)] + new_t + d.text[m.end(2) :]
                    out.append(("retype", f"{d.path}: {d.kind} {d.name} field {m.group(1).strip()} {m.group(2)} -> {new_t}", {d.path: tree.replaced(d, new)}))
    elif kind == "delete":
        for d in decls:
            out.append(("delete", f"{d.path}: delete {d.kind} {d.receiver + '.' if d.receiver else ''}{d.name}", {d.path: tree.replaced(d, "")}))
    elif kind == "add-same-name" and not tree.std:
        # An override supplies only the files embedded by the compiler.
        # A same-named declaration in another module of the tree, in a new file.
        for d in decls:
            if d.kind not in ("fn", "const", "struct", "enum") or d.receiver or not re.match(r"\w", d.name):
                continue
            here = os.path.dirname(d.path)
            others = [m for m in modules if m != here]
            if not others:
                continue
            where = rng.choice(others)
            if d.kind == "fn":
                text = f"pub fn {d.name}() u32 {{\n    return 7\n}}\n"
            elif d.kind == "const":
                text = f"pub const {d.name}: u32 = 7\n"
            else:
                text = f"pub struct {d.name} {{\n    mx: u32,\n}}\n"
            p = os.path.join(where, "mx_added.kova")
            out.append(("add-same-name", f"{p}: add {d.kind} {d.name} (as in {d.path})", {p: text}))
    elif kind == "import":
        for p, t in tree.files.items():
            imps = list(re.finditer(r"^import (\S+)( as (\w+))?\n", t, re.M))
            for m in imps:
                out.append(("import", f"{p}: drop import {m.group(1)}", {p: t[: m.start()] + t[m.end() :]}))
                path = m.group(1)
                if "::" in path and path.split("::")[0] != "std":
                    for other in modules_paths(modules, path.split("::")[0]):
                        if other != path:
                            last = path.split("::")[-1]
                            new_line = f"import {other} as {last}\n" if other.split("::")[-1] != last else f"import {other}\n"
                            out.append(("import", f"{p}: import {path} -> {new_line.strip()}", {p: t[: m.start()] + new_line + t[m.end() :]}))
            if len(imps) >= 2:
                a, b = imps[0], imps[1]
                if a.group(3) or b.group(3):
                    la, lb = a.group(1), b.group(1)
                    new = t[: a.start()] + f"import {la}" + (f" as {b.group(3)}" if b.group(3) else "") + "\n" + t[a.end() : b.start()] + f"import {lb}" + (f" as {a.group(3)}" if a.group(3) else "") + "\n" + t[b.end() :]
                    out.append(("import", f"{p}: swap aliases of {la}, {lb}", {p: new}))
    elif kind == "mark":
        for d in tree.all_decls():
            for m in re.finditer(r'#(key|value)\("([^"]*)"\)', d.text):
                new = d.text[: m.start(2)] + m.group(2) + "_mx" + d.text[m.end(2) :]
                out.append(("mark", f"{d.path}: {d.name} #{m.group(1)}(\"{m.group(2)}\") -> _mx", {d.path: tree.replaced(d, new)}))
            for m in re.finditer(r"^#(must_use|also_mut|used_up|c\([^)]*\)|c)\n", d.text, re.M):
                new = d.text[: m.start()] + d.text[m.end() :]
                out.append(("mark", f"{d.path}: {d.name} remove #{m.group(1)}", {d.path: tree.replaced(d, new)}))
            if d.kind == "fn" and d.pub and "#must_use" not in d.text and re.search(r"\) \S+ \{$", d.header.rstrip()):
                out.append(("mark", f"{d.path}: {d.name} add #must_use", {d.path: tree.replaced(d, "#must_use\n" + d.text)}))
    elif kind == "const":
        for d in decls:
            if d.kind != "const":
                continue
            m = re.search(r"= (.*)$", d.header.rstrip())
            if not m:
                continue
            lit = re.search(r"\b(\d+)\b", m.group(1))
            if lit:
                v = int(lit.group(1))
                off = d.text.find(d.header) + m.start(1) + lit.start(1)
                new = d.text[:off] + str(v + 1) + d.text[off + len(lit.group(1)) :]
                out.append(("const", f"{d.path}: const {d.name} {v} -> {v + 1}", {d.path: tree.replaced(d, new)}))
            s = re.search(r'"([^"\\$]*)"', m.group(1))
            if s:
                off = d.text.find(d.header) + m.start(1) + s.end(1)
                new = d.text[:off] + "mx" + d.text[off:]
                out.append(("const", f"{d.path}: const {d.name} string + mx", {d.path: tree.replaced(d, new)}))
    elif kind == "implements":
        for d in decls:
            if d.kind not in ("struct", "enum"):
                continue
            m = re.search(r" implements ([^{]+?) ?\{", d.header)
            if m:
                items = [x.strip() for x in m.group(1).split(",")]
                for i, it in enumerate(items):
                    rest = items[:i] + items[i + 1 :]
                    clause = (" implements " + ", ".join(rest)) if rest else ""
                    hdr = d.header[: m.start()] + clause + d.header[m.end() - 2 :]
                    out.append(("implements", f"{d.path}: {d.name} drop implements {it}", {d.path: tree.replaced(d, d.text.replace(d.header, hdr, 1))}))
                have = set(items)
            else:
                have = set()
            for iface in IFACES:
                if iface in have or "<" in d.header:
                    continue
                if m:
                    hdr = d.header[: m.end(1)] + ", " + iface + d.header[m.end(1) :]
                else:
                    hdr = re.sub(r" ?\{", f" implements {iface} {{", d.header, count=1)
                out.append(("implements", f"{d.path}: {d.name} add implements {iface}", {d.path: tree.replaced(d, d.text.replace(d.header, hdr, 1))}))
    elif kind == "hook":
        for d in decls:
            if d.kind != "fn" or not d.receiver:
                continue
            if d.name not in HOOKS and d.name not in ("==", "<"):
                continue
            head, body = body_split(d)
            s = re.search(r'"([^"\\$]+)"', body)
            if s:
                new = head + body[: s.end(1)] + "!" + body[s.end(1) :]
                out.append(("hook", f"{d.path}: {d.receiver}.{d.name} body string + !", {d.path: tree.replaced(d, new)}))
            lit = re.search(r"(?<![\w.])(\d+)(?![\w.])", body)
            if lit:
                new = head + body[: lit.start(1)] + str(int(lit.group(1)) + 1) + body[lit.end(1) :]
                out.append(("hook", f"{d.path}: {d.receiver}.{d.name} body literal {lit.group(1)} + 1", {d.path: tree.replaced(d, new)}))
            r = re.search(r"^(    return )(.+)$", body, re.M)
            if r and d.name in ("==", "<"):
                new = head + body[: r.start(2)] + "!(" + r.group(2) + ")" + body[r.end(2) :]
                out.append(("hook", f"{d.path}: {d.receiver}.{d.name} result negated", {d.path: tree.replaced(d, new)}))
    elif kind == "constraint":
        for d in decls:
            for m in re.finditer(r"<(\w+): ([\w:]+)>", d.header):
                for repl in [f"<{m.group(1)}>"] + [f"<{m.group(1)}: {c}>" for c in ("std::Equality", "std::Order", "std::Integer") if c != m.group(2)]:
                    hdr = d.header[: m.start()] + repl + d.header[m.end() :]
                    out.append(("constraint", f"{d.path}: {d.name} constraint {m.group(0)} -> {repl}", {d.path: tree.replaced(d, d.text.replace(d.header, hdr, 1))}))
    elif kind in ("add-field", "field-order", "field-default"):
        for d in decls:
            if d.kind != "struct" or not d.header.rstrip().endswith("{"):
                continue
            fields = list(re.finditer(r"^    (\w+): ([^\n]+),\n", d.text, re.M))
            if not fields:
                continue
            if kind == "add-field":
                at = fields[0].start()
                new = d.text[:at] + "    mx_pad: u64 = 0,\n" + d.text[at:]
                out.append((kind, f"{d.path}: struct {d.name} add first field mx_pad: u64 = 0", {d.path: tree.replaced(d, new)}))
            elif kind == "field-order":
                for a, b in zip(fields, fields[1:]):
                    if b.start() != a.end():
                        continue
                    new = d.text[: a.start()] + b.group(0) + a.group(0) + d.text[b.end() :]
                    out.append((kind, f"{d.path}: struct {d.name} swap fields {a.group(1)}, {b.group(1)}", {d.path: tree.replaced(d, new)}))
            else:
                for f in fields:
                    m = re.match(r"(.*) = (\d+)$", f.group(2))
                    if m:
                        at = f.start(2) + m.start(2)
                        new = d.text[:at] + str(int(m.group(2)) + 1) + d.text[at + len(m.group(2)) :]
                        out.append((kind, f"{d.path}: struct {d.name} field {f.group(1)} default {m.group(2)} -> +1", {d.path: tree.replaced(d, new)}))
    elif kind == "variant-order":
        for d in decls:
            if d.kind != "enum":
                continue
            vs = list(re.finditer(r"^    (\w+)( #value\([^)]*\))?,\n", d.text, re.M))
            for a, b in zip(vs, vs[1:]):
                if b.start() != a.end():
                    continue
                new = d.text[: a.start()] + b.group(0) + a.group(0) + d.text[b.end() :]
                out.append((kind, f"{d.path}: enum {d.name} swap variants {a.group(1)}, {b.group(1)}", {d.path: tree.replaced(d, new)}))
    elif kind == "line":
        for d in decls:
            if d.kind == "fn" and body_split(d)[1]:
                head, body = body_split(d)
                out.append((kind, f"{d.path}: a line more in fn {d.name}", {d.path: tree.replaced(d, head + "    // mx\n" + body)}))
    elif kind == "interface":
        for d in decls:
            if d.kind != "interface":
                continue
            ms = list(re.finditer(r"^    fn .*\n", d.text, re.M))
            for m in ms:
                out.append((kind, f"{d.path}: interface {d.name} drops {m.group(0).strip()}", {d.path: tree.replaced(d, d.text[: m.start()] + d.text[m.end() :])}))
            for a, b in zip(ms, ms[1:]):
                new = d.text[: a.start()] + b.group(0) + d.text[a.end() : b.start()] + a.group(0) + d.text[b.end() :]
                out.append((kind, f"{d.path}: interface {d.name} swaps {a.group(0).strip()}, {b.group(0).strip()}", {d.path: tree.replaced(d, new)}))
    elif kind == "local-name":
        # A function named like a local: the local still wins where it is one.
        for p, t in tree.files.items():
            for name in sorted(set(re.findall(r"\b(?:let|var) (\w{3,})[ :]", t))):
                out.append((kind, f"{p}: fn {name}, as a local there", {p: t + f"\nfn {name}() i64 {{\n    return 1\n}}\n"}))
    return out


def modules_paths(modules, root):
    """Module paths as imports write them, from module directories under pkg/src."""
    out = []
    for m in modules:
        rel = os.path.relpath(m, "std" if root == "std" else "pkg/src")
        if rel.startswith(".."):
            continue
        out.append(root if rel == "." else root + "::" + rel.replace("/", "::"))
    return out


def pick(tree, rng, n, kinds=KINDS):
    """`n` mutations, spread over the kinds that have candidates, seeded by `rng`."""
    modules = sorted({os.path.dirname(p) for p in tree.files if "/src" in p or p.startswith("std")})
    pools = {k: mutations(tree, k, rng, modules) for k in kinds}
    pools = {k: v for k, v in pools.items() if v}
    chosen = []
    seen = set()
    ks = sorted(pools)
    i = 0
    while len(chosen) < n and any(pools.values()):
        k = ks[i % len(ks)]
        i += 1
        if pools[k]:
            kind, desc, edits = pools[k].pop(rng.randrange(len(pools[k])))
            if kind == "rename-all":
                name = edits
                edits = {p: word_sub(t, name, name + "_mx") for p, t in tree.files.items() if name in t}
            changes = {p: x() if callable(x) else x for p, x in edits.items()}
            changes = {p: x for p, x in changes.items() if tree.files.get(p) != x}
            key = tuple(sorted(changes.items()))
            if changes and key not in seen:
                seen.add(key)
                chosen.append((kind, desc, changes))
    return chosen
