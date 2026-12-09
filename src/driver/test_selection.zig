//! Discover test names without checking their bodies, and select the inputs of a partial test build.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const diag = @import("../diag.zig");
const lexer = @import("../lexer.zig");
const ast = @import("../ast.zig");
const parser = @import("../parser.zig");
const package = @import("../package.zig");
const package_io = @import("package_io.zig");
const target = @import("target.zig");
const test_replay = @import("test_replay.zig");
const isTest = @import("../target.zig").isTest;
const Nearest = @import("../checker/helpers.zig").Nearest;
const arena_backing = @import("../arena_backing.zig");
const io_failure = @import("../io_failure.zig");

pub const Selection = struct {
    name: ?[]const u8,
    scope: target.TestScope,
    total: usize = 0,
    count: usize = 0,
    roots: std.StringHashMapUnmanaged(void) = .empty,

    fn matches(s: Selection, name: []const u8) bool {
        return if (s.name) |wanted| eq(u8, wanted, name) else true;
    }

    /// Remove unselected test blocks before parsing them. Offsets still refer to the original
    /// source. A block whose end cannot be found safely is left for the parser to diagnose.
    pub fn project(s: Selection, arena: Allocator, src: *const diag.Source, tokens: []const lexer.Token) !?[]const lexer.Token {
        if (!isTest(src.name)) return null;
        const keeps_tests = s.scope.includes(src.name);
        var headers: Headers = .{ .tokens = tokens, .text = src.text };
        var kept: std.ArrayList(lexer.Token) = .empty;
        var from: usize = 0;
        while (try headers.next(arena)) |header| {
            if (keeps_tests and s.matches(header.name)) continue;
            const end = headers.blockEnd() orelse continue;
            try kept.appendSlice(arena, tokens[from..header.index]);
            from = end;
            headers.pos = end;
        }
        if (from == 0) return null;
        try kept.appendSlice(arena, tokens[from..]);
        return kept.items;
    }
};

/// Only bindings used by the projected source bring modules into its build. The normal
/// parse still sees every import for formatting; interpolation references count here too.
pub fn parseProjected(arena: Allocator, src: *const diag.Source, tokens: []const lexer.Token, diags: *diag.List, declared: parser.Habits) !ast.File {
    var parsed = try parser.parseIn(arena, src, tokens, diags, declared);
    var kept_names: usize = 0;
    const names = @constCast(parsed.qualified); // Owned by this parse.
    names: for (names) |q| {
        for (parsed.imports) |imp| if (q.at == imp.start) continue :names;
        names[kept_names] = q;
        kept_names += 1;
    }
    parsed.qualified = names[0..kept_names];
    var kept: usize = 0;
    for (parsed.imports) |imp| {
        // The qualified-name scan omits root std types and capability names.
        const used = eq(u8, imp.path, "std") or for (parsed.qualified) |q| {
            if (eq(u8, q.module, imp.binds()) or eq(u8, q.module, imp.path)) break true;
        } else false;
        if (!used) continue;
        parsed.imports[kept] = imp;
        kept += 1;
    }
    parsed.imports = parsed.imports[0..kept];
    return parsed;
}

/// Shared by the listing and compiler input projection. Braces in strings are inside a
/// single token; only a top-level `test` followed by a valid label names a test.
const Headers = struct {
    tokens: []const lexer.Token,
    text: []const u8,
    pos: usize = 0,
    depth: usize = 0,

    fn next(h: *Headers, arena: Allocator) !?struct { index: usize, name: []const u8 } {
        var mark: ?usize = null;
        while (h.pos < h.tokens.len) {
            const i = h.pos;
            h.pos += 1;
            switch (h.tokens[i].tag) {
                .newline => continue,
                .hash => if (h.depth == 0 and h.tokens[h.pos].tag == .ident) {
                    h.pos += 1;
                    if (h.tokens[h.pos].tag == .l_paren)
                        h.pos = h.afterPair(h.pos, .l_paren, .r_paren) orelse h.pos;
                    if (mark == null) mark = i;
                    continue;
                },
                .l_brace => h.depth += 1,
                .r_brace => h.depth -|= 1,
                .kw_test => {
                    const start = mark orelse i;
                    mark = null;
                    if (h.depth != 0 or h.tokens[i + 1].tag != .string) continue;
                    const label = h.tokens[i + 1];
                    const written = h.text[label.start..label.end];
                    const layout = switch (lexer.stringLayout(written)) {
                        .layout => |layout| layout,
                        .invalid => continue,
                    };
                    if (layout.indent == null and std.mem.indexOfScalar(u8, written, '\n') != null) continue;
                    h.pos += 1;
                    return .{ .index = start, .name = try lexer.stringLabel(arena, written, layout) };
                },
                else => {},
            }
            mark = null;
        }
        return null;
    }

    fn afterPair(h: Headers, at: usize, open: lexer.Tag, close: lexer.Tag) ?usize {
        var depth: usize = 1;
        for (h.tokens[at + 1 ..], at + 1..) |t, j| {
            if (t.tag == open) depth += 1;
            if (t.tag == close) {
                depth -= 1;
                if (depth == 0) return j + 1;
            }
        }
        return null;
    }

    fn blockEnd(h: Headers) ?usize {
        // Don't look for a brace past the header: it could belong to the next declaration.
        var pos = h.pos;
        if (h.tokens[pos].tag == .l_paren) pos = h.afterPair(pos, .l_paren, .r_paren) orelse return null;
        const word = h.tokens[pos];
        if (word.tag == .ident and eq(u8, h.text[word.start..word.end], "panics")) {
            pos += 1;
            if (h.tokens[pos].tag != .string) return null;
            pos += 1;
        }
        while (h.tokens[pos].tag == .newline) pos += 1;
        return if (h.tokens[pos].tag == .l_brace) h.afterPair(pos, .l_brace, .r_brace) else null;
    }
};

