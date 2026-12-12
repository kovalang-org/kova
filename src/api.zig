//! The syntax-level public surface of a package, for the documentation command and symbol lookup.

const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const format = @import("format.zig");
const lexer = @import("lexer.zig");
const targets = @import("target.zig");
const types = @import("checker/types.zig");
const builtinType = @import("checker/generics.zig").builtinType;
const Allocator = std.mem.Allocator;

pub const command = "doc";
pub const std_header = "# Kova standard library API. Use `kova doc <name>` for details.\n";

pub const Kind = enum {
    @"struct",
    @"enum",
    interface,
    alias,
    builtin,
    @"const",
    function,
    iterator,
    field,
    variant,
    requirement,

    pub fn isType(kind: Kind) bool {
        return switch (kind) {
            .@"struct", .@"enum", .interface, .alias, .builtin => true,
            else => false,
        };
    }
};

pub const Entry = struct {
    module: []const u8,
    kind: Kind,
    /// The unqualified name, and the type/parent if the name belongs to one.
    name: []const u8,
    owner: ?[]const u8,
    declaration: []const u8,
    writable: ?[]const u8 = null,
    operator_forms: ?[]const u8 = null,
    c_call_mark: ?ast.CCallMark,
    comments: []const []const u8,
    file: []const u8,
    line: u32,
    name_start: u32,
    qualified_name: []const u8,
    /// The declaration's source text (with leading doc comments and marks), for `--src`.
    source: []const u8 = "",
};

pub const File = struct { src: *const diag.Source, tree: ast.File, lexed: lexer.Lexed };

/// Collects entries from parsed files, ordered by module and qualified name. The fallback
/// module name is used when a parsed source has no module name.
pub fn extract(arena: Allocator, files: []const File, fallback: []const u8) ![]const Entry {
    return collect(arena, files, fallback);
}

fn collect(arena: Allocator, files: []const File, fallback: []const u8) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    for (files) |*f| {
        if (targets.isTest(f.src.name)) continue;
        var collector: Collector = .{
            .arena = arena,
            .src = f.src,
            .file = f,
            .files = files,
            .module = if (f.src.module.len > 0) f.src.module else fallback,
            .std_only = f.src.in_std and types.stdOnlyOf(f.src.module) != null,
            .entries = &entries,
        };
        try format.surface(arena, f.src.text, f.lexed, f.tree, &collector);
    }
    std.mem.sort(Entry, entries.items, {}, lessThan);
    return entries.items;
}

/// In a dependency, a public attachment is visible only through a public type in its own module.
pub fn extractDependency(arena: Allocator, files: []const File, fallback: []const u8) ![]const Entry {
    const entries = try collect(arena, files, fallback);
    var kept: usize = 0;
    for (entries) |e| {
        if (e.kind == .function or e.kind == .iterator) {
            if (e.owner) |owner| {
                const key: EntryKey = .{ .module = e.module, .name = ast.attachmentBase(owner) };
                // The public type, if any, sorts before its attachments.
                const type_public = if (std.sort.binarySearch(Entry, entries[0..kept], key, compareName)) |i|
                    entries[i].kind == .@"struct" or entries[i].kind == .@"enum"
                else
                    false;
                if (!ast.functionIsPublic(true, type_public)) continue;
            }
        }
        entries[kept] = e;
        kept += 1;
    }
    return entries[0..kept];
}

const EntryKey = struct { module: []const u8, name: []const u8 };

fn compareName(key: EntryKey, e: Entry) std.math.Order {
    const order = std.mem.order(u8, key.module, e.module);
    return if (order != .eq) order else std.mem.order(u8, key.name, e.qualified_name);
}

fn lessThan(_: void, a: Entry, b: Entry) bool {
    return switch (compareName(.{ .module = a.module, .name = a.qualified_name }, b)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.order(u8, a.declaration, b.declaration) == .lt,
    };
}

/// A documentation symbol spelling, before the caller applies module scope.
pub const SymbolPath = struct {
    module: ?[]const u8 = null,
    name: []const u8,
    member: ?[]const u8 = null,
    arrow: bool = false,

    pub fn parse(text: []const u8) ?SymbolPath {
        var path: SymbolPath = .{ .name = text };
        var start: usize = 0;
        var args: ?usize = null;
        var i: usize = 0;
        while (i < text.len) {
            const tail = text[i..];
            if (std.mem.startsWith(u8, tail, "::")) {
                if (path.member != null or args != null) return null;
                path.module = text[0..i];
                i += 2;
                start = i;
            } else if (tail[0] == '.' or std.mem.startsWith(u8, tail, "->")) {
                if (path.member != null) return null;
                path.name = text[start .. args orelse i];
                path.arrow = tail[0] == '-';
                i += if (path.arrow) @as(usize, 2) else 1;
                start = i;
                path.member = text[start..];
                args = null;
            } else if (tail[0] == '<' and args == null and i > start) {
                args = i;
                i = typeArgsEnd(text, i) orelse return null;
            } else {
                if (args != null or tail[0] == '>' or tail[0] == '<') return null;
                i += 1;
            }
        }
        const last = text[start .. args orelse text.len];
        if (path.member != null) path.member = last else path.name = last;
        return path;
    }

    /// All exact declarations in one visible module's entries, sorted by qualified name.
    /// Keep equal names in order so the caller can report ambiguity rather than pick one.
    pub fn lookup(path: SymbolPath, entries: []const Entry) []const Entry {
        var key = path;
        if (key.member != null) key.name = arrayOwner(key.name) orelse key.name;
        const first = std.sort.lowerBound(Entry, entries, key, compare);
        var end = first;
        while (end < entries.len and compare(key, entries[end]) == .eq) end += 1;
        return entries[first..end];
    }

    fn compare(key: SymbolPath, entry: Entry) std.math.Order {
        const member = key.member orelse return std.mem.order(u8, key.name, entry.qualified_name);
        const prefix = compareOwner(key.name, entry);
        if (prefix != .eq) return prefix;
        return std.mem.order(u8, member, entry.qualified_name[key.name.len + 1 ..]);
    }
};

