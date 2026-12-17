//! Selection/emission witnesses from actual post-Opt graphs, after late unroll.
const std = @import("std");
const seam = @import("../seam_wire.zig");
const wire = @import("opt/kernel_wire.zig");
const receipt = @import("graph_receipt.zig");
const G = @import("graph.zig");
const B = @import("bindings.zig");
const emit = @import("native_body.zig");
const image = @import("../image/image.zig");
const image_wire = @import("../image/wire.zig");
const Machine = @import("../native/machine.zig").Machine;
const Io = std.Io;
const A = std.mem.Allocator;
const magic = "KSM\x01";
pub const Tape = @import("mir_tape.zig");

const Request = struct {
    machine: Machine,
    key: []const u8,
    ordinal: u32,
    route: enum { hosted, system, written },
};
const Meta = struct {
    opts: emit.Options,
    name: image.Name,
    bindings: B.Set,
    visibility: B.Visibility,
    shape: G.Shape,
    trace: G.Trace,
    sanitize: G.Sanitizer,
    checks: bool,
    compact_copies: bool,
    access_lines: []const G.AccessLine,
};

pub fn start(sink: *seam.Sink, machine: Machine) Capture {
    const i = sink.backend;
    sink.backend += 1;
    return .{ .sink = sink.*, .index = i, .machine = machine };
}

pub const Capture = struct {
    sink: seam.Sink,
    index: usize,
    machine: Machine,
    next: u32 = 0,
    call_branch: bool = false,

    pub fn pick(c: *Capture, g: *const G.Graph) ?u32 {
        const i = c.next;
        c.next += 1;
        if (c.sink.all_mir) return i;
        // Keep large packages bounded: one entry witness and one real body
        // with a call and a branch, at their actual emission ordinals.
        const interesting = !c.call_branch and hasBranch(g) and hasCall(g);
        if (i != 0 and !interesting) return null;
        c.call_branch = c.call_branch or interesting;
        return i;
    }

    pub fn observe(c: Capture, i: u32, g: *const G.Graph, name: image.Name, bindings: B.Set, visibility: B.Visibility, opts: emit.Options, f: image.Fragment, trace: *Tape.Trace) void {
        c.record(i, g, name, bindings, visibility, opts, f, trace) catch |err| seam.failed(c.sink, "mir.failed", err);
    }

    /// Record all final fragments, including cache restores, late slots,
    /// witnesses and constants that do not cross the graph selector.
    pub fn fragments(c: Capture, ordered: []const image.Fragment, sanitizer: G.Sanitizer) void {
        c.writeImage(ordered, sanitizer) catch |err| seam.failed(c.sink, "fragments.failed", err);
    }

    fn writeImage(c: Capture, ordered: []const image.Fragment, sanitizer: G.Sanitizer) !void {
        try c.writeFragments(ordered);
        // A bounded capture must never stand in for a requested all-MIR capture.
        // Record only modes that actually took effect; leave default captures alone.
        const modes = if (c.sink.all_mir)
            (if (sanitizer == .address) "all-mir\nsanitize\n" else "all-mir\n")
        else if (sanitizer == .address) "sanitize\n" else return;
        var path: [Io.Dir.max_path_bytes]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "{s}/fragments-{d}.options", .{ c.sink.dir, c.index });
        try Io.Dir.cwd().writeFile(c.sink.io, .{ .sub_path = name, .data = modes, .flags = .{ .exclusive = true } });
    }

    fn writeFragments(c: Capture, ordered: []const image.Fragment) !void {
        var path: [Io.Dir.max_path_bytes]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "{s}/fragments-{d}.kfr", .{ c.sink.dir, c.index });
        const io = c.sink.io;
        var file = try Io.Dir.cwd().createFileAtomic(io, name, .{});
        defer file.deinit(io);
        var buf: [16384]u8 = undefined;
        var stream = file.file.writerStreaming(io, &buf);
        try stream.interface.writeAll("KFR\x01");
        try image_wire.putCount(&stream.interface, ordered.len);
        for (ordered) |f| try image_wire.writeFragment(&stream.interface, f);
        try stream.interface.flush();
        try file.link(io);
    }

    fn record(c: Capture, i: u32, g: *const G.Graph, name: image.Name, bindings: B.Set, visibility: B.Visibility, opts: emit.Options, f: image.Fragment, trace: *Tape.Trace) !void {
        var arena: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
        defer arena.deinit();
        const a = arena.allocator();
        if (trace.failed or trace.input.rows.items.len == 0) return error.IncompleteMIR;
        var key: Io.Writer.Allocating = .init(a);
        if (receipt.lane) |l| try l.writeBody(name, &key.writer) else try key.writer.print("{x}:{x}", .{ name.scope, name.spelling });
        var t: wire.Tape = .{ .a = a };
        try t.flat(Request{
            .machine = c.machine,
            .key = key.written(),
            .ordinal = i,
            .route = if (bindings.hosted) .hosted else if (bindings.pic) .system else .written,
        });
        try t.flat(Meta{
            .opts = opts,
            .name = name,
            .bindings = bindings,
            .visibility = visibility,
            .shape = g.shape,
            .trace = g.trace,
            .sanitize = g.sanitize,
            .checks = g.checks,
            .compact_copies = g.compact_copies,
            .access_lines = g.access_lines.items,
        });
        try wire.graph(&t, g, &.{});
        var contents: Io.Writer.Allocating = .init(a);
        try image_wire.writeFragment(&contents.writer, f);
        const path = try std.fmt.allocPrint(a, "{s}/mir-{d}-{d}.ksm", .{ c.sink.dir, c.index, i });
        const io = c.sink.io;
        var file = try Io.Dir.cwd().createFileAtomic(io, path, .{});
        defer file.deinit(io);
        var buf: [8192]u8 = undefined;
        var stream = file.file.writerStreaming(io, &buf);
        try trace.input.put(&.{Tape.end});
        try stream.interface.writeAll(magic);
        for ([_][]const u8{ t.bytes.items, trace.input.bytes(), trace.output.bytes(), contents.written() }) |blob|
            try image_wire.putBytes(&stream.interface, blob);
        try stream.interface.flush();
        try file.link(io);
    }
};

