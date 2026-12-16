//! Compiler view of a package's `c.h`. Fresh tables come through the C reader ABI.
const std = @import("std");
const arena_backing = @import("arena_backing.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Target = @import("target.zig").Target;
const host = @import("host/target.zig");
pub const numberText = @import("c_header_table.zig").numberText;
const wire = @import("c_header_wire.zig");
const abi = @import("cread_c");

pub const Table = @import("c_header_table.zig").Table;
pub const CType = @import("c_header_table.zig").CType;
pub const FnType = @import("c_header_table.zig").FnType;
pub const Function = @import("c_header_table.zig").Function;
pub const Typedef = @import("c_header_table.zig").Typedef;
pub const Record = @import("c_header_table.zig").Record;
pub const Constant = @import("c_header_table.zig").Constant;
pub const Value = @import("c_header_table.zig").Value;
pub const Macro = @import("c_header_table.zig").Macro;
pub const Global = @import("c_header_table.zig").Global;
pub const Enum = @import("c_header_table.zig").Enum;
pub const Where = @import("c_header_table.zig").Where;
pub const Error = @import("c_header_table.zig").Error;
pub const systemIncludes = @import("c_header_profile.zig").systemIncludes;
pub const linuxIncludes = @import("c_header_profile.zig").linuxIncludes;
pub const readCached = @import("c_header_cache.zig").read;

/// Owns the ABI buffer. Traced reads also carry the profile and any usable include observations.
pub const Encoded = struct {
    buffer: abi.kova_cread_buffer,

    pub fn deinit(e: *Encoded) void {
        abi.kova_cread_free(&e.buffer);
    }

    pub fn tableBytes(e: *const Encoded) []const u8 {
        return e.buffer.data[0..e.buffer.table_len];
    }

    pub fn receiptBytes(e: *const Encoded) []const u8 {
        return e.buffer.data[e.buffer.table_len..e.buffer.len];
    }
};

const Environment = struct { env: *const std.process.Environ.Map, includes: []const []const u8 };
const Mode = enum(u32) { table = abi.KOVA_CREAD_TABLE, traced = abi.KOVA_CREAD_TRACE, profile = abi.KOVA_CREAD_PROFILE };

pub fn inspect(a: Allocator, profile: Environment, target: Target, path: []const u8) !wire.Profile {
    var encoded = try readEncoded(a, profile, target, path, null, &.{}, .profile);
    defer encoded.deinit();
    const receipt = try wire.readReceipt(a, try a.dupe(u8, encoded.receiptBytes()));
    if (receipt.trace != null) return error.BadEntry;
    return receipt.profile;
}

pub fn read(arena: Allocator, io: Io, env: ?*const std.process.Environ.Map, target: Target, path: []const u8, text: ?[]const u8, names: []const []const u8) !Table {
    var scratch: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const profile: ?Environment = if (env) |e| .{ .env = e, .includes = try systemIncludes(a, io, e, target) } else null;
    var encoded = try readEncoded(a, profile, target, path, text, names, .table);
    defer encoded.deinit();
    return wire.readFreshTable(arena, wire.rootOf(path), encoded.tableBytes(), target);
}

pub fn readEncoded(a: Allocator, profile: ?Environment, target: Target, path: []const u8, text: ?[]const u8, names: []const []const u8, mode: Mode) !Encoded {
    const requested = try spans(a, names);
    defer a.free(requested);
    const includes = try spans(a, if (profile) |p| p.includes else &.{});
    defer a.free(includes);
    const environment: ?abi.kova_cread_env = if (profile) |p| .{
        .includes = includes.ptr,
        .includes_len = includes.len,
        .cpath = span(p.env.get("CPATH")),
        .c_include_path = span(p.env.get("C_INCLUDE_PATH")),
        .source_date_epoch = span(p.env.get("SOURCE_DATE_EPOCH")),
    } else null;
    var buffer: abi.kova_cread_buffer = undefined;
    switch (abi.kova_cread(&.{
        .abi_version = abi.KOVA_CREAD_ABI_VERSION,
        .mode = @backingInt(mode),
        .target = span(target.name()),
        .path = span(path),
        .text = span(text),
        .names = requested.ptr,
        .names_len = requested.len,
        .env = if (environment) |*e| e else null,
    }, &buffer)) {
        abi.KOVA_CREAD_OK => {
            errdefer abi.kova_cread_free(&buffer);
            if (buffer.data == null or buffer.len == 0 or buffer.table_len > buffer.len) return error.BadEntry;
            if ((buffer.table_len == 0) != (mode == .profile) or (buffer.table_len == buffer.len) != (mode == .table)) return error.BadEntry;
            return .{ .buffer = buffer };
        },
        abi.KOVA_CREAD_OUT_OF_MEMORY => return error.OutOfMemory,
        abi.KOVA_CREAD_NO_HEADER => return error.NoHeader,
        else => return error.CHeaderReadFailed,
    }
}

fn span(bytes: ?[]const u8) abi.kova_cread_span {
    return if (bytes) |s| .{ .data = s.ptr, .len = s.len } else .{ .data = null, .len = 0 };
}

fn spans(a: Allocator, items: []const []const u8) ![]const abi.kova_cread_span {
    const out = try a.alloc(abi.kova_cread_span, items.len);
    for (out, items) |*s, item| s.* = span(item);
    return out;
}

/// A package's `c.h` in a build: one for each package a file of which imports `c`.
pub const Header = struct {
    /// What the C names of its functions start with, after `kova_c_`: the package's name,
    /// empty with no manifest.
    prefix: []const u8,
    /// Its path, absolute, which the side file includes.
    path: []const u8,
    /// As messages name it: `c.h`, or a dependency's `json@1.2.0/c.h`.
    shown: []const u8,
    /// The dependency it is of; null for the package being built's.
    dep: ?Dep = null,
    /// Null when the package has none.
    table: ?Table,
    /// Each `c::` name the side file asserts, in the order first used. False for a
    /// name reached only by a named adapter in the side file: no program extern.
    used: std.StringArrayHashMapUnmanaged(bool) = .empty,
    /// Each field the program reaches through a `#define` of `c.h`, `st.st_mtime`: the side
    /// file asserts it through the macro's own name. The checker adds to it.
    macro_fields: std.ArrayListUnmanaged(MacroField) = .empty,
    /// Each `export fn`, by its index in the checker's signatures, passed where C takes a
    /// pointer to a function of `type`, once for each: the image defines its entry of
    /// that type (see `checker/c_callbacks.zig`). The checker adds to it.
    callbacks: std.ArrayListUnmanaged(@import("checked.zig").Callback) = .empty,
    pointer_calls: std.ArrayListUnmanaged(@import("checked.zig").PointerCall) = .empty,

    /// The header as read, for another check: none of what a check adds (`used`,
    /// `macro_fields`, `callbacks`, `pointer_calls`; a callback's index is of its own check's signatures), over
    /// the same `table`, which a check only reads.
    pub fn fresh(h: *const Header) Header {
        return .{ .prefix = h.prefix, .path = h.path, .shown = h.shown, .dep = h.dep, .table = h.table };
    }
};

/// A field reached through macro `name`, of record `holder` as C writes it, `struct stat`:
/// where C puts it, and its size.
pub const MacroField = struct { holder: []const u8, name: []const u8, offset: u64, size: u64, at: Where };

/// A dependency.
pub const Dep = *const @import("package.zig").Package;

/// The directory of a package's `c.h`, at `path`, and what messages write in its place:
/// nothing, or a dependency's `json@1.2.0/` (`shown` is how they name `c.h`).
pub fn shownDir(path: []const u8, shown: []const u8) struct { dir: []const u8, as: []const u8 } {
    return .{ .dir = std.fs.path.dirname(path).?, .as = shown[0 .. shown.len - "c.h".len] };
}

/// `file`, a path the C front end or the C compiler names, as messages name it: a file of
/// the package whose `c.h` is at `path` by its path from the package's directory, after a
/// dependency's `json@1.2.0/`; any other as it is.
pub fn shownFile(arena: std.mem.Allocator, path: []const u8, shown: []const u8, file: []const u8) ![]const u8 {
    const d = shownDir(path, shown);
    if (file.len <= d.dir.len or !std.mem.startsWith(u8, file, d.dir) or file[d.dir.len] != '/') return file;
    return std.mem.concat(arena, u8, &.{ d.as, file[d.dir.len + 1 ..] });
}

test shownFile {
    const a = std.testing.allocator;
    const own = try shownFile(a, "/p/c.h", "c.h", "/p/vendor/crc.h");
    defer a.free(own);
    try std.testing.expectEqualStrings("vendor/crc.h", own);
    const dep = try shownFile(a, "/cache/json/c.h", "json@1.2.0/c.h", "/cache/json/c.h");
    defer a.free(dep);
    try std.testing.expectEqualStrings("json@1.2.0/c.h", dep);
    try std.testing.expectEqualStrings("/usr/include/stdlib.h", try shownFile(a, "/p/c.h", "c.h", "/usr/include/stdlib.h"));
    try std.testing.expectEqualStrings("/pq/x.h", try shownFile(a, "/p/c.h", "c.h", "/pq/x.h"));
}

test "each target's C data model is the one Aro reads for its triple" {
    const gpa = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const text =
        \\typedef char plain;
        \\typedef long wide;
        \\typedef __INT64_TYPE__ sixty_four;
        \\typedef __SIZE_TYPE__ size;
        \\
    ;
    for (Target.all) |target| {
        const t = try read(arena, io, &env, target, "/nonexistent/kova-model/c.h", text, &.{});
        try std.testing.expectEqual(0, t.errors.len);
        const model = target.cDataModel();
        const rank = struct {
            fn of(wide: Target.DataModel.Wide) CType.Int.Rank {
                return if (wide == .long) .long else .long_long;
            }
        }.of;
        try std.testing.expectEqual(model.char_signed, t.typedefs.get("plain").?.type.int.signed);
        try std.testing.expectEqual(model.long_bits, t.typedefs.get("wide").?.type.int.bits);
        try std.testing.expectEqual(rank(model.int64), t.typedefs.get("sixty_four").?.type.int.rank);
        try std.testing.expectEqual(rank(model.size), t.typedefs.get("size").?.type.int.rank);
        try std.testing.expectEqual(CType.Int.abiRank(64, false, model), t.typedefs.get("sixty_four").?.type.int.rank);
    }
}

test "Darwin's max_align_t and asm labels are Apple Clang's" {
    const gpa = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const text =
        \\#include <stddef.h>
        \\#define MA_SIZE sizeof(max_align_t)
        \\#define MA_ALIGN _Alignof(max_align_t)
        \\int my_open(const char *) __asm__("_my_open$DARWIN_EXTSN");
        \\int my_plain(void);
        \\#define PASTE(a, b) a ## b
        \\#define my_opened (PASTE(my_, open))
        \\
    ;
    for ([_]struct { Target, i64, []const u8 }{
        .{ .x86_64_linux, 32, "_my_open$DARWIN_EXTSN" },
        .{ Target.parse("macos-arm64").?, 8, "my_open$DARWIN_EXTSN" },
    }) |c| {
        const t = try read(arena, io, &env, c[0], "/nonexistent/kova-darwin/c.h", text, &.{ "MA_SIZE", "MA_ALIGN", "my_opened" });
        try std.testing.expectEqual(0, t.errors.len);
        try std.testing.expectEqual(Value{ .int = c[1] }, t.constants.get("MA_SIZE").?.value);
        try std.testing.expectEqual(Value{ .int = if (c[1] == 8) 8 else 16 }, t.constants.get("MA_ALIGN").?.value);
        try std.testing.expectEqualStrings(c[2], t.functions.get("my_open").?.symbol);
        // A macro that expands to the function's name links its label too.
        try std.testing.expectEqualStrings(c[2], t.functions.get("my_opened").?.symbol);
        try std.testing.expectEqualStrings("my_plain", t.functions.get("my_plain").?.symbol);
    }
}

test "the table of a header written by hand" {
    const gpa = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.h", .data = @embedFile("c_header_test.h") });
    const path = try tmp.dir.realPathFileAlloc(io, "c.h", arena);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const names = [_][]const u8{ "MY_INT", "MY_NEG", "MY_HEX", "MY_ULL", "MY_SHIFT", "MY_CHAR", "MY_STR", "MY_CAT", "MY_FLOAT", "MY_DOUBLE", "MY_PTR", "MY_EMPTY", "MY_TYPE", "MY_ENUMREF", "MY_SIZEOF", "MY_CALL" };
    const raw = try read(arena, io, &env, host.target, path, null, &names);
    try std.testing.expectEqual(0, raw.errors.len);
    const dir = std.fs.path.dirname(path).?;
    const bytes = try wire.writeTable(arena, dir, &raw);
    const t = try wire.readTable(arena, dir, bytes, host.target);
    try std.testing.expectEqualSlices(u8, bytes, try wire.writeTable(arena, dir, &t));
    try std.testing.expectError(error.BadEntry, wire.readTable(arena, dir, bytes[0 .. bytes.len - 1], host.target));
    const wrong: Target = if (host.target.eql(.arm64_macos)) .x86_64_linux else .arm64_macos;
    try std.testing.expectError(error.BadEntry, wire.readTable(arena, dir, bytes, wrong));
    const wrong_version = try arena.dupe(u8, bytes);
    wrong_version[3] = 0;
    try std.testing.expectError(error.BadEntry, wire.readTable(arena, dir, wrong_version, host.target));
    const expect = std.testing.expect;
    const eq = std.testing.expectEqual;
    const eqs = std.testing.expectEqualStrings;
    for (t.errors) |e| std.debug.print("{s}:{d}:{d}: {s}\n", .{ e.file, e.line, e.col, e.message });
    try eq(0, t.errors.len);
    try eqs(path, t.files[0]);

    // Typedefs, through their chains.
    const id = t.typedefs.get("my_id").?;
    try eq(CType{ .int = .{ .bits = 32, .signed = false, .rank = .int } }, id.type);
    try eqs("my_u32", id.c_type);
    try expect(t.typedefs.get("size_t").?.type.int.size);
    // A function's type, one spelling for a typedef's, a parameter's and a function's own.
    const cmp = t.typedefs.get("my_cmp").?.type.pointer.to.function;
    try eqs("int (*)(const void *, const void *)", cmp.spelling);
    try eqs("int \x01(const void *a0, const void *a1)", cmp.declarator);
    try eqs(cmp.spelling, t.functions.get("my_sort").?.params[3].pointer.to.function.spelling);
    try eqs("my_cmp (*)(const my_cmp, int (*)(int), const char *const)", t.functions.get("my_pick").?.type.spelling);
    try eqs("int (*)(int)", t.functions.get("my_pick").?.params[1].pointer.to.function.spelling);
    try eq(CType{ .int = .{ .bits = 64, .signed = true, .rank = .long } }, t.typedefs.get("word").?.type);
    try eq(CType{ .int = .{ .bits = 8, .signed = false, .rank = .byte } }, t.typedefs.get("byte").?.type);

    // `const` on what a pointer points to, read through typedefs.
    try expect(t.functions.get("text_len").?.params[0].pointer.@"const");
    try expect(!t.functions.get("handle_peek").?.params[0].pointer.@"const");
    try expect(t.functions.get("handle_peek").?.params[0].pointer.to.* == .record);

    // Layouts.
    const node = t.records.get("struct node").?;
    try eq(64, node.size);
    try eq(16, node.alignment);
    for (node.fields) |f| {
        if (std.mem.eql(u8, f.name, "name")) try eq(32 * 8, f.offset_bits);
        if (std.mem.eql(u8, f.name, "blob")) try eq(48 * 8, f.offset_bits);
    }
    const flags = t.records.get("struct flags").?;
    try eq(16, flags.size);
    try eq(@as(?u32, 40), flags.fields[3].bits);
    try eq(64, flags.fields[3].offset_bits);
    try eq(16, t.records.get("struct vec").?.alignment);
    try eq(32, t.records.get("struct vec").?.size);
    // The natural alignment leaves out the record's own attribute alone: a member's
    // `_Alignas`, its record's attribute and its typedef's count; packed, it is 1.
    try eq(16, node.natural_alignment);
    for ([_]struct { []const u8, u64 }{ .{ "struct own16", 8 }, .{ "struct held16", 16 }, .{ "struct typed16", 16 }, .{ "struct packed16", 1 } }) |row| {
        const r = t.records.get(row[0]).?;
        try eq(16, r.size);
        try eq(16, r.alignment);
        try eq(row[1], r.natural_alignment);
    }
    try expect(t.records.get("union value").?.@"union");
    // A field's size and its type's alignment, `_Alignas` aside: `blob` is laid out past it.
    for (node.fields) |f| if (std.mem.eql(u8, f.name, "blob")) {
        try eq(3, f.size);
        try eq(1, f.alignment);
    };
    // Arrays, of arrays too; a typedef that names a struct with no name of its own.
    const grid = t.records.get("struct grid").?;
    try eq(4, grid.fields[0].type.array.len);
    try expect(grid.fields[0].type.array.item.int.char);
    try eq(2, grid.fields[1].type.array.len);
    try eq(3, grid.fields[1].type.array.item.array.len);
    try eq(12, grid.fields[1].size);
    try eq(2, grid.fields[1].alignment);
    try eqs("my_div_t", t.functions.get("my_div").?.result.record);
    try eq(8, t.records.get("my_div_t").?.size);
    // A record with no name of its own, by its holder's field: a member with no name, by
    // its index, which C reaches only through its holder; a field's type, as C writes it.
    try eqs("struct node.3", node.fields[3].type.record);
    try eq(null, t.records.get("struct node.3").?.c_type);
    try expect(t.records.get("struct node.3").?.@"union");
    try eqs("struct node.pos", node.fields[4].type.record);
    try eqs("__typeof__(((struct node *)0)->pos)", t.records.get("struct node.pos").?.c_type.?);
    try eqs("struct node", node.c_type.?);
    // Field macros: names joined by `.`, or one name.
    try eq(2, t.macros.get("node_x").?.path.len);
    try eqs("x", t.macros.get("node_x").?.path[1]);
    try eqs("name", t.macros.get("node_text").?.path[0]);
    try eq(0, t.macros.get("MY_INT").?.path.len);
    try eq(0, t.macros.get("MY_SHIFT").?.path.len);
    // Types with no row, as C writes them with no header's names; `long double`'s size is
    // the host's: 16 bytes on Linux, 8 on arm64 macOS, where it is `double`.
    const held = t.records.get("struct held").?;
    try eqs("long double", held.fields[0].plain.?);
    try eq(@as(u64, host.target.cDataModel().long_double.bytes()), held.fields[0].size);
    try eqs("__int128", held.fields[1].plain.?);
    try eqs("_Complex double", held.fields[2].plain.?);
    try eqs("float __attribute__((vector_size(16)))", held.fields[3].plain.?);
    try eqs("int32_t", held.fields[4].plain.?);

    // Constants.
    try eq(Value{ .int = 5 }, t.constants.get("GREEN").?.value);
    try eq(CType{ .int = .{ .bits = 32, .signed = true, .rank = .int } }, t.enums.get("enum color").?.type);
    try eq(Value{ .int = -3 }, t.constants.get("NEG").?.value);
    try eqs("int", t.constants.get("NEG").?.c_type);
    try eq(Value{ .int = 255 }, t.constants.get("SMALL_B").?.value);
    try eq(Value{ .int = 42 }, t.constants.get("MY_INT").?.value);
    try eq(Value{ .int = -7 }, t.constants.get("MY_NEG").?.value);
    try eq(Value{ .int = 0xFFFFFFFF }, t.constants.get("MY_HEX").?.value);
    try eqs("unsigned int", t.constants.get("MY_HEX").?.c_type);
    try eq(Value{ .int = std.math.maxInt(u64) }, t.constants.get("MY_ULL").?.value);
    try eq(Value{ .int = 4138 }, t.constants.get("MY_SHIFT").?.value);
    try eq(Value{ .int = 'x' }, t.constants.get("MY_CHAR").?.value);
    try eqs("hello\tworld\n", t.constants.get("MY_STR").?.value.string);
    try eqs("ab", t.constants.get("MY_CAT").?.value.string);
    try eq(Value{ .float = 1.5 }, t.constants.get("MY_FLOAT").?.value);
    try eq(Value{ .float = 6.02214076e23 }, t.constants.get("MY_DOUBLE").?.value);
    try eq(Value{ .int = 6 }, t.constants.get("MY_ENUMREF").?.value);
    try eq(Value{ .int = 64 }, t.constants.get("MY_SIZEOF").?.value);
    // Named, and no constant: each with why.
    try eqs("a pointer", t.macros.get("MY_PTR").?.why.?);
    try eqs("empty", t.macros.get("MY_EMPTY").?.why.?);
    try eqs("not an expression", t.macros.get("MY_TYPE").?.why.?);
    try eqs("not a constant", t.macros.get("MY_CALL").?.why.?);
    try eqs("int", t.macros.get("MY_CALL").?.c_type.?);
    try expect(!t.constants.contains("MY_PTR"));
    // Not named: not evaluated.
    try expect(!t.constants.contains("MY_UNNAMED"));
    try expect(t.macros.get("MY_FN").?.function_like);
    try eqs("x", t.macros.get("MY_FN").?.params[0]);

    // Functions.
    const add = t.functions.get("my_add").?;
    try eq(2, add.params.len);
    try eq(CType{ .int = .{ .bits = 32, .signed = true, .rank = .int } }, add.result);
    try eqs("int (*)(int, int)", add.c_type);
    try eqs("my_add", add.symbol);
    try expect(t.functions.get("my_printf").?.variadic);
    try expect(t.functions.get("my_twice").?.defined);
    try eqs("int \x01(int a0)", t.functions.get("my_twice").?.type.declarator);
    try eqs("my_cmp \x01(my_cmp a0, int (*a1)(int), const char *a2)", t.functions.get("my_pick").?.type.declarator);
    try eqs("int (*\x01(void))(int)", t.functions.get("my_picked").?.type.declarator);
    try expect(t.functions.get("my_late").?.defined);
    try eqs("struct grid \x01(struct grid a0, const struct node *a1, my_div_t a2)", t.functions.get("my_grid").?.type.declarator);
    try expect(!t.functions.get("my_add").?.defined);
    try eqs("`va_list`", t.functions.get("my_vprintf").?.params[1].unsupported);
    try eqs("my_stat_v2", t.functions.get("my_stat64").?.symbol);
    try eqs("`long double`", t.functions.get("my_ld").?.result.unsupported);
    try expect(t.functions.get("my_char").?.result.int.char);
    try eqs("int", t.globals.get("my_global").?.c_type);
    try eq(null, t.globals.get("my_global").?.fixed);
    try eqs("int", t.globals.get("my_read_only").?.c_type);
    try eqs("`const`", t.globals.get("my_read_only").?.fixed.?);
    try eqs("char **", t.globals.get("my_names").?.c_type);
    try eqs("an array", t.globals.get("my_names").?.fixed.?);
    try eqs("int (*)(int)", t.globals.get("my_hook").?.c_type);
    try eqs("my_global", t.globals.get("my_global").?.symbol.?);
    try eqs("my_errno_v2", t.globals.get("my_errno").?.symbol.?);
    try eq(null, t.globals.get("my_hidden").?.symbol);
    try eq(3, t.symbols.len);
    for (t.symbols, [_][]const u8{ "my_late", "my_counter", "my_shared" }) |s, want| try eqs(want, s);
}

test "an error in the header is the C front end's, at its line" {
    const gpa = std.testing.allocator;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "c.h", .data = "int ok(void);\nint broken(void)\n#include <nonexistent_kova_test.h>\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "c.h", arena);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const t = try read(arena, io, &env, host.target, path, null, &.{});
    try std.testing.expect(t.errors.len > 0);
    try std.testing.expectEqual(3, t.errors[0].line);
    try std.testing.expectEqualStrings(path, t.errors[0].file);
    try std.testing.expectEqualStrings("#include <nonexistent_kova_test.h>", t.errors[0].line_text);
    try std.testing.expectEqualStrings("nonexistent_kova_test.h", t.missingSystemHeader().?);
    try std.testing.expectEqualStrings("'nonexistent_kova_test.h' not found", t.errors[0].message);
}

test "concurrent C reader calls own independent buffers" {
    const Worker = struct {
        fn run(out: *anyerror!Encoded) void {
            out.* = readEncoded(std.testing.allocator, null, .x86_64_linux, "c.h", "typedef long first;", &.{}, .traced);
        }
    };
    var other: anyerror!Encoded = undefined;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&other});
    var here = readEncoded(std.testing.allocator, null, .arm64_macos, "c.h", "typedef short second;", &.{}, .table);
    thread.join();
    defer if (here) |*encoded| encoded.deinit() else |_| {};
    var first = try other;
    defer first.deinit();
    const second = try here;
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const t1 = try wire.readFreshTable(a, ".", first.tableBytes(), .x86_64_linux);
    const t2 = try wire.readFreshTable(a, ".", second.tableBytes(), .arm64_macos);
    try std.testing.expectEqualStrings("first", t1.typedefs.keys()[0]);
    try std.testing.expectEqualStrings("second", t2.typedefs.keys()[0]);
    const receipt = first.receiptBytes();
    const actual = try wire.readReceipt(a, receipt);
    try std.testing.expectEqualStrings("x86_64-linux-musl", actual.profile.triple);
    try std.testing.expect(actual.profile.cpu == null and actual.profile.includes.len == 0);
    try std.testing.expectEqual(0, actual.trace.?.observations.len);
    try std.testing.expectEqual(0, second.receiptBytes().len);
    try std.testing.expectError(error.BadEntry, wire.readReceipt(a, receipt[0 .. receipt.len - 1]));
    const wrong_version = try a.dupe(u8, receipt);
    wrong_version[3] = 0;
    try std.testing.expectError(error.BadEntry, wire.readReceipt(a, wrong_version));
}