fn typeArgsEnd(text: []const u8, open: usize) ?usize {
    var depth: usize = 1;
    for (open + 1..text.len) |i| {
        if (text[i] == '<') depth += 1;
        if (text[i] == '>' and text[i - 1] != '-') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return null;
}

/// Compares an `Owner.` prefix without allocating a joined lookup key.
fn compareOwner(owner: []const u8, entry: Entry) std.math.Order {
    const name = entry.qualified_name;
    const head = std.mem.order(u8, owner, name[0..@min(name.len, owner.len)]);
    if (head != .eq) return head;
    if (name.len == owner.len) return .gt;
    return std.math.order(@as(u8, '.'), name[owner.len]);
}

pub fn hasAttachments(entries: []const Entry, owner: []const u8) bool {
    return std.sort.binarySearch(Entry, entries, owner, compareOwner) != null;
}

pub fn print(out: *std.Io.Writer, entries: []const Entry) !void {
    for (entries) |e| {
        if (e.writable != null) for (e.comments) |comment| try out.print("// {s}\n", .{comment});
        if (e.c_call_mark) |mark| try out.print("#c({t})\n", .{mark});
        try out.print("{s}: ", .{e.module});
        switch (e.kind) {
            .field, .variant, .requirement => try out.print("{s}: ", .{e.owner.?}),
            else => {},
        }
        try out.print("{s}\n", .{e.declaration});
        if (e.writable) |header| try out.print("{s}: {s}\n", .{ e.module, header });
    }
}

const Collector = struct {
    arena: Allocator,
    src: *const diag.Source,
    module: []const u8,
    std_only: bool,
    entries: *std.ArrayList(Entry),
    file: *const File,
    files: []const File,

    pub fn function(c: *Collector, f: ast.Fn, start: u32, end: u32, line: []const u8) !void {
        const index = c.entries.items.len;
        if (f.operator) |op| {
            const first = f.params[0];
            const left = ast.attachmentBase(first.type_name.text);
            const label = if (op.binary() != null)
                try std.fmt.allocPrint(c.arena, "{s} {s} {s}", .{ left, op.symbol(), ast.attachmentBase(f.params[1].type_name.text) })
            else
                try std.fmt.allocPrint(c.arena, "-{s}", .{left});
            try c.add(.function, null, .{ .text = label, .start = f.name.start }, start, end, f.marks, line);
            if (index != c.entries.items.len) c.entries.items[index].operator_forms = try c.operatorForms(f, op);
            return;
        }
        try c.add(if (f.iterator) .iterator else .function, if (f.owner) |o| o.text else null, f.name, start, end, f.marks, line);
        if (index == c.entries.items.len or f.alsoMut() == null) return;
        if (f.writableHeader()) |header| {
            const raw = try std.fmt.allocPrint(c.arena, "pub {f}", .{header});
            c.entries.items[index].writable = if (c.src.in_std) try rewriteSliceSpelling(c.arena, raw) else raw;
        }
    }

    fn operatorForms(c: *Collector, f: ast.Fn, op: ast.Operator) !?[]const u8 {
        if (op == .eq) return "!=";
        if (op == .lt) return "<=, >, >=";
        const ret = f.ret orelse return null;
        const bin = op.binary() orelse return null;
        const lhs = f.params[0];
        const rhs = f.params[1];
        const plain = try ast.withoutTypeConstraints(c.arena, lhs.type_name.text);
        if (bin.syntax().assignment == null) return null;
        const C = @import("checked.zig");
        const l = c.aliasTarget(plain);
        const ret_type = c.aliasTarget(ret.text);
        const left_name = l.scoped() orelse return null;
        const result_name = ret_type.scoped() orelse return null;
        if (!std.mem.eql(u8, left_name.name, result_name.name) or !std.mem.eql(u8, left_name.module, result_name.module)) return null;
        const right = rhs.type_name.text;
        const scalar = if (C.Type.fromName(c.aliasTarget(right).text)) |t| t.isNumber() else blk: {
            // A bare type parameter of the left operand can scale it only if numeric.
            const base = ast.attachmentBase(plain);
            if (base.len == plain.len) break :blk false;
            var args = std.mem.splitSequence(u8, plain[base.len + 1 .. plain.len - 1], ", ");
            while (args.next()) |arg| if (std.mem.eql(u8, arg, right)) break :blk true;
            break :blk false;
        };
        return if (op == .mul and scalar)
            try std.fmt.allocPrint(c.arena, "{s} * {s}, {s} *= {s}", .{ rhs.name.text, lhs.name.text, lhs.name.text, rhs.name.text })
        else
            try std.fmt.allocPrint(c.arena, "{s} {s}= {s}", .{ lhs.name.text, op.symbol(), rhs.name.text });
    }

    const WrittenType = struct {
        file: *const File,
        text: []const u8,

        fn scoped(w: WrittenType) ?struct { module: []const u8, name: []const u8 } {
            const base = ast.attachmentBase(w.text);
            const sep = std.mem.indexOf(u8, base, "::") orelse return .{ .module = w.file.src.module, .name = w.text };
            for (w.file.tree.imports) |imp| {
                if (std.mem.eql(u8, imp.binds(), base[0..sep])) return .{ .module = imp.path, .name = w.text[sep + 2 ..] };
            }
            return null;
        }
    };

    /// Follow aliases for the surface forms without checking or loading any more files.
    fn aliasTarget(c: *const Collector, spelling: []const u8) WrittenType {
        var written: WrittenType = .{ .file = c.file, .text = spelling };
        for (0..1024) |_| written = c.throughAlias(written) orelse return written;
        return .{ .file = c.file, .text = spelling };
    }

    fn throughAlias(c: *const Collector, written: WrittenType) ?WrittenType {
        if (std.mem.indexOfScalar(u8, written.text, '<') != null) return null;
        const target = written.scoped() orelse return null;
        for (c.files) |*f| {
            if (!std.mem.eql(u8, f.src.module, target.module)) continue;
            for (f.tree.decls) |d| {
                if (d == .alias and std.mem.eql(u8, d.alias.name.text, target.name)) return .{ .file = f, .text = d.alias.target.text };
            }
        }
        return null;
    }

    pub fn add(c: *Collector, kind: Kind, owner: ?[]const u8, name: ast.Name, lead: u32, end: u32, marks: []const ast.Mark, declaration: []const u8) !void {
        // Built-in types' attachments don't go through a module import, e.g. f32x8.load.
        if (c.std_only) {
            if (kind != .function and kind != .iterator) return;
            if (builtinType(owner orelse return) == null) return;
        }
        if (kind == .requirement and c.src.in_std and std.mem.eql(u8, c.src.module, "std") and
            std.mem.eql(u8, owner.?, "Capability") and !types.Capability.capability.publicMethod(name.text)) return;
        const is_std_slice = c.src.in_std and kind == .@"struct" and std.mem.eql(u8, c.module, "std") and std.mem.eql(u8, name.text, "Slice");
        const entry_kind: Kind = if (is_std_slice) .builtin else kind;
        const entry_name: []const u8 = if (is_std_slice) "[]T" else name.text;
        const entry_owner: ?[]const u8 = if (owner) |o| normalizeOwner(c.src.in_std, o) else null;
        const qualified = if (entry_owner) |o| try std.fmt.allocPrint(c.arena, "{s}.{s}", .{ ast.attachmentBase(o), entry_name }) else entry_name;
        var comments = try leadingComments(c.arena, c.src, lead);
        const shown = blk: {
            if (c.src.in_std and kind == .interface and std.mem.eql(u8, c.module, "std") and std.mem.eql(u8, name.text, "Clone"))
                break :blk "pub constraint Clone";
            if (c.src.in_std) {
                var text = try rewriteSliceSpelling(c.arena, declaration);
                if (is_std_slice and std.mem.startsWith(u8, text, "pub struct ")) {
                    text = try std.fmt.allocPrint(c.arena, "pub builtin {s}", .{text["pub struct ".len..]});
                }
                break :blk text;
            }
            break :blk declaration;
        };
        var i = marks.len;
        while (i > 0 and comments.len == 0) {
            i -= 1;
            comments = try leadingComments(c.arena, c.src, marks[i].start);
        }
        try c.entries.append(c.arena, .{
            .module = c.module,
            .kind = entry_kind,
            .name = entry_name,
            .owner = entry_owner,
            .declaration = shown,
            .c_call_mark = for (marks) |m| {
                if (m.cCall()) |mark| break mark;
            } else null,
            .comments = comments,
            .file = c.src.name,
            .line = c.src.lineCol(name.start).line,
            .name_start = name.start,
            .qualified_name = qualified,
            .source = try sourceSlice(c.arena, c.src, lead, marks, end),
        });
    }
};

fn normalizeOwner(in_std: bool, owner: []const u8) []const u8 {
    if (!in_std) return owner;
    if (std.mem.eql(u8, owner, "Slice") or std.mem.startsWith(u8, owner, "Slice<")) return "[]T";
    if (std.mem.startsWith(u8, owner, "?(")) return "?T";
    return owner;
}

/// Rewrites internal `std` `Slice<...>` spellings to reader-facing `[]T` / `[](T: ...)`
/// forms (design/doc.md).
pub fn rewriteSliceSpelling(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, text, "Slice<") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const pos = std.mem.indexOfPos(u8, text, i, "Slice<") orelse {
            try out.appendSlice(arena, text[i..]);
            break;
        };
        const preceded_by_ident = pos > 0 and (std.ascii.isAlphanumeric(text[pos - 1]) or text[pos - 1] == '_');
        if (preceded_by_ident) {
            try out.appendSlice(arena, text[i .. pos + "Slice<".len]);
            i = pos + "Slice<".len;
            continue;
        }
        var depth: usize = 1;
        var j = pos + "Slice<".len;
        while (j < text.len and depth > 0) : (j += 1) {
            if (text[j] == '<') depth += 1 else if (text[j] == '>') depth -= 1;
        }
        if (depth != 0) {
            try out.appendSlice(arena, text[i..]);
            break;
        }
        try out.appendSlice(arena, text[i..pos]);
        const inner = try rewriteSliceSpelling(arena, text[pos + "Slice<".len .. j - 1]);
        if (hasSingleColon(inner)) {
            try out.print(arena, "[]({s})", .{inner});
        } else {
            try out.print(arena, "[]{s}", .{inner});
        }
        i = j;
    }
    return out.items;
}

