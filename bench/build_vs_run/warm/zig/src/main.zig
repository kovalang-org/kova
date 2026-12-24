// Importing a C header also builds Zig's C translator, which md4x needs too, once per machine.
const std = @import("std");
const c = @cImport(@cInclude("unistd.h"));

pub fn main() void {
    std.debug.print("ready in {d}\n", .{c.getpid()});
}
