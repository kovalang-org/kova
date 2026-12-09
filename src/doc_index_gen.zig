//! Host build tool: extract the embedded topics and std API into a compact search index, and
//! index `std`'s source for a build that leaves its bodies unread (`std_index.zig`).

const std = @import("std");
const doc = @import("driver/doc.zig");
const std_index = @import("std_index.zig");
const carried_texts = @import("driver/std_units.zig").carried_texts;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const index = try doc.buildSearchIndex(arena);
    const file = try std.Io.Dir.cwd().createFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buf: [4096]u8 = undefined;
    var out = file.writerStreaming(init.io, &buf);
    try index.write(&out.interface);
    try out.interface.flush();
    const entries = try std_index.make(arena, &carried_texts);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = try std_index.encode(arena, &entries) });
}