/// True when `text` contains a single `:` (a generic constraint like `T: std::Equality`),
/// ignoring module path separators `::`.
fn hasSingleColon(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != ':') continue;
        if (i + 1 < text.len and text[i + 1] == ':') {
            i += 1;
            continue;
        }
        return true;
    }
    return false;
}

/// The declaration's source text from its leading comments/marks through `end`, dedented
/// by the common leading whitespace of its lines.
pub fn sourceSlice(arena: Allocator, src: *const diag.Source, lead: u32, marks: []const ast.Mark, end: u32) ![]const u8 {
    var first_at = lead;
    for (marks) |m| if (m.start < first_at) {
        first_at = m.start;
    };
    var first_line = src.lineCol(first_at).line;
    if (std.mem.trim(u8, src.text[src.line_starts[first_line - 1]..first_at], " \t").len == 0) {
        while (first_line > 1 and std.mem.startsWith(u8, std.mem.trimStart(u8, src.lineText(first_line - 1), " \t"), "//")) {
            first_line -= 1;
        }
    }
    const end_offset = if (end > 0 and end <= src.text.len) end - 1 else @min(first_at, @as(u32, @intCast(if (src.text.len > 0) src.text.len - 1 else 0)));
    const last_line = @max(first_line, src.lineCol(end_offset).line);
    const start_byte = src.line_starts[first_line - 1];
    const end_byte = if (last_line < src.line_starts.len) src.line_starts[last_line] else @as(u32, @intCast(src.text.len));
    const raw = std.mem.trimEnd(u8, src.text[start_byte..end_byte], "\r\n");
    return dedent(arena, raw);
}

