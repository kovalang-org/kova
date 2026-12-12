//! What an in-memory test's helper is sent: the fragments its entry reaches through the
//! named references the loader binds (`native/load.zig`), data relocations included, and
//! nothing else. A fragment is the unit, so what it holds beyond what the test calls rides along.
const std = @import("std");
const image = @import("../native/image.zig");
const symbols = @import("../native/symbols.zig");
const Allocator = std.mem.Allocator;

/// The references between a selection's fragments, computed once per run.
pub const Graph = struct {
    fragments: []const image.Fragment,
    /// `callees[starts[i]..starts[i + 1]]`: the other fragments whose definitions fragment
    /// `i`'s fixups name, each once.
    starts: []const u32,
    callees: []const u32,
    /// `runtime[runtime_starts[i]..runtime_starts[i + 1]]`: the runtime functions fragment
    /// `i`'s fixups name.
    runtime_starts: []const u32,
    runtime: []const [:0]const u8,
    /// Whether fragment `i` names a function of `std`'s C. Its library is a leaf of the walk, as
    /// the runtime is: the helper opens it only for a test whose fragments name it, and it has
    /// no initialiser to run on opening.
    std_c: []const bool,

    /// Null where reach can't be trusted, and a test is sent the whole image: a name defined
    /// twice, which the loader refuses in a whole image but not in a part holding one of
    /// them; or a name no fragment defines and no provider the helper binds (`external`)
    /// holds, which the loader refuses too.
    pub fn init(a: Allocator, fragments: []const image.Fragment) !?Graph {
        if (fragments.len >= std.math.maxInt(u32)) return null;
        var names: image.NameMap(u32) = .empty;
        defer names.deinit(a);
        for (fragments, 0..) |f, i| for (f.symbols) |symbol| {
            const name = switch (symbol.linkage) {
                .global, .exported => |d| d.name,
                .local, .imported => continue,
            };
            const gop = try names.getOrPut(a, name);
            if (gop.found_existing) return null;
            gop.value_ptr.* = @intCast(i);
        };
        const starts = try a.alloc(u32, fragments.len + 1);
        const runtime_starts = try a.alloc(u32, fragments.len + 1);
        var callees: std.ArrayList(u32) = .empty;
        var runtime: std.ArrayList([:0]const u8) = .empty;
        const std_c = try a.alloc(bool, fragments.len);
        @memset(std_c, false);
        // The fragment that last listed each callee, so each is listed once per caller.
        const listed_by = try a.alloc(u32, fragments.len);
        defer a.free(listed_by);
        @memset(listed_by, std.math.maxInt(u32));
        for (fragments, 0..) |f, i| {
            starts[i] = @intCast(callees.items.len);
            runtime_starts[i] = @intCast(runtime.items.len);
            for (f.fixups) |fixup| {
                const name = switch (f.symbols[fixup.symbol].linkage) {
                    .imported => |n| n,
                    else => continue,
                };
                if (names.get(name)) |callee| {
                    if (callee == i or listed_by[callee] == i) continue;
                    listed_by[callee] = @intCast(i);
                    try callees.append(a, callee);
                } else if (std.mem.eql(u8, name.scope, "runtime")) {
                    try runtime.append(a, name.spelling);
                } else if (std.mem.startsWith(u8, name.scope, symbols.std_c_prefix)) {
                    std_c[i] = true;
                } else if (!external(name)) return null;
            }
        }
        starts[fragments.len] = @intCast(callees.items.len);
        runtime_starts[fragments.len] = @intCast(runtime.items.len);
        return .{
            .fragments = fragments,
            .starts = starts,
            .callees = callees.items,
            .runtime_starts = runtime_starts,
            .runtime = runtime.items,
            .std_c = std_c,
        };
    }

    pub fn calleesOf(g: Graph, fragment: usize) []const u32 {
        return g.callees[g.starts[fragment]..g.starts[fragment + 1]];
    }

    pub fn runtimeOf(g: Graph, fragment: usize) []const [:0]const u8 {
        return g.runtime[g.runtime_starts[fragment]..g.runtime_starts[fragment + 1]];
    }
};

/// Whether the helper binds `name` outside the image when no fragment sent defines it
/// (`host/platform/runtime.zig`).
fn external(name: image.Name) bool {
    return std.mem.eql(u8, name.scope, "runtime") or std.mem.startsWith(u8, name.scope, symbols.std_c_prefix);
}

