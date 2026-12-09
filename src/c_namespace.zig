//! Private linkage names shared by native code and its C support files.
const std = @import("std");
const Writer = std.Io.Writer;
const object_symbols = @import("object_symbols.zig");

/// The input to the final C namespace. Checked names are logical names: changing
/// their C spelling must not change sort keys, traversal, or specialization IDs.
/// Apply aliases only to compiler-owned names. A side file still uses the names
/// declared in its C header and the original foreign linkage symbols.
pub const Namespace = struct {
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub const Reserved = struct {
        names: std.StringHashMapUnmanaged(void) = .empty,

        pub fn add(r: *Reserved, a: std.mem.Allocator, spelling: []const u8) !void {
            if (!std.mem.startsWith(u8, spelling, "kova_")) return;
            for (spelling) |c| if (!ident(c)) return;
            try r.names.put(a, spelling, {});
        }

        pub fn of(a: std.mem.Allocator, module: @import("checked.zig").Module) !Reserved {
            var r: Reserved = .{};
            for (module.functions) |f| if (f.exported) |x| {
                if (x.header) try r.add(a, f.name);
            };
            for (module.c_headers) |h| {
                const t = h.table;
                inline for (.{ t.functions, t.typedefs, t.constants, t.macros, t.globals }) |map| {
                    for (map.keys()) |n| try r.add(a, n);
                }
                for (t.functions.values()) |f| try r.add(a, f.symbol);
                for (t.symbols) |n| try r.add(a, n);
                // Tags live in a separate namespace, but also avoid them in a side TU.
                inline for (.{ t.records, t.enums }) |map| for (map.keys()) |n| {
                    if (std.mem.indexOfScalar(u8, n, ' ')) |i| try r.add(a, n[i + 1 ..]);
                };
            }
            return r;
        }

        /// Also reserve spellings seen by the real C compiler in a side TU.
        /// Its preprocessor can take branches Aro did not (and expand pasted
        /// names). Over-approximate: a private name in a literal or a macro
        /// replacement list can reserve a spelling without declaring it.
        pub fn addPreprocessed(r: *Reserved, a: std.mem.Allocator, text: []const u8) !void {
            try r.addWords(a, text);
            // GCC and Clang keep assembler strings as source literals in -E
            // output. A C declaration can spell a linker name with escapes or
            // adjacent literals, so reserve the decoded spelling as well.
            var label: std.ArrayList(u8) = .empty;
            defer label.deinit(a);
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, text, from, "asm")) |pos| {
                const start = if (pos >= 2 and std.mem.eql(u8, text[pos - 2 .. pos], "__")) pos - 2 else pos;
                from = pos + "asm".len;
                if (start > 0 and ident(text[start - 1])) continue;
                if (start != pos and std.mem.startsWith(u8, text[from..], "__")) from += 2;
                var rest = std.mem.trimStart(u8, text[from..], " \r\t\n");
                if (!std.mem.startsWith(u8, rest, "(")) continue;
                rest = std.mem.trimStart(u8, rest[1..], " \r\t\n");
                label.clearRetainingCapacity();
                while (std.mem.startsWith(u8, rest, "\"")) {
                    rest = rest[1..];
                    while (rest.len != 0 and rest[0] != '"') {
                        const c = rest[0];
                        rest = rest[1..];
                        try label.append(a, if (c == '\\') escape(&rest) else c);
                    }
                    if (rest.len == 0) break;
                    rest = std.mem.trimStart(u8, rest[1..], " \r\t\n");
                }
                // The assembler sees no bytes after a NUL in a C string.
                try r.addWords(a, std.mem.sliceTo(label.items, 0));
            }
        }

        fn escape(rest: *[]const u8) u8 {
            if (rest.*.len == 0) return ' ';
            const c = rest.*[0];
            rest.* = rest.*[1..];
            const base: u8 = switch (c) {
                'x' => 16,
                '0'...'7' => 8,
                // Other C escapes cannot contribute a byte to an identifier.
                else => return ' ',
            };
            var value = if (base == 8) c - '0' else 0;
            var count: usize = if (base == 8) 2 else rest.*.len;
            while (count > 0 and rest.*.len != 0) : (count -= 1) {
                const digit = std.fmt.charToDigit(rest.*[0], base) catch break;
                value = value *% base +% digit;
                rest.* = rest.*[1..];
            }
            return value;
        }

        fn addWords(r: *Reserved, a: std.mem.Allocator, text: []const u8) !void {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, text, from, "kova_")) |start| {
                from = start + "kova_".len;
                if (start > 0 and ident(text[start - 1])) continue;
                while (from < text.len and ident(text[from])) from += 1;
                const n = text[start..from];
                if (!r.names.contains(n)) try r.add(a, try a.dupe(u8, n));
            }
        }

        fn ident(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '_';
        }

        /// Separately compiled C shares the linker's namespace, not the C
        /// identifier namespace. Include weak symbols and undefined references:
        /// either could otherwise bind silently to a generated definition.
        /// `symbols` are an object's (`object_symbols.object`).
        pub fn addSymbols(r: *Reserved, a: std.mem.Allocator, symbols: []const object_symbols.Symbol) !void {
            for (symbols) |s| if (std.mem.startsWith(u8, s.name, "kova_") and !r.names.contains(s.name)) try r.add(a, try a.dupe(u8, s.name));
        }

        pub fn finish(r: Reserved, a: std.mem.Allocator) !Namespace {
            if (r.names.count() == 0) return .{};
            // `private_` is not a role or a prefix of any prelude or generated name.
            // Use the first framed prefix no foreign identifier or label starts with.
            // Appending the whole old name is injective, even if C or a public
            // export already uses one or more of the would-be escape spellings.
            var i: usize = 0;
            const prefix = while (true) : (i += 1) {
                const p = try std.fmt.allocPrint(a, "kova_private_{d}_", .{i});
                var it = r.names.keyIterator();
                while (it.next()) |n| {
                    if (std.mem.startsWith(u8, n.*, p)) break;
                } else break p;
            };
            var ns: Namespace = .{};
            var it = r.names.keyIterator();
            while (it.next()) |n| try ns.aliases.put(a, n.*, try std.mem.concat(a, u8, &.{ prefix, n.* }));
            return ns;
        }
    };

    pub fn private(ns: Namespace, spelling: []const u8) []const u8 {
        return ns.aliases.get(spelling) orelse spelling;
    }

    /// Keep the same spelling throughout a C support file, including names formed
    /// by the runtime's token-pasting macros. No user C is #included here. Raw
    /// linkage names in C strings never undergo macro expansion.
    pub fn prelude(ns: Namespace, a: std.mem.Allocator, text: []const u8) ![]const u8 {
        if (ns.aliases.count() == 0) return text;
        var b: Writer.Allocating = .init(a);
        const keys = try a.alloc([]const u8, ns.aliases.count());
        var it = ns.aliases.keyIterator();
        for (keys) |*k| k.* = it.next().?.*;
        std.mem.sort([]const u8, keys, {}, struct {
            fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.order(u8, lhs, rhs) == .lt;
            }
        }.less);
        for (keys) |k| try b.writer.print("#define {s} {s}\n", .{ k, ns.private(k) });
        // Some inline runtime calls are function-like macros in one build mode
        // and real definitions in another. Rename their macro declarations too.
        // The fiber switch is the prelude's only name written in raw assembly.
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (lines.index == null and line.len == 0) break;
            if (std.mem.startsWith(u8, line, "#define kova_")) {
                const rest = line["#define ".len..];
                const end = std.mem.indexOfAny(u8, rest, "( \t") orelse rest.len;
                try b.writer.print("#define {s}{s}\n", .{ ns.private(rest[0..end]), rest[end..] });
            } else if (std.mem.indexOf(u8, line, "kova_fiber_swap_raw") != null and std.mem.indexOfScalar(u8, line, '"') != null and ns.aliases.contains("kova_fiber_swap_raw")) {
                try b.writer.print("{s}\n", .{try std.mem.replaceOwned(u8, a, line, "kova_fiber_swap_raw", ns.private("kova_fiber_swap_raw"))});
            } else {
                try b.writer.writeAll(line);
                if (lines.index != null) try b.writer.writeByte('\n');
            }
        }
        return b.written();
    }
};

test "private escape avoids verbatim names independent of insertion order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{ "kova_fn_f", "kova_fiber_swap_raw", "kova_private_0_kova_fn_f" };
    var one: Namespace.Reserved = .{};
    var two: Namespace.Reserved = .{};
    for (names, 0..) |n, i| {
        try one.add(a, n);
        try two.add(a, names[names.len - 1 - i]);
    }
    const x = try one.finish(a);
    const y = try two.finish(a);
    try std.testing.expectEqualStrings("kova_private_1_kova_fn_f", x.private("kova_fn_f"));
    try std.testing.expectEqualStrings("kova_fn_g", x.private("kova_fn_g"));
    const pre = "#define kova_fn_f() 1\n        \"kova_fiber_swap_raw:\\n\"\n";
    try std.testing.expectEqualStrings(try x.prelude(a, pre), try y.prelude(a, pre));
    try std.testing.expect(std.mem.endsWith(u8, try x.prelude(a, pre), "#define kova_private_1_kova_fn_f() 1\n        \"kova_private_1_kova_fiber_swap_raw:\\n\"\n"));
}