fn dedent(arena: Allocator, text: []const u8) ![]const u8 {
    var min_indent: ?usize = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        var indent: usize = 0;
        while (indent < line.len and (line[indent] == ' ' or line[indent] == '\t')) : (indent += 1) {}
        min_indent = if (min_indent) |m| @min(m, indent) else indent;
    }
    const strip = min_indent orelse 0;
    if (strip == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    lines.reset();
    var first = true;
    while (lines.next()) |raw| : (first = false) {
        if (!first) try out.append(arena, '\n');
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len >= strip) try out.appendSlice(arena, line[strip..]) else try out.appendSlice(arena, std.mem.trimStart(u8, line, " \t"));
    }
    return out.items;
}

pub const ModuleOverview = struct {
    comments: []const []const u8 = &.{},
    src: ?*const diag.Source = null,
};

/// The leading `//` module doc comment block for `mod_path`, from its primary file
/// (`<name>.kova`, `lib.kova`, `main.kova`, or single file / explicitly titled file).
/// Without a comment, still give the file where one can be added.
pub fn moduleDoc(arena: Allocator, files: []const File, mod_path: []const u8) !ModuleOverview {
    const last = if (std.mem.lastIndexOf(u8, mod_path, "::")) |i| mod_path[i + 2 ..] else mod_path;
    const preferred = try std.fmt.allocPrint(arena, "{s}.kova", .{last});
    var mod_files: std.ArrayList(*const diag.Source) = .empty;
    for (files) |f| {
        if (targets.isTest(f.src.name)) continue;
        const m = if (f.src.module.len > 0) f.src.module else mod_path;
        if (std.mem.eql(u8, m, mod_path)) try mod_files.append(arena, f.src);
    }
    var primary: ?*const diag.Source = null;
    for ([_][]const u8{ preferred, "lib.kova", "main.kova" }) |candidate| {
        for (mod_files.items) |src| {
            if (std.mem.eql(u8, std.fs.path.basename(src.name), candidate)) {
                if (primary == null) primary = src;
                const doc = try leadingModuleDoc(arena, src);
                if (doc.len > 0) return .{ .comments = doc, .src = src };
            }
        }
    }
    // Single file in module (non-`std` root), or file whose first comment names `` `<mod_path>` ``.
    if (!std.mem.eql(u8, mod_path, "std")) {
        if (mod_files.items.len == 1) {
            const src = mod_files.items[0];
            return .{ .comments = try leadingModuleDoc(arena, src), .src = src };
        }
        const tag = try std.fmt.allocPrint(arena, "`{s}`", .{mod_path});
        for (mod_files.items) |src| {
            const doc = try leadingModuleDoc(arena, src);
            if (doc.len > 0 and std.mem.startsWith(u8, doc[0], tag)) return .{ .comments = doc, .src = src };
        }
    }
    return .{ .src = primary orelse if (mod_files.items.len > 0) mod_files.items[0] else null };
}

/// The last `//` block above the first `import` or declaration of `src`, as Go takes the block
/// next to `package`: blocks above it, as a licence header, are not documentation. A block
/// directly above a declaration (no blank line, no `import`) belongs to that declaration, and
/// a licence header is never the overview, even alone.
pub fn leadingModuleDoc(arena: Allocator, src: *const diag.Source) ![]const []const u8 {
    var overview: ?[2]u32 = null;
    var block: ?u32 = null;
    var n: u32 = 1;
    while (n <= src.line_starts.len) : (n += 1) {
        const line = std.mem.trimStart(u8, src.lineText(n), " \t");
        if (std.mem.startsWith(u8, line, "//")) {
            if (block == null) block = n;
            continue;
        }
        const is_import = std.mem.startsWith(u8, line, "import ") or std.mem.startsWith(u8, line, "import\t");
        if (block) |first| {
            if ((line.len == 0 or is_import) and !isLicence(src, first)) overview = .{ first, n };
        }
        block = null;
        if (line.len != 0) break;
    } else if (block) |first| {
        if (!isLicence(src, first)) overview = .{ first, n };
    }
    const range = overview orelse return &.{};
    return commentLines(arena, src, range[0], range[1]);
}

/// Whether the comment block starting on line `first` is a licence header, by the words such
/// headers start with: `Copyright`, `SPDX-License-Identifier` or `Licensed`.
fn isLicence(src: *const diag.Source, first: u32) bool {
    const text = std.mem.trimStart(u8, std.mem.trimStart(u8, src.lineText(first), " \t")[2..], " \t");
    for ([_][]const u8{ "copyright", "spdx-license-identifier", "licensed " }) |word| {
        if (std.ascii.startsWithIgnoreCase(text, word)) return true;
    }
    return false;
}

/// The text of comment lines `first..end`, after `//` and one space.
fn commentLines(arena: Allocator, src: *const diag.Source, first: u32, end: u32) ![]const []const u8 {
    const comments = try arena.alloc([]const u8, end - first);
    for (comments, first..) |*comment, n| {
        const text = std.mem.trimStart(u8, src.lineText(@intCast(n)), " \t")[2..];
        comment.* = if (std.mem.startsWith(u8, text, " ")) text[1..] else text;
    }
    return comments;
}

/// Comment-only lines immediately above this position, in source order. A blank line
/// or a comment after code is not attached to the next declaration.
fn leadingComments(arena: Allocator, src: *const diag.Source, at: u32) ![]const []const u8 {
    const line = src.lineCol(at).line;
    if (std.mem.trim(u8, src.text[src.line_starts[line - 1]..at], " \t").len != 0) return &.{};
    var first = line;
    while (first > 1 and std.mem.startsWith(u8, std.mem.trimStart(u8, src.lineText(first - 1), " \t"), "//")) first -= 1;
    return commentLines(arena, src, first, line);
}