/// A name `part`'s fixups import that none of its fragments defines and no provider outside
/// the image holds: what a part that left out a fragment it reaches is refused at load for.
pub fn unsent(a: Allocator, part: image.Image) !?image.Name {
    var defined: image.NameMap(void) = .empty;
    defer defined.deinit(a);
    for (part.fragments) |f| for (f.symbols) |symbol| switch (symbol.linkage) {
        .global, .exported => |d| try defined.put(a, d.name, {}),
        .local, .imported => {},
    };
    for (part.fragments) |f| for (f.fixups) |fixup| switch (f.symbols[fixup.symbol].linkage) {
        .imported => |name| if (!defined.contains(name) and !external(name)) return name,
        else => {},
    };
    return null;
}

/// What one test's helper is sent: `image`, whose fragment `k` is the selection's fragment
/// `selection[k]`.
pub const Part = struct {
    image: image.Image,
    selection: []const u32,
};

/// Builds each test's image in buffers sized for the whole selection, once: the part it
/// returns is valid until its next call.
pub const Shipper = struct {
    graph: Graph,
    reached: []bool,
    order: []u32,
    shipped: []image.Fragment,

    pub fn init(a: Allocator, graph: Graph) !Shipper {
        const n = graph.fragments.len;
        const reached = try a.alloc(bool, n);
        @memset(reached, false);
        return .{ .graph = graph, .reached = reached, .order = try a.alloc(u32, n), .shipped = try a.alloc(image.Fragment, n) };
    }

    /// The entry first, then its reach in breadth-first fixup order. Sorting by selection
    /// index would change a test's image and pass key when another test first requests a
    /// shared recipe earlier. Closed: each name they import that the selection defines
    /// is defined among them, as `Graph` finds it by the loader's rule, so a helper that loads
    /// more than the part, other tests' parts too, binds the part's code to the part alone.
    pub fn imageOf(s: *Shipper, entry: image.Ref) Part {
        var n: usize = 1;
        s.order[0] = @intCast(entry.fragment);
        s.reached[entry.fragment] = true;
        var next: usize = 0;
        while (next < n) : (next += 1) for (s.graph.calleesOf(s.order[next])) |callee| {
            if (s.reached[callee]) continue;
            s.reached[callee] = true;
            s.order[n] = callee;
            n += 1;
        };
        const order = s.order[0..n];
        for (order, s.shipped[0..n]) |fragment, *shipped| {
            s.reached[fragment] = false;
            shipped.* = s.graph.fragments[fragment];
        }
        return .{ .image = .{ .fragments = s.shipped[0..n], .entry = .{ .fragment = 0, .symbol = entry.symbol } }, .selection = order };
    }
};

