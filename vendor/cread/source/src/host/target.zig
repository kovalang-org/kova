//! The machine the reader runs on. The one file that reads Zig's `builtin` target.
const std = @import("std");
const builtin = @import("builtin");
const Target = @import("../target.zig").Target;

pub const target: Target = .{
    .arch = switch (builtin.cpu.arch) {
        .x86_64 => .x86_64,
        .aarch64 => .arm64,
        else => @compileError("kova runs on x86-64 and arm64 machines"),
    },
    .os = switch (builtin.os.tag) {
        .linux => .linux,
        .macos => .macos,
        .windows => .windows,
        else => @compileError("kova runs on Linux, macOS and Windows"),
    },
};

/// The machine's actual CPU and OS profile, as the C front end resolves `native`.
pub fn nativeTarget(io: std.Io) !std.Target {
    return std.zig.system.resolveTargetQuery(io, .{ .dynamic_linker = .init(null) });
}