test "structured entries retain only adjacent leading comments and the name's location" {
    const parser = @import("parser.zig");
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const text =
        \\// Detached from the declaration.
        \\
        \\// Its first line.
        \\//     indented example
        \\#must_use
        \\pub fn z() u32 { return 1 } // Not documentation for a.
        \\pub fn a() {}
        \\
        \\// This is farther from y than the comment below its mark.
        \\#must_use
        \\// The closest comment.
        \\pub fn y() u32 { return 2 }
        \\
    ;
    var src = try diag.Source.init(arena, "sample.kova", text);
    src.module = "std::sample";
    src.in_std = true;
    var diags: diag.List = .{ .arena = arena };
    const tree = try parser.parseStd(arena, &src, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.items.len);
    const file: File = .{ .src = &src, .tree = tree, .lexed = try lexer.tokenize(arena, text) };
    const entries = try extract(arena, &.{file}, "");
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("a", entries[0].name);
    try std.testing.expectEqual(@as(usize, 0), entries[0].comments.len);
    try std.testing.expectEqualStrings("y", entries[1].name);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"The closest comment."}), entries[1].comments);
    const z = entries[2];
    try std.testing.expectEqualStrings("z", z.name);
    try std.testing.expectEqualStrings("std::sample", z.module);
    try std.testing.expectEqual(Kind.function, z.kind);
    try std.testing.expectEqualStrings("pub fn z() u32", z.declaration);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "Its first line.", "    indented example" }), z.comments);
    try std.testing.expectEqualStrings("sample.kova", z.file);
    try std.testing.expectEqual(@as(u32, 6), z.line);
}

test "std-only modules expose only attachments called without an import" {
    const parser = @import("parser.zig");
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const text =
        \\pub struct Internal { pub x: u8 }
        \\pub fn Internal.new() Internal { return Internal{ x: 0 } }
        \\pub fn helper() {}
        \\// Called as f32x8.filled, without importing this module.
        \\pub fn f32x8.filled(x: f32) f32x8 {}
    ;
    var src = try diag.Source.init(arena, "vectors.kova", text);
    src.module = types.vectors_path;
    src.in_std = true;
    var diags: diag.List = .{ .arena = arena };
    const tree = try parser.parseStd(arena, &src, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.items.len);
    const file: File = .{ .src = &src, .tree = tree, .lexed = try lexer.tokenize(arena, text) };
    const entries = try extract(arena, &.{file}, "");
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("f32x8.filled", entries[0].qualified_name);
    try std.testing.expectEqualStrings("Called as f32x8.filled, without importing this module.", entries[0].comments[0]);
}

test "only std's capability requirements are filtered by the capability call rule" {
    const parser = @import("parser.zig");
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const text =
        \\pub interface Capability {
        \\    fn (capability: Self).cancelled() bool
        \\    fn (capability: Self).timed_out() bool
        \\    fn (capability: Self).world() Ptr<u8>
        \\}
        \\pub interface Other {
        \\    fn (x: Self).world() Ptr<u8>
        \\}
    ;
    var src = try diag.Source.init(arena, "io.kova", text);
    src.module = "std";
    src.in_std = true;
    var diags: diag.List = .{ .arena = arena };
    const tree = try parser.parseStd(arena, &src, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.items.len);
    const file: File = .{ .src = &src, .tree = tree, .lexed = try lexer.tokenize(arena, text) };
    const entries = try extract(arena, &.{file}, "");
    const names = [_][]const u8{ "Capability", "Capability.cancelled", "Capability.timed_out", "Other", "Other.world" };
    try std.testing.expectEqual(names.len, entries.len);
    for (entries, names) |entry, name| try std.testing.expectEqualStrings(name, entry.qualified_name);

    const all_names = [_][]const u8{ "Capability", "Capability.cancelled", "Capability.timed_out", "Capability.world", "Other", "Other.world" };
    src.in_std = false;
    const user = try extract(arena, &.{file}, "");
    try std.testing.expectEqual(all_names.len, user.len);
    for (user, all_names) |entry, name| try std.testing.expectEqualStrings(name, entry.qualified_name);

    src.in_std = true;
    src.module = "std::other";
    const submodule = try extract(arena, &.{file}, "");
    try std.testing.expectEqual(all_names.len, submodule.len);
    for (submodule, all_names) |entry, name| try std.testing.expectEqualStrings(name, entry.qualified_name);
}

test "rewriteSliceSpelling converts Slice<...> without touching qualified types or identifiers" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    try std.testing.expectEqualStrings("pub fn (xs: mut []T)->sort_by(less: fn(T, T) bool)", try rewriteSliceSpelling(a, "pub fn (xs: mut Slice<T>)->sort_by(less: fn(T, T) bool)"));
    try std.testing.expectEqualStrings("pub fn (xs: [](T: std::Equality)).ends_with(run: []T) bool", try rewriteSliceSpelling(a, "pub fn (xs: Slice<T: std::Equality>).ends_with(run: Slice<T>) bool"));
    try std.testing.expectEqualStrings("[]std::Foo", try rewriteSliceSpelling(a, "Slice<std::Foo>"));
    try std.testing.expectEqualStrings("[][]u8", try rewriteSliceSpelling(a, "Slice<Slice<u8>>"));
    try std.testing.expectEqualStrings("MySlice<T>", try rewriteSliceSpelling(a, "MySlice<T>"));
}

/// A module's extracted documentation surface for coverage and link checking.
pub const DocModule = struct {
    path: []const u8,
    std_only: bool = false,
    overview: ModuleOverview = .{},
    files: []const File,
    /// Reference modules (such as dependencies) resolve links but are not checked.
    check: bool = true,
    entries: []const Entry = &.{},
};

/// A documentation coverage or backticked cross-reference issue.
pub const DocIssue = struct {
    kind: enum { missing_module_doc, missing_doc, broken_link },
    module: []const u8,
    src: *const diag.Source,
    offset: u32,
    symbol: []const u8,
    link: []const u8 = "",
};