pub fn discover(arena: Allocator, io: Io, resolved: target.Target, out: *Io.Writer, err_out: *Io.Writer, input: []const u8, name: ?[]const u8, list: bool) !?Selection {
    const dir = try package_io.openPackage(io, resolved.dir);
    defer dir.close(io);
    var scratch: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer scratch.deinit();
    var diags: diag.List = .{ .arena = arena };
    var layout: package.Layout = .{};
    const files = try io_failure.at(.{ .read_package = resolved.dir }, switch (resolved.kind) {
        .standalone => |stem| package.standaloneFiles(arena, io, dir, stem),
        .package => readCatalog(arena, io, dir, resolved, &diags, &layout),
        .std_source => unreachable,
    });
    if (resolved.layout_scope) |scope| try layout.report(scope, &diags);
    if ((list or files.len == 0) and try reportErrors(err_out, &diags)) return null;
    var eligible: std.ArrayList(package.File) = .empty;
    for (files) |f| if (isTest(f.path) and resolved.test_scope.includes(f.path)) try eligible.append(arena, f);
    std.mem.sort(package.File, eligible.items, {}, struct {
        fn less(_: void, a: package.File, b: package.File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    var selection: Selection = .{ .name = name, .scope = resolved.test_scope };
    var nearest: Nearest = .{ .name = name orelse "" };
    for (eligible.items) |f| {
        const a = scratch.allocator();
        const text = try io_failure.at(.{ .read_source = f.path }, dir.readFileAlloc(io, f.read, a, .unlimited));
        const lexed = try lexer.tokenize(a, text);
        var headers: Headers = .{ .tokens = lexed.tokens, .text = text };
        // Package paths are snake_case; a standalone file may have an arbitrary basename.
        const ambiguous_path = list and (std.mem.indexOf(u8, f.path, ": ") != null or std.mem.indexOfAny(u8, f.path, "\r\n") != null);
        while (try headers.next(a)) |header| {
            const actual = header.name;
            selection.total += 1;
            if (!selection.matches(actual)) {
                const candidate = try arena.dupe(u8, actual);
                nearest.add(candidate, candidate);
                continue;
            }
            selection.count += 1;
            if (list) {
                if (ambiguous_path) {
                    try err_out.print("error: rename {f} to a lowercase snake_case file name before listing its tests\n", .{test_replay.Arg{ .text = f.path }});
                    return null;
                }
                try out.print("{s}: ", .{f.path});
                try listName(out, actual);
                try out.writeByte('\n');
            } else try selection.roots.put(arena, f.path, {});
        }
        _ = scratch.reset(.retain_capacity);
    }
    if (selection.count == 0 and (name != null or selection.scope != .all)) {
        if (try reportErrors(err_out, &diags)) return null;
        try err_out.print("error: no tests selected in `{s}`", .{input});
        if (name) |wanted| try err_out.print(" with name {f}", .{test_replay.Arg{ .text = wanted, .quote = true }});
        if (try nearest.fix(arena)) |fix| {
            try err_out.print("; {s}\n", .{fix});
        } else if (name != null and selection.total != 0) {
            try err_out.writeAll("; use `kova test --list` to see test names\n");
        } else try err_out.writeAll("; select a path with tests or use `kova test --list` at the package root\n");
        return null;
    }
    return selection;
}

fn readCatalog(arena: Allocator, io: Io, dir: Io.Dir, resolved: target.Target, diags: *diag.List, layout: *package.Layout) ![]const package.File {
    const local = try package.localFiles(arena, io, dir, resolved.dir, diags, resolved.programs, if (resolved.layout_scope != null) layout else null);
    return local.files.items;
}

fn reportErrors(out: *Io.Writer, diags: *diag.List) !bool {
    if (diags.items.items.len == 0) return false;
    diag.sort(diags.items.items);
    try diag.render(out, diags.items.items);
    return true;
}

/// Only line breaks in a name are escaped.
fn listName(out: *Io.Writer, bytes: []const u8) !void {
    for (bytes) |b| switch (b) {
        '\r' => try out.writeAll("\\r"),
        '\n' => try out.writeAll("\\n"),
        else => try out.writeByte(b),
    };
}
