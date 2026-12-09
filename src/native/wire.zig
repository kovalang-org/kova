//! Private, single-launch protocol between two invocations of the same kova.
//! No struct layouts, process addresses or resolved bindings cross exec.
//! Integers are little-endian, counts/indices/lengths are u32, section
//! offsets and zero-fill sizes are u64. Strings are length-prefixed; fields
//! used as C strings also carry a checked terminator. The target is the host
//! of this very executable, not a separate versioned ISA in the protocol.
const std = @import("std");
const image = @import("image.zig");
const support = @import("../precompiled.zig");
const RuntimeMode = support.Runtime;
const ExitStatus = @import("machine.zig").ExitStatus;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const magic = "KOVALA\x0a\x00";

pub const TestIo = union(enum) {
    none,
    real: [:0]const u8, // module directory
    simulated: struct { testdata: [:0]const u8 },
};
pub const Test = struct {
    note: ?[:0]const u8,
    /// The test's seed: its hashing's and, when simulated, its world's.
    seed: u64,
    capability: TestIo = .none,
    backend: support.IoBackend = .auto,
};

// Limit the input mapping and its expansion into decoded tables separately.
// The hosted publisher also bounds the mapped image (alignment and BSS can
// expand a tiny request into a large mapping).
pub const max_size = 64 * 1024 * 1024;
const max_tables = 256 * 1024 * 1024;

pub const Request = struct {
    image: image.Image,
    mode: RuntimeMode,
    /// The runtime's checking heap (`runtime/core/checked_heap.h`), on before any runtime code runs.
    checked_heap: bool = false,
    entry: union(enum) {
        /// `parent` and `guard` make the test's lifeline (`host/lifeline.zig`).
        test_case: struct { parent: u32, guard: i32 = -1, launch: Test },
        program: Program,
        tests: Tests,
    },
};

/// A run's tests, each a process forked from the helper that loaded the image once
/// (`host/platform/test_fork.zig`): `parent` and `guard` make the helper's lifeline; `roots`
/// are the tests' functions in the image; each of `sockets` is one worker's, over which it
/// asks for one test at a time (`ForkedTest`).
pub const Tests = struct {
    parent: u32,
    guard: i32 = -1,
    backend: support.IoBackend = .auto,
    roots: []const image.Ref,
    sockets: []const i32,
};

/// One test of a `Tests` helper: its root, an index into `Tests.roots`, and how it is
/// launched (its `backend` is the run's).
pub const ForkedTest = struct {
    root: u32,
    launch: Test,
};

pub const Program = struct {
    status: ExitStatus,
    argv: []const []const u8, // empty when main does not declare args
    backend: support.IoBackend = .auto,
};

pub fn putCount(w: *Writer, n: usize) !void {
    try w.writeInt(u32, std.math.cast(u32, n) orelse return error.NativeImageTooLarge, .little);
}

pub fn putBytes(w: *Writer, b: []const u8) !void {
    try putCount(w, b.len);
    try w.writeAll(b);
}

fn putName(w: *Writer, name: image.Name) !void {
    try putBytes(w, name.scope);
    try putBytes(w, name.spelling[0 .. name.spelling.len + 1]);
}

fn putRange(w: *Writer, r: image.Range) !void {
    try putCount(w, r.section);
    try w.writeInt(u64, r.offset, .little);
    try w.writeInt(u64, r.size, .little);
}

pub fn write(w: *Writer, req: Request) !void {
    try w.writeAll(magic);
    try w.writeByte(@backingInt(req.mode));
    try w.writeByte(@intFromBool(req.checked_heap));
    try w.writeByte(@backingInt(std.meta.activeTag(req.entry)));
    switch (req.entry) {
        .test_case => |t| {
            try w.writeInt(u32, t.parent, .little);
            try w.writeInt(i32, t.guard, .little);
            try putLaunch(w, t.launch);
        },
        .tests => |t| {
            try w.writeInt(u32, t.parent, .little);
            try w.writeInt(i32, t.guard, .little);
            try w.writeByte(@backingInt(t.backend));
            try putCount(w, t.roots.len);
            for (t.roots) |root| {
                try putCount(w, root.fragment);
                try putCount(w, root.symbol);
            }
            try putCount(w, t.sockets.len);
            for (t.sockets) |s| try w.writeInt(i32, s, .little);
        },
        .program => |p| {
            try w.writeByte(@backingInt(p.status));
            try w.writeByte(@backingInt(p.backend));
            try putCount(w, p.argv.len);
            for (p.argv) |arg| try putBytes(w, arg);
        },
    }
    try writeImage(w, req.image);
}