/// Verifies documentation coverage and backticked qualified symbol links in checked modules:
/// - Every non-`std_only` module has a non-empty module overview comment.
/// - Every extracted public entry (types, functions, iterators, constants, interface
///   requirements, builtins) has a non-empty doc comment, but for fields and variants, whose
///   type's doc explains them, and methods implementing a requirement of an interface their
///   type names after `implements`, whose doc is the requirement's.
/// - Every backticked qualified symbol (`mod::sym`, `Type.member`, `Type->member`,
///   `[]T.member`, `[N]T.member`, `u32.wrap`, etc.) resolves to an existing public symbol.
///   Unqualified prose backticks (`n`, `xs[i]`, `x == 0`, lowercase receivers like `io.within(d)`)
///   are ignored.
pub fn checkDocs(arena: Allocator, modules: []const DocModule) ![]const DocIssue {
    var issues: std.ArrayList(DocIssue) = .empty;
    for (modules) |mod| {
        if (!mod.check) continue;
        if (mod.overview.src) |src| {
            if (!mod.std_only and !hasNonEmptyComment(mod.overview.comments)) {
                try issues.append(arena, .{
                    .kind = .missing_module_doc,
                    .module = mod.path,
                    .src = src,
                    .offset = 0,
                    .symbol = mod.path,
                });
            }
            try checkCommentLinks(arena, modules, mod.path, docFile(mod.files, src.name), mod.path, mod.overview.comments, &issues);
        }
        for (mod.entries) |e| {
            const file = docFile(mod.files, e.file);
            if (!hasNonEmptyComment(e.comments) and needsDoc(modules, mod, e)) {
                try issues.append(arena, .{
                    .kind = .missing_doc,
                    .module = mod.path,
                    .src = file.src,
                    .offset = e.name_start,
                    .symbol = e.qualified_name,
                });
            }
            try checkCommentLinks(arena, modules, mod.path, file, e.qualified_name, e.comments, &issues);
        }
    }
    return issues.items;
}

fn needsDoc(modules: []const DocModule, mod: DocModule, e: Entry) bool {
    return switch (e.kind) {
        .field, .variant => false,
        .function, .iterator => !implementsRequirement(modules, mod, e),
        else => true,
    };
}

/// Whether method `e` of `mod` has the name of a requirement of an interface after its type's
/// `implements`.
fn implementsRequirement(modules: []const DocModule, mod: DocModule, e: Entry) bool {
    const owner = ast.attachmentBase(e.owner orelse return false);
    for (mod.files) |f| {
        if (targets.isTest(f.src.name)) continue;
        if (f.src.module.len > 0 and !std.mem.eql(u8, f.src.module, mod.path)) continue;
        for (f.tree.decls) |d| {
            const name, const interfaces = switch (d) {
                .@"struct" => |s| .{ s.name, s.implements },
                .@"enum" => |en| .{ en.name, en.implements },
                .builtin => |b| .{ b.name, b.implements },
                else => continue,
            };
            if (!std.mem.eql(u8, ast.attachmentBase(name.text), owner)) continue;
            for (interfaces) |interface| {
                const sep = std.mem.lastIndexOf(u8, interface.text, "::");
                const path: SymbolPath = .{ .name = if (sep) |i| interface.text[i + 2 ..] else interface.text, .member = e.name };
                const module = if (sep) |i| qualifiedModule(modules, f.tree.imports, interface.text[0..i]) orelse continue else mod.path;
                if (hasRequirement(modules, module, path) or (sep == null and hasRequirement(modules, "std", path))) return true;
            }
        }
    }
    return false;
}

fn hasRequirement(modules: []const DocModule, module: []const u8, path: SymbolPath) bool {
    for (modules) |m| {
        if (!std.mem.eql(u8, m.path, module)) continue;
        for (path.lookup(m.entries)) |r| if (r.kind == .requirement) return true;
    }
    return false;
}

// The overview and entries are extracted from these same parsed files.
fn docFile(files: []const File, name: []const u8) File {
    for (files) |f| if (std.mem.eql(u8, f.src.name, name)) return f;
    unreachable;
}

fn hasNonEmptyComment(lines: []const []const u8) bool {
    for (lines) |line| {
        if (std.mem.trim(u8, line, " \t\r").len > 0) return true;
    }
    return false;
}

fn docModule(modules: []const DocModule, name: []const u8) ?[]const u8 {
    var alias: ?[]const u8 = null;
    for (modules) |mod| {
        if (mod.std_only) continue;
        if (std.mem.eql(u8, mod.path, name)) return mod.path;
        if (std.mem.startsWith(u8, mod.path, "std::") and std.mem.eql(u8, mod.path["std::".len..], name)) alias = mod.path;
    }
    return alias;
}

fn hasDocSymbol(modules: []const DocModule, module: []const u8, path: SymbolPath) bool {
    const std_root = std.mem.eql(u8, module, "std");
    for (modules) |mod| {
        if (mod.std_only and !std_root) continue;
        if (!mod.std_only and !std.mem.eql(u8, mod.path, module)) continue;
        if (path.lookup(mod.entries).len != 0) return true;
        if (std_root and path.member == null and hasAttachments(mod.entries, path.name)) return true;
    }
    // These compiler-provided names have no API entry to link to.
    if (!std_root) return false;
    if (path.member) |member| return isNumericTypeConst(path.name, member);
    return isCompilerStdSymbol(path.name);
}

fn resolvesDocLink(modules: []const DocModule, current: []const u8, imports: []const ast.Import, path: SymbolPath) bool {
    if (path.module) |qualifier| {
        const module = qualifiedModule(modules, imports, qualifier) orelse return false;
        return hasDocSymbol(modules, module, path);
    }
    // Relative members look in this module and then in the implicit std root.
    return hasDocSymbol(modules, current, path) or
        (!std.mem.eql(u8, current, "std") and hasDocSymbol(modules, "std", path));
}

/// The module a qualifier names: the import bound to it, else a module's full path.
fn qualifiedModule(modules: []const DocModule, imports: []const ast.Import, qualifier: []const u8) ?[]const u8 {
    for (imports) |imp| {
        if (std.mem.eql(u8, imp.binds(), qualifier)) return imp.path;
    }
    return docModule(modules, qualifier);
}

