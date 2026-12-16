//! The written linker consumes neutral fragments and its actual runtime inputs.
const std = @import("std");
const wire = @import("fixture_rows.zig");
const image = @import("../image/image.zig");
const image_wire = @import("../image/wire.zig");
const static = @import("../native/static_link.zig");
const closure = @import("../native/static_closure.zig");
const input = @import("../native/static_input.zig");
const Machine = @import("../native/machine.zig").Machine;
const A = std.mem.Allocator;
const Io = std.Io;
/// The writer's options, the fragments and runtime objects (two image-wire runs), then the archives in input order.
pub const ksl = wire.Format("KSL\x01", struct { request: Request, runs: []const u8, archives: []const u8 });

const Request = struct {
    machine: Machine,
    identifier: []const u8,
    symbols: bool,
    reduce_archives: bool,
};

pub fn bound(sink: *wire.Sink, machine: Machine, fragments: []const image.Fragment, runtime: []const input.Object, archives: []const input.Archive, identifier: []const u8, symbols: bool) void {
    const index = sink.link;
    sink.link += 1;
    record(sink.*, "link", index, .{ .machine = machine, .identifier = identifier, .symbols = symbols, .reduce_archives = false }, fragments, runtime, archives) catch |err| wire.failed(sink.*, "link.failed", err);
}

pub fn archive(sink: *wire.Sink, bundle: static.Bundle, fragments: []const image.Fragment, identifier: []const u8, symbols: bool) void {
    record(sink.*, "archive", sink.link, .{ .machine = bundle.machine, .identifier = identifier, .symbols = symbols, .reduce_archives = true }, fragments, bundle.crt, bundle.archives) catch |err| wire.failed(sink.*, "archive.failed", err);
}

fn record(sink: wire.Sink, kind: []const u8, index: usize, req: Request, fragments: []const image.Fragment, runtime: []const input.Object, archives: []const input.Archive) !void {
    var arena: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e: wire.Encoder = .init(a, .{ .files = &.{} }, ksl.layout);
    const objects = try closure.encodeObjects(a, runtime);
    const lib_bytes = try a.alloc([]const u8, archives.len);
    for (archives, lib_bytes) |lib, *dst| dst.* = lib.bytes;
    try e.add(Request, &.{req});
    try e.add([]const u8, &.{ try fragmentRun(a, fragments), objects });
    try e.add([]const u8, lib_bytes);
    try e.save(sink, try std.fmt.allocPrint(a, "{s}-{d}.ksl", .{ kind, index }));
}

/// Fragments as one run: a count, then each in the image wire.
pub fn fragmentRun(a: A, fragments: []const image.Fragment) ![]const u8 {
    var written: Io.Writer.Allocating = .init(a);
    try image_wire.putCount(&written.writer, fragments.len);
    for (fragments) |f| try image_wire.writeFragment(&written.writer, f);
    return written.written();
}

pub fn readFragments(a: A, run: []const u8) ![]image.Fragment {
    var r: image_wire.Reader = .{ .rest = run };
    const count = try r.int(u32);
    const fragments = try r.records(a, image.Fragment, count, 12);
    for (fragments) |*f| f.* = try r.fragment(a);
    if (r.rest.len != 0) return error.BadFixture;
    return fragments;
}

pub fn replay(a: A, io: Io, path: []const u8, product: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, path, a, .limited(512 * 1024 * 1024));
    var d = try wire.Decoder.open(a, bytes, ksl.layout);
    const req = try d.one(Request);
    const runs = try d.read([]const u8);
    const libs = try d.read([]const u8);
    try d.end();
    if (runs.len != 2) return error.BadFixture;
    const fragments = try readFragments(a, runs[0]);
    var runtime: []const input.Object = try closure.decode(a, runs[1]);
    var archives: []const input.Archive = unpack: {
        const all = try a.alloc(input.Archive, libs.len);
        for (libs, all) |lib, *dst| dst.* = try @import("../native/ar.zig").open(a, lib);
        break :unpack all;
    };
    if (req.reduce_archives) {
        const bundle: static.Bundle = .{ .machine = req.machine, .crt = runtime, .archives = archives };
        const interface = try closure.Interface.of(a, req.machine, fragments);
        if (try closure.derive(a, &bundle, interface)) |reduced| {
            runtime = try closure.decode(a, reduced);
            archives = &.{};
        }
    }
    var program = try static.program(req.machine, fragments, runtime, archives);
    program.identifier = req.identifier;
    program.symbols = req.symbols;
    var file = try cwd.createFileAtomic(io, product, .{ .permissions = .executable_file });
    defer file.deinit(io);
    var buf: [16384]u8 = undefined;
    var stream = file.file.writerStreaming(io, &buf);
    if (try @import("../native/writer.zig").fileWriter(req.machine)(a, program, &stream.interface) != null) return error.LinkDeclined;
    try stream.interface.flush();
    try file.link(io);
}