test "a test is sent what its entry reaches through code and data, in order, and a part missing a name doesn't load" {
    const a = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const machine = @import("../host/hosted.zig").native_target;
    // Each fixup fills a pointer in the fragment's data with the address it names.
    const kind: image.Kind = if (machine) |m| m.pointerFixup() else @fromBackingInt(0);
    const sections: []const image.Section = &.{
        .{ .permissions = .code, .bytes = &.{0xc3} },
        .{ .permissions = .writable, .alignment = .@"8", .zero_fill = 8 },
    };
    const at: image.Fixup = .{ .section = 1, .offset = 0, .symbol = 1, .kind = kind };
    const F = struct {
        fn name(spelling: [:0]const u8) image.Name {
            return .{ .scope = "unit test", .spelling = spelling };
        }
        fn define(spelling: [:0]const u8) image.Symbol {
            return .{ .linkage = .{ .global = .{ .name = name(spelling), .range = .{ .section = 0, .size = 1 } } } };
        }
        fn import(spelling: [:0]const u8) image.Symbol {
            return .{ .linkage = .{ .imported = name(spelling) } };
        }
    };
    // 0 and 1 are tests; 0 names 2, which names 3, which names the runtime; 1 names 4 twice.
    const fragments = [_]image.Fragment{
        .{ .sections = sections, .symbols = &.{ F.define("t0"), F.import("b") }, .fixups = &.{at} },
        .{ .sections = sections, .symbols = &.{ F.define("t1"), F.import("e"), F.import("e") }, .fixups = &.{ at, .{ .section = 1, .offset = 0, .symbol = 2, .kind = kind } } },
        .{ .sections = sections, .symbols = &.{ F.define("b"), F.import("d") }, .fixups = &.{at} },
        .{ .sections = sections, .symbols = &.{ F.define("d"), .{ .linkage = .{ .imported = .{ .scope = "runtime", .spelling = "kova_f" } } } }, .fixups = &.{at} },
        .{ .sections = sections, .symbols = &.{F.define("e")} },
    };
    const graph = (try Graph.init(arena, &fragments)).?;
    try std.testing.expectEqualSlices(u32, &.{4}, graph.calleesOf(1));
    try std.testing.expectEqualStrings("kova_f", graph.runtimeOf(3)[0]);
    var shipper: Shipper = try .init(arena, graph);
    const first = shipper.imageOf(.{ .fragment = 0, .symbol = 0 });
    try std.testing.expectEqual(3, first.image.fragments.len);
    try std.testing.expectEqual(fragments[2].symbols.ptr, first.image.fragments[1].symbols.ptr);
    try std.testing.expectEqual(image.Ref{ .fragment = 0, .symbol = 0 }, first.image.entry);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 3 }, first.selection);
    const second = shipper.imageOf(.{ .fragment = 1, .symbol = 0 });
    try std.testing.expectEqual(2, second.image.fragments.len);
    try std.testing.expectEqual(fragments[4].symbols.ptr, second.image.fragments[1].symbols.ptr);
    try std.testing.expectEqual(image.Ref{ .fragment = 0, .symbol = 0 }, second.image.entry);
    try std.testing.expectEqualSlices(u32, &.{ 1, 4 }, second.selection);

    try std.testing.expectEqual(null, std.mem.indexOfScalar(bool, graph.std_c, true));

    // A different discovery order in the selection gives the very same shipment.
    const reordered = (try Graph.init(arena, &.{ fragments[3], fragments[0], fragments[2] })).?;
    var other = try Shipper.init(arena, reordered);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 0 }, other.imageOf(.{ .fragment = 1, .symbol = 0 }).selection);

    // A function of `std`'s C is a leaf, as the runtime's are.
    const math: image.Fragment = .{ .sections = sections, .symbols = &.{ F.define("x"), .{ .linkage = .{ .imported = .{ .scope = "std-c:math", .spelling = "sin" } } } }, .fixups = &.{at} };
    const with_math = (try Graph.init(arena, &.{ math, fragments[4] })).?;
    try std.testing.expectEqualSlices(bool, &.{ true, false }, with_math.std_c);
    try std.testing.expectEqual(0, with_math.calleesOf(0).len);
    // A name defined twice, or one of a scope the helper doesn't bind: the whole image.
    try std.testing.expectEqual(null, try Graph.init(arena, &.{ fragments[4], fragments[4] }));
    const elsewhere: image.Fragment = .{ .sections = sections, .symbols = &.{ F.define("y"), .{ .linkage = .{ .imported = .{ .scope = "elsewhere", .spelling = "z" } } } }, .fixups = &.{at} };
    try std.testing.expectEqual(null, try Graph.init(arena, &.{elsewhere}));

    // What a test reaches loads; a part that leaves out a definition its fixups name is
    // refused, never run, and the name it left out is found.
    const part: image.Image = .{ .fragments = &.{ fragments[0], fragments[2] }, .entry = .{ .fragment = 0, .symbol = 0 } };
    try std.testing.expectEqualStrings("d", (try unsent(a, part)).?.spelling);
    try std.testing.expectEqual(null, try unsent(a, second.image));
    try std.testing.expectEqual(null, try unsent(a, .{ .fragments = &.{math}, .entry = .{ .fragment = 0, .symbol = 0 } }));
    const host = machine orelse return;
    const Mapping = struct {
        bytes: []align(std.heap.page_size_min) u8,
        pub fn pageSize() usize {
            return std.heap.page_size_min;
        }
        pub fn open(size: usize, _: usize, _: load.Regions) image.Error!@This() {
            return .{ .bytes = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), size) };
        }
        pub fn publish(_: @This(), _: load.Regions) image.Error!void {}
        pub fn close(m: @This()) void {
            std.heap.page_allocator.free(m.bytes);
        }
    };
    const Runtime = struct {
        fn lookup(_: ?*anyopaque, name: image.Name, _: image.Storage) image.Error!image.Binding {
            return if (std.mem.eql(u8, name.scope, "runtime")) .{ .ordinary = 0x1000 } else error.Unsupported;
        }
    };
    (try load.load(Mapping, a, second.image, .{ .lookup = Runtime.lookup }, host.relocator(), &.{})).close();
    try std.testing.expectError(error.Unsupported, load.load(Mapping, a, part, .{ .lookup = Runtime.lookup }, host.relocator(), &.{}));
}

const load = @import("../native/load.zig");