fn checkCommentLinks(
    arena: Allocator,
    modules: []const DocModule,
    module: []const u8,
    file: File,
    symbol: []const u8,
    lines: []const []const u8,
    issues: *std.ArrayList(DocIssue),
) !void {
    for (lines) |line| {
        var i: usize = 0;
        while (i < line.len) {
            const open = std.mem.indexOfScalarPos(u8, line, i, '`') orelse break;
            i = tickRunEnd(line, open);
            const start = i;
            const width = start - open;
            while (std.mem.indexOfScalarPos(u8, line, i, '`')) |close| {
                i = tickRunEnd(line, close);
                if (i - close == width) break;
            } else break;
            const raw = line[start .. i - width];
            const target = docLinkTarget(raw) orelse continue;
            const path = SymbolPath.parse(target.text);
            if (target.qualified) {
                if (docModule(modules, target.text) != null) continue;
            } else if (!isRelativeDocLink(modules, path orelse continue)) continue;
            if (path == null or !resolvesDocLink(modules, module, file.tree.imports, path.?)) {
                try issues.append(arena, .{
                    .kind = .broken_link,
                    .module = module,
                    .src = file.src,
                    // Comment lines are slices of the source, after `//` and any leading space.
                    .offset = @intCast(@intFromPtr(line.ptr) - @intFromPtr(file.src.text.ptr) + start),
                    .symbol = symbol,
                    .link = raw,
                });
            }
        }
    }
}

fn tickRunEnd(line: []const u8, start: usize) usize {
    var end = start;
    while (end < line.len and line[end] == '`') end += 1;
    return end;
}

// Strip a call or record literal suffix and recognize qualified references even if their
// symbol path is misspelled. Ignore expressions, URLs, and C symbols.
fn docLinkTarget(raw: []const u8) ?struct { text: []const u8, qualified: bool } {
    var text = std.mem.trim(u8, raw, " \t\r");
    if (text.len == 0 or std.mem.indexOf(u8, text, "://") != null or std.mem.startsWith(u8, text, "c::")) return null;
    var qualified = false;
    var i: usize = 0;
    while (i < text.len) {
        switch (text[i]) {
            '<' => i = typeArgsEnd(text, i) orelse return null,
            '(', '{' => {
                const close: u8 = if (text[i] == '(') ')' else '}';
                if (text[text.len - 1] != close) return null;
                text = std.mem.trimEnd(u8, text[0..i], " \t");
                break;
            },
            ' ', '\t' => {
                const rest = std.mem.trimStart(u8, text[i..], " \t");
                if (rest.len == 0 or (rest[0] != '(' and rest[0] != '{')) return null;
                i = text.len - rest.len;
            },
            ':' => {
                if (std.mem.startsWith(u8, text[i..], "::")) {
                    if (i == 0 or std.mem.startsWith(u8, text[i..], ":::")) return null;
                    qualified = true;
                    i += 2;
                } else i += 1;
            },
            '-' => {
                if (!std.mem.startsWith(u8, text[i..], "->")) return null;
                i += 2;
            },
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '[', ']', '?' => i += 1,
            else => return null,
        }
    }
    if (text.len == 0 or text[0] == ':' or text[text.len - 1] == ':') return null;
    return .{ .text = text, .qualified = qualified };
}

fn isRelativeDocLink(modules: []const DocModule, path: SymbolPath) bool {
    if (!isIdent(path.member orelse return false)) return false;
    const name = path.name;
    if (arrayOwner(name) != null or std.mem.eql(u8, name, "?T") or builtinType(name) != null) return true;
    if (!isIdent(name)) return false;
    if (name.len > 1 and std.ascii.isUpper(name[0])) return true;
    // A lone uppercase letter is usually a type parameter; lowercase names are usually receivers.
    const head: SymbolPath = .{ .name = name };
    for (modules) |mod| {
        for (head.lookup(mod.entries)) |entry| if (entry.kind.isType()) return true;
        if (name.len == 1 and std.ascii.isUpper(name[0])) continue;
        if ((mod.std_only or std.mem.eql(u8, mod.path, "std")) and hasAttachments(mod.entries, name)) return true;
    }
    return false;
}