fn putLaunch(w: *Writer, test_case: Test) !void {
    try w.writeByte(@backingInt(std.meta.activeTag(test_case.capability)));
    switch (test_case.capability) {
        .none => {},
        .real => |cwd| try putBytes(w, cwd[0 .. cwd.len + 1]),
        .simulated => |sim| try putBytes(w, sim.testdata[0 .. sim.testdata.len + 1]),
    }
    try w.writeInt(u64, test_case.seed, .little);
    try w.writeByte(@backingInt(test_case.backend));
    const note = test_case.note orelse "";
    try putBytes(w, note[0 .. note.len + 1]);
}

fn readLaunch(r: *Reader) Invalid!Test {
    const capability: TestIo = switch (try r.tag(std.meta.Tag(TestIo))) {
        .none => .none,
        .real => .{ .real = try r.z() },
        .simulated => .{ .simulated = .{ .testdata = try r.z() } },
    };
    const seed = try r.int(u64);
    const backend = try r.tag(support.IoBackend);
    const note = try r.z();
    return .{ .note = if (note.len == 0) null else note, .seed = seed, .capability = capability, .backend = backend };
}

/// The longest `ForkedTest` message: its root, then its launch, two paths at most.
pub const max_forked_test = 4 + 1 + 2 * (4 + std.fs.max_path_bytes + 1) + 8 + 1;

pub fn writeForkedTest(w: *Writer, t: ForkedTest) !void {
    try w.writeInt(u32, t.root, .little);
    try putLaunch(w, t.launch);
}

/// A `ForkedTest` `writeForkedTest` wrote, its paths borrowed from `data`.
pub fn readForkedTest(data: []const u8) Invalid!ForkedTest {
    var r: Reader = .{ .rest = data };
    const root = try r.int(u32);
    const launch = try readLaunch(&r);
    if (r.rest.len != 0) return error.NativeWire;
    return .{ .root = root, .launch = launch };
}

/// Exact image bytes sent to the loader, without per-launch arguments such as
/// the PID or panic note path. Relocation takes place in the child.
pub fn writeImage(w: *Writer, input: image.Image) !void {
    try writeImageHead(w, input);
    for (input.fragments) |f| try writeFragment(w, f);
}

/// What `writeImage` writes before the fragments: the entry and how many fragments follow.
pub fn writeImageHead(w: *Writer, input: image.Image) !void {
    try putCount(w, input.entry.fragment);
    try putCount(w, input.entry.symbol);
    try putCount(w, input.fragments.len);
}

/// A fragment's sections, symbols and fixups; not `local_code` nor `inlined_digests`, which
/// only the compiler's own comparisons read.
pub fn writeFragment(w: *Writer, f: image.Fragment) !void {
    try putCount(w, f.sections.len);
    try putCount(w, f.symbols.len);
    try putCount(w, f.fixups.len);
    for (f.sections) |s| {
        try w.writeByte(@backingInt(s.permissions));
        try w.writeByte(@backingInt(s.storage));
        try w.writeByte(@intFromBool(s.pc_table));
        try w.writeByte(@backingInt(s.alignment));
        try w.writeInt(u64, s.zero_fill, .little);
        try putBytes(w, s.bytes);
    }
    for (f.symbols) |s| {
        try w.writeByte(@backingInt(s.storage));
        try w.writeByte(@backingInt(std.meta.activeTag(s.linkage)));
        switch (s.linkage) {
            .local => |r| try putRange(w, r),
            .global, .exported => |d| {
                try putName(w, d.name);
                try putRange(w, d.range);
            },
            .imported => |n| try putName(w, n),
        }
    }
    for (f.fixups) |r| {
        try putCount(w, r.section);
        try putCount(w, r.symbol);
        try w.writeInt(u64, r.offset, .little);
        try w.writeInt(u16, @backingInt(r.kind), .little);
        try w.writeInt(i64, r.addend, .little);
    }
}

