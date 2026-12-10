//! Linker names of runtime entries, written tests and foreign functions, outside the image.
const std = @import("std");
const image = @import("image.zig");

pub fn runtime(spelling: [:0]const u8) image.Name {
    return .{ .scope = "runtime", .spelling = spelling };
}

/// The word of the runtime's that holds the hash seed: the one piece of the runtime's data
/// generated code imports, as a program's bodies read it in place of calling the runtime.
pub const hash_seed = runtime("kova_hash_seed");

/// C-callable root of one test in a written test runner.
pub fn writtenTest(a: std.mem.Allocator, ordinal: usize) image.Error!image.Name {
    return runtime(try std.fmt.allocPrintSentinel(a, "kova_native_test_{d}", .{ordinal}, 0));
}

pub const foreign_scope = "foreign";

pub const std_c_prefix = "std-c:";

pub fn foreign(a: std.mem.Allocator, spelling: []const u8, std_module: ?[]const u8) std.mem.Allocator.Error!image.Name {
    return .{
        .scope = if (std_module) |m| try std.mem.concat(a, u8, &.{ std_c_prefix, m }) else foreign_scope,
        .spelling = try a.dupeSentinel(u8, spelling, 0),
    };
}

/// A private side bridge and a verbatim import can have the same logical
/// spelling before namespace reservation. Keep their binding keys distinct.
pub fn foreignBindingKey(a: std.mem.Allocator, spelling: []const u8, bridge: bool) std.mem.Allocator.Error![]const u8 {
    return if (bridge) std.mem.concat(a, u8, &.{ "bridge:", spelling }) else spelling;
}