test "deep pointer declarators round trip through the C reader" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const text = "typedef int " ++ @as([60]u8, @splat('*')) ++ "deep;";
    const t = try read(state.allocator(), std.testing.io, null, .x86_64_linux, "c.h", text, &.{});
    try std.testing.expectEqual(0, t.errors.len);
    var ty = t.typedefs.get("deep").?.type;
    for (0..60) |_| ty = ty.pointer.to.*;
    try std.testing.expectEqual(.int, std.meta.activeTag(ty));
}

test "C reader empties the buffer on failure and after free" {
    var request: abi.kova_cread_request = .{
        .abi_version = abi.KOVA_CREAD_ABI_VERSION,
        .mode = abi.KOVA_CREAD_TABLE,
        .target = span("linux-x86_64"),
        .path = span("/nonexistent/kova-cread/c.h"),
        .text = span("typedef int example;"),
        .names = null,
        .names_len = 0,
        .env = null,
    };
    var buffer: abi.kova_cread_buffer = undefined;
    defer abi.kova_cread_free(&buffer);
    try std.testing.expectEqual(abi.KOVA_CREAD_OK, abi.kova_cread(&request, &buffer));
    abi.kova_cread_free(&buffer);
    abi.kova_cread_free(&buffer);
    const empty: abi.kova_cread_buffer = .{ .data = null, .len = 0, .table_len = 0 };
    try std.testing.expectEqual(empty, buffer);
    request.text = span(null);
    try std.testing.expectEqual(abi.KOVA_CREAD_NO_HEADER, abi.kova_cread(&request, &buffer));
    try std.testing.expectEqual(empty, buffer);
    request.abi_version += 1;
    try std.testing.expectEqual(abi.KOVA_CREAD_INVALID_REQUEST, abi.kova_cread(&request, &buffer));
    try std.testing.expectEqual(empty, buffer);
}