pub const Invalid = error{NativeWire};
pub const Reader = struct {
    rest: []const u8,
    table_budget: usize = max_tables,

    pub fn take(r: *Reader, n: usize) Invalid![]const u8 {
        if (n > r.rest.len) return error.NativeWire;
        defer r.rest = r.rest[n..];
        return r.rest[0..n];
    }

    pub fn int(r: *Reader, comptime T: type) Invalid!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    pub fn size(r: *Reader) Invalid!usize {
        return std.math.cast(usize, try r.int(u64)) orelse error.NativeWire;
    }

    pub fn tag(r: *Reader, comptime T: type) Invalid!T {
        return std.enums.fromInt(T, try r.int(u8)) orelse error.NativeWire;
    }

    pub fn bytes(r: *Reader) Invalid![]const u8 {
        return r.take(try r.int(u32));
    }

    pub fn z(r: *Reader) Invalid![:0]const u8 {
        const b = try r.bytes();
        if (b.len == 0 or std.mem.indexOfScalar(u8, b, 0) != b.len - 1) return error.NativeWire;
        return b[0 .. b.len - 1 :0];
    }

    pub fn name(r: *Reader) Invalid!image.Name {
        return .{ .scope = try r.bytes(), .spelling = try r.z() };
    }

    pub fn range(r: *Reader) Invalid!image.Range {
        return .{ .section = try r.int(u32), .offset = try r.size(), .size = try r.size() };
    }

    pub fn records(r: *Reader, a: Allocator, comptime T: type, n: usize, min_size: usize) ![]T {
        if (n > r.rest.len / min_size or n > r.table_budget / @sizeOf(T)) return error.NativeWire;
        r.table_budget -= n * @sizeOf(T);
        return a.alloc(T, n);
    }

    /// A fragment `writeFragment` wrote; its tables in `a`, its bytes and names borrowed.
    pub fn fragment(r: *Reader, a: Allocator) (Allocator.Error || Invalid)!image.Fragment {
        const ns = try r.int(u32);
        const ny = try r.int(u32);
        const nf = try r.int(u32);
        const sections = try r.records(a, image.Section, ns, 16);
        for (sections) |*s| s.* = .{
            .permissions = try r.tag(image.Permissions),
            .storage = try r.tag(image.Storage),
            .pc_table = switch (try r.int(u8)) {
                0 => false,
                1 => true,
                else => return error.NativeWire,
            },
            .alignment = alignment: {
                const log = try r.int(u8);
                if (log >= @bitSizeOf(usize)) return error.NativeWire;
                break :alignment @fromBackingInt(@intCast(log));
            },
            .zero_fill = try r.size(),
            .bytes = try r.bytes(),
        };
        const symbols = try r.records(a, image.Symbol, ny, 11);
        for (symbols) |*s| s.* = .{
            .storage = try r.tag(image.Storage),
            .linkage = switch (try r.tag(std.meta.Tag(@FieldType(image.Symbol, "linkage")))) {
                .local => .{ .local = try r.range() },
                .global => .{ .global = .{ .name = try r.name(), .range = try r.range() } },
                .exported => .{ .exported = .{ .name = try r.name(), .range = try r.range() } },
                .imported => .{ .imported = try r.name() },
            },
        };
        const fixups = try r.records(a, image.Fixup, nf, 26);
        for (fixups) |*rel| rel.* = .{
            .section = try r.int(u32),
            .symbol = try r.int(u32),
            .offset = try r.size(),
            .kind = @fromBackingInt(try r.int(u16)),
            .addend = try r.int(i64),
        };
        return .{ .sections = sections, .symbols = symbols, .fixups = fixups };
    }
};

