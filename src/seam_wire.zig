//! Command-local destinations for compiler seam observations.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;

pub const Sink = struct {
    io: Io,
    a: A,
    dir: []const u8,
    front: usize = 0,
    core: usize = 0,
    link: usize = 0,
    backend: usize = 0,
    all_mir: bool = false,
    system: usize = 0,
    std_link: []const []const u8 = &.{},
};
pub fn failed(sink: Sink, stage: []const u8, err: anyerror) void {
    var dir = Io.Dir.cwd().openDir(sink.io, sink.dir, .{}) catch return;
    defer dir.close(sink.io);
    dir.writeFile(sink.io, .{ .sub_path = stage, .data = @errorName(err), .flags = .{ .exclusive = true } }) catch {};
}

pub const env_name = "KOVA_INTERNAL_SEAM_FIXTURES";
pub const all_mir_env_name = "KOVA_INTERNAL_SEAM_ALL_MIR";
pub var active: ?*Sink = null;
