//! Host build tool: specialize the static link to each installed runtime bundle.
const std = @import("std");
const index = @import("native/runtime_index.zig");
const Machine = @import("native/machine.zig").Machine;
const support = @import("precompiled.zig");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const target = @import("target.zig").Target.parse(args[2]).?;
    const machine = Machine.written(target, true).?;
    const mode = std.meta.stringToEnum(support.Runtime, args[3]).?;
    const backend = std.meta.stringToEnum(support.IoBackend, args[4]).?;
    var stamp: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&stamp, args[5]);
    const data = try index.make(a, init.io, args[1], machine, mode, backend, stamp);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[6], .data = data });
}