/// The caller owns an arena for decoded tables and keeps `data` alive through
/// relocation and execution (argv and the panic note still borrow it).
pub fn read(a: Allocator, data: []const u8) (Allocator.Error || Invalid)!Request {
    if (data.len > max_size) return error.NativeWire;
    var r: Reader = .{ .rest = data };
    if (!std.mem.eql(u8, try r.take(magic.len), magic)) return error.NativeWire;
    const mode = try r.tag(RuntimeMode);
    const checked_heap = switch (try r.int(u8)) {
        0 => false,
        1 => true,
        else => return error.NativeWire,
    };
    const Tag = std.meta.Tag(@FieldType(Request, "entry"));
    const entry: @FieldType(Request, "entry") = switch (try r.tag(Tag)) {
        .test_case => blk: {
            const parent = try r.int(u32);
            const guard = try r.int(i32);
            break :blk .{ .test_case = .{ .parent = parent, .guard = guard, .launch = try readLaunch(&r) } };
        },
        .tests => blk: {
            const parent = try r.int(u32);
            const guard = try r.int(i32);
            const backend = try r.tag(support.IoBackend);
            const roots = try r.records(a, image.Ref, try r.int(u32), 8);
            for (roots) |*root| root.* = .{ .fragment = try r.int(u32), .symbol = try r.int(u32) };
            const sockets = try r.records(a, i32, try r.int(u32), 4);
            for (sockets) |*s| s.* = try r.int(i32);
            break :blk .{ .tests = .{ .parent = parent, .guard = guard, .backend = backend, .roots = roots, .sockets = sockets } };
        },
        .program => blk: {
            const status = try r.tag(ExitStatus);
            const backend = try r.tag(support.IoBackend);
            const argv = try r.records(a, []const u8, try r.int(u32), 4);
            for (argv) |*arg| {
                arg.* = try r.bytes();
                if (std.mem.indexOfScalar(u8, arg.*, 0) != null) return error.NativeWire;
            }
            break :blk .{ .program = .{ .status = status, .argv = argv, .backend = backend } };
        },
    };
    const root: image.Ref = .{ .fragment = try r.int(u32), .symbol = try r.int(u32) };
    const fs = try r.records(a, image.Fragment, try r.int(u32), 12);
    for (fs) |*f| f.* = try r.fragment(a);
    if (r.rest.len != 0) return error.NativeWire;
    return .{ .image = .{ .entry = root, .fragments = fs }, .entry = entry, .mode = mode, .checked_heap = checked_heap };
}

test "wire round trip preserves linkage, TLS, signed addends and argv boundaries" {
    if (@bitSizeOf(usize) != 64) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n: image.Name = .{ .scope = "runtime", .spelling = "kova_caller" };
    const d: image.Symbol.Definition = .{ .name = n, .range = .{ .section = 0, .size = 7 } };
    const req: Request = .{
        .mode = .release,
        .checked_heap = true,
        .entry = .{ .program = .{ .status = .returned_u8, .argv = &.{ "package name", "", "one two" } } },
        .image = .{ .entry = .{ .fragment = 0, .symbol = 1 }, .fragments = &.{.{
            .sections = &.{.{ .permissions = .read_only, .alignment = .@"8", .bytes = "abc", .zero_fill = 4 }},
            .symbols = &.{
                .{ .linkage = .{ .local = d.range } },
                .{ .linkage = .{ .global = d } },
                .{ .linkage = .{ .exported = d } },
                .{ .storage = .thread_local, .linkage = .{ .imported = n } },
            },
            .fixups = &.{.{ .section = 0, .offset = 2, .symbol = 3, .kind = @fromBackingInt(39), .addend = -4 }},
        }} },
    };
    var out: Writer.Allocating = .init(a);
    try write(&out.writer, req);
    const got = try read(a, out.written());
    try std.testing.expectEqual(req.mode, got.mode);
    try std.testing.expectEqual(req.checked_heap, got.checked_heap);
    try std.testing.expectEqual(req.entry.program.status, got.entry.program.status);
    try std.testing.expectEqual(req.entry.program.argv.len, got.entry.program.argv.len);
    for (req.entry.program.argv, got.entry.program.argv) |want, actual| try std.testing.expectEqualStrings(want, actual);
    // Exact re-encoding checks every field, including sizes and symbol tags.
    var again: Writer.Allocating = .init(a);
    try write(&again.writer, got);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
    for (0..out.written().len) |cut| try std.testing.expectError(error.NativeWire, read(a, out.written()[0..cut]));
    try out.writer.writeByte(0);
    try std.testing.expectError(error.NativeWire, read(a, out.written()));
    out.written()[6] +%= 1;
    try std.testing.expectError(error.NativeWire, read(a, out.written()[0 .. out.written().len - 1]));
}