fn hasBranch(g: *const G.Graph) bool {
    for (g.blocks.items) |b| if (b.term != null and b.term.? == .branch) return true;
    return false;
}

fn hasCall(g: *const G.Graph) bool {
    for (g.insts.items) |i| if (i.op == .call or i.op == .call_indirect) return true;
    return false;
}

pub fn replay(a: A, io: Io, path: []const u8, report: *Io.Writer) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024 * 1024));
    var d: image_wire.Reader = .{ .rest = bytes };
    if (!std.mem.eql(u8, try d.take(magic.len), magic)) return error.BadFixture;
    var in: wire.Reader = .{ .bytes = try d.bytes() };
    const selected = try d.bytes();
    const allocation = try d.bytes();
    const want = try d.bytes();
    if (d.rest.len != 0) return error.BadFixture;
    const req = try in.flat(a, Request);
    const meta = try in.flat(a, Meta);
    var g = try in.graph(a);
    if (in.bytes.len != 0 or !meta.opts.target.eql(req.machine.target)) return error.BadFixture;
    g.shape = meta.shape;
    g.trace = meta.trace;
    g.sanitize = meta.sanitize;
    g.checks = meta.checks;
    g.compact_copies = meta.compact_copies;
    g.access_lines = .fromOwnedSlice(try a.dupe(G.AccessLine, meta.access_lines));
    var fault: @import("index.zig").Fault = .{};
    _ = try @import("index.zig").build(a, &g, &fault);
    var pool: @import("constant.zig").Pool = .{ .a = a, .pointer = req.machine.pointerFixup() };
    var rows: @import("../mir/mir.zig").Rows = .{};
    defer rows.deinit();
    var gap: emit.Gap = undefined;
    var trace: Tape.Trace = .{};
    defer trace.deinit();
    const outer = Tape.fixture;
    Tape.fixture = &trace;
    defer Tape.fixture = outer;
    const f = try emit.visibility(a, try emit.fragment(a, &g, meta.name, meta.bindings, &pool, meta.opts, &rows, &gap), meta.visibility);
    try trace.input.put(&.{Tape.end});
    if (trace.failed or !std.mem.eql(u8, selected, trace.input.bytes())) return error.SelectionMismatch;
    if (!std.mem.eql(u8, allocation, trace.output.bytes())) return error.AllocationMismatch;
    var out: Io.Writer.Allocating = .init(a);
    try image_wire.writeFragment(&out.writer, f);
    const got = out.written();
    if (!std.mem.eql(u8, want, got)) {
        var i: usize = 0;
        const n = @min(want.len, got.len);
        while (i < n and want[i] == got[i]) : (i += 1) {}
        try report.print("{s}::{s} fragment byte {d}: expected {x}, got {x}\n", .{ meta.name.scope, meta.name.spelling, i, want[i..@min(want.len, i + 16)], got[i..@min(got.len, i + 16)] });
        return error.FragmentMismatch;
    }
}