fn isIdent(text: []const u8) bool {
    if (text.len == 0) return false;
    if (!std.ascii.isAlphabetic(text[0]) and text[0] != '_') return false;
    for (text[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}

/// Concrete slice and array types link to the same members as their generic owners.
fn arrayOwner(lhs: []const u8) ?[]const u8 {
    var item = lhs;
    var owner: ?[]const u8 = null;
    while (std.mem.startsWith(u8, item, "[")) {
        const close = std.mem.indexOfScalar(u8, item, ']') orelse return null;
        const size = item[1..close];
        for (size) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return null;
        if (owner == null) owner = if (size.len == 0) "[]T" else "[N]T";
        item = item[close + 1 ..];
    }
    if (owner == null) return null;
    return if (isIdent(item) and (std.ascii.isUpper(item[0]) or builtinType(item) != null)) owner else null;
}

/// The standard interfaces and numeric constraints the compiler defines, which `kova doc`
/// finds in the guides (a section alias of each).
pub const compiler_std_interfaces = [_][]const u8{ "Equality", "Order", "Hash", "Cleanup", "Number", "Integer", "Float", "Signed" };

fn isCompilerStdSymbol(name: []const u8) bool {
    // `std`-only SIMD vector constraints named in `std::simd` docs.
    const vectors = [_][]const u8{ "Vector", "FloatVector", "SignedVector", "IntegerVector" };
    for (compiler_std_interfaces ++ vectors) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn isNumericTypeConst(lhs: []const u8, rhs: []const u8) bool {
    const ints = [_][]const u8{ "u8", "u16", "u32", "u64", "usize", "i8", "i16", "i32", "i64", "isize" };
    for (ints) |t| if (std.mem.eql(u8, lhs, t)) {
        return std.mem.eql(u8, rhs, "MIN") or std.mem.eql(u8, rhs, "MAX");
    };
    if (std.mem.eql(u8, lhs, "f32") or std.mem.eql(u8, lhs, "f64")) {
        return std.mem.eql(u8, rhs, "MAX") or std.mem.eql(u8, rhs, "INF") or
            std.mem.eql(u8, rhs, "NAN") or std.mem.eql(u8, rhs, "EPSILON");
    }
    return false;
}

test "checkDocs catches missing module docs, missing entry docs but fields', and broken qualified links" {
    const parser = @import("parser.zig");
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    const fs_text =
        \\// `std::fs`: files and paths.
        \\
        \\// Opens files for reading.
        \\pub struct FileReader {
        \\    // Public field with doc.
        \\    pub fd: i32,
        \\    pub undocumented_field: u8,
        \\}
        \\
        \\// Opens `path` and returns a `fs::FileReader`. See `fs::FileReader.open(p)` and `FileReader->open(p)`.
        \\// `n`, `xs[i]`, `x == 0`, `a + b`, `T.parse`, `io.within(d)`, `c::open(path)` and `fs::FileReader.fd + 1` are not links.
        \\// See also `example::Parcel<fn(std::fs::FileReader) bool>->get()` and `u32.MAX`.
        \\pub fn FileReader.open(path: String) FileReader {
        \\    return FileReader{ fd: 0, undocumented_field: 0 }
        \\}
        \\
        \\pub fn missing_doc() {}
        \\
        \\// Broken links: `fs::NoSuchType`, `std::fs::FileReader->no_such`, ``FileReader->nope``,
        \\// `[]T.nope`, `[]u8->nope`, `[N]T.nope`, `[4]u8.nope`, `u32.nope` and `FileReader<fn(T) T>.nope()`.
        \\// `std::fs::FileReader.fd.extra` and `std::[]unknown.sort()` are broken too.
        \\pub fn bad_links() {}
        \\
    ;
    const bare_text =
        \\// Doc on function only, no module doc.
        \\pub fn helper() {}
        \\
    ;
    const pkg_text =
        \\// Example package.
        \\
        \\// See `Parcel<T>.get()` for its contents.
        \\pub struct Parcel<T> {
        \\    item: T,
        \\}
        \\
        \\// Reads the item. `FileReader.open()` does not resolve without a module qualifier here.
        \\pub fn (box: Parcel<T>).get() T in box {
        \\    return box.item
        \\}
        \\
    ;
    var pkg_src = try diag.Source.init(a, "example/example.kova", pkg_text);
    pkg_src.module = "example";
    var fs_src = try diag.Source.init(a, "std/fs/fs.kova", fs_text);
    fs_src.module = "std::fs";
    fs_src.in_std = true;
    var bare_src = try diag.Source.init(a, "std/bare/bare.kova", bare_text);
    bare_src.module = "std::bare";
    bare_src.in_std = true;

    var diags: diag.List = .{ .arena = a };
    const fs_file: File = .{
        .src = &fs_src,
        .tree = try parser.parseStd(a, &fs_src, &diags),
        .lexed = try lexer.tokenize(a, fs_text),
    };
    const bare_file: File = .{
        .src = &bare_src,
        .tree = try parser.parseStd(a, &bare_src, &diags),
        .lexed = try lexer.tokenize(a, bare_text),
    };
    const pkg_lexed = try lexer.tokenize(a, pkg_text);
    const pkg_file: File = .{
        .src = &pkg_src,
        .tree = try parser.parseIn(a, &pkg_src, pkg_lexed.tokens, &diags, .empty),
        .lexed = pkg_lexed,
    };
    try std.testing.expectEqual(@as(usize, 0), diags.items.items.len);

    const fs_entries = try extract(a, &.{fs_file}, "std::fs");
    const bare_entries = try extract(a, &.{bare_file}, "std::bare");
    const mods = [_]DocModule{
        .{ .path = "std::fs", .overview = try moduleDoc(a, &.{fs_file}, "std::fs"), .files = &.{fs_file}, .entries = fs_entries },
        .{ .path = "std::bare", .overview = try moduleDoc(a, &.{bare_file}, "std::bare"), .files = &.{bare_file}, .entries = bare_entries },
        .{ .path = "example", .overview = try moduleDoc(a, &.{pkg_file}, "example"), .files = &.{pkg_file}, .entries = try extract(a, &.{pkg_file}, "example") },
    };
    const issues = try checkDocs(a, &mods);

    var missing_mod: usize = 0;
    var field_warned = false;
    var missing_fn = false;
    var broken_links: std.ArrayList([]const u8) = .empty;
    for (issues) |iss| {
        switch (iss.kind) {
            .missing_module_doc => {
                try std.testing.expectEqualStrings("std::bare", iss.module);
                missing_mod += 1;
            },
            .missing_doc => {
                if (std.mem.eql(u8, iss.symbol, "FileReader.undocumented_field")) field_warned = true;
                if (std.mem.eql(u8, iss.symbol, "missing_doc")) missing_fn = true;
            },
            .broken_link => try broken_links.append(a, iss.link),
        }
    }
    try std.testing.expectEqual(@as(usize, 1), missing_mod);
    try std.testing.expect(!field_warned);
    try std.testing.expect(missing_fn);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{
            "fs::NoSuchType",               "std::fs::FileReader->no_such", "FileReader->nope",
            "[]T.nope",                     "[]u8->nope",                   "[N]T.nope",
            "[4]u8.nope",                   "u32.nope",                     "FileReader<fn(T) T>.nope()",
            "std::fs::FileReader.fd.extra", "std::[]unknown.sort()",        "FileReader.open()",
        }),
        broken_links.items,
    );
}

test "leadingModuleDoc distinguishes module overviews from declaration comments" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();

    const blank_sep = try diag.Source.init(a, "a.kova", "// Module overview.\n// Second line.\n\npub fn f() {}\n");
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "Module overview.", "Second line." }), try leadingModuleDoc(a, &blank_sep));

    const import_sep = try diag.Source.init(a, "b.kova", "// Before import.\nimport std::fs\npub fn f() {}\n");
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"Before import."}), try leadingModuleDoc(a, &import_sep));

    const decl_doc = try diag.Source.init(a, "c.kova", "// Doc for f, not module.\npub fn f() {}\n");
    try std.testing.expectEqual(@as(usize, 0), (try leadingModuleDoc(a, &decl_doc)).len);

    const licence = try diag.Source.init(a, "d.kova", "// Copyright.\n//\n// Licence.\n\n// Overview.\n\n// Doc for f.\npub fn f() {}\n");
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"Overview."}), try leadingModuleDoc(a, &licence));

    const only = try diag.Source.init(a, "e.kova", "// Licence.\n\n// Overview.");
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"Overview."}), try leadingModuleDoc(a, &only));

    const header = try diag.Source.init(a, "f.kova", "// Copyright 2026 A.\n\nimport std\n");
    try std.testing.expectEqual(@as(usize, 0), (try leadingModuleDoc(a, &header)).len);
}