test "wire table budget is cumulative" {
    const a = std.testing.allocator;
    var r: Reader = .{ .rest = &.{ 0, 0, 0 }, .table_budget = 3 };
    const first = try r.records(a, u16, 1, 1);
    defer a.free(first);
    try std.testing.expectError(error.NativeWire, r.records(a, u16, 1, 1));
}

test "test requests carry the full unsigned seed, not process state" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t: Test = .{ .note = "/panic", .seed = std.math.maxInt(u64), .backend = .threads, .capability = .{ .simulated = .{ .testdata = "/pkg/src/testdata" } } };
    var out: Writer.Allocating = .init(a);
    try write(&out.writer, .{
        .mode = .dev,
        .image = .{ .entry = .{ .fragment = 0, .symbol = 0 }, .fragments = &.{} },
        .entry = .{ .test_case = .{ .parent = 42, .guard = 7, .launch = t } },
    });
    const got = try read(a, out.written());
    try std.testing.expectEqual(@as(u32, 42), got.entry.test_case.parent);
    try std.testing.expectEqual(@as(i32, 7), got.entry.test_case.guard);
    try std.testing.expectEqualDeep(t, got.entry.test_case.launch);
    // A malformed capability tag must not select a runtime entry ABI.
    out.written()[magic.len + 3 + @sizeOf(u32) + @sizeOf(i32)] = 0xff;
    try std.testing.expectError(error.NativeWire, read(a, out.written()));
}

test "a forked run's request and each test's round trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Writer.Allocating = .init(a);
    try write(&out.writer, .{
        .mode = .dev,
        .image = .{ .entry = .{ .fragment = 0, .symbol = 0 }, .fragments = &.{} },
        .entry = .{ .tests = .{ .parent = 9, .guard = -1, .backend = .threads, .roots = &.{ .{ .fragment = 1, .symbol = 2 }, .{ .fragment = 0, .symbol = 4 } }, .sockets = &.{ 5, 7 } } },
    });
    const got = try read(a, out.written());
    try std.testing.expectEqual(@as(u32, 9), got.entry.tests.parent);
    try std.testing.expectEqualSlices(image.Ref, &.{ .{ .fragment = 1, .symbol = 2 }, .{ .fragment = 0, .symbol = 4 } }, got.entry.tests.roots);
    try std.testing.expectEqual(support.IoBackend.threads, got.entry.tests.backend);
    try std.testing.expectEqualSlices(i32, &.{ 5, 7 }, got.entry.tests.sockets);
    const t: ForkedTest = .{ .root = 3, .launch = .{ .note = "/n", .seed = 77, .capability = .{ .real = "/pkg/src" } } };
    var one: Writer.Allocating = .init(a);
    try writeForkedTest(&one.writer, t);
    try std.testing.expect(one.written().len <= max_forked_test);
    try std.testing.expectEqualDeep(t, try readForkedTest(one.written()));
    for (0..one.written().len) |cut| try std.testing.expectError(error.NativeWire, readForkedTest(one.written()[0..cut]));
}
