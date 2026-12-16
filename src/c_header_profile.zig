//! Include discovery and target selection for C header reads.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Target = @import("target.zig").Target;
const host = @import("host/target.zig");

/// How the header is read for `target`: on the host, as its C compiler reads it, with the
/// host's include directories; for another Linux, with the C library headers of the bundle
/// its executables link, by musl's triple; for another OS, by its triple, with Aro's builtin
/// headers alone, as the machine has no system headers of it (a `c.h` that includes one is
/// then skipped by `kova check`, `driver/c_build.zig`'s `headerless`).
pub fn systemIncludes(arena: Allocator, io: Io, env: *const std.process.Environ.Map, target: Target) ![]const []const u8 {
    if (target.eql(host.target)) return host.cIncludes(arena, io, env, target);
    return if (target.os == .linux) linuxIncludes(arena, io, target.arch) else &.{};
}

/// The C headers installed beside the running `kova` for Linux on `arch`, musl's and Linux's
/// own, absolute: none where its path can't be known.
pub fn linuxIncludes(arena: Allocator, io: Io, arch: @import("target.zig").Arch) ![]const []const u8 {
    const exe = std.process.executablePathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return &.{},
    };
    const bin = std.fs.path.dirname(exe) orelse return &.{};
    const installed = @import("precompiled.zig").linuxIncludes(arch);
    const dirs = try arena.alloc([]const u8, installed.len);
    for (dirs, installed) |*dir, rel| dir.* = try std.fs.path.join(arena, &.{ bin, rel });
    return dirs;
}

/// Zig's (and Aro's) triple of `target`: on Linux GNU's C library for the host, musl's, which
/// its static executables link, for another; MinGW's on Windows, and macOS from the oldest Kova
/// supports (`target.macos_min`), whose availability macros `c.h` then sees.
pub fn triple(target: Target, native: bool) []const u8 {
    return switch (target.os) {
        inline else => |os| switch (target.arch) {
            inline else => |arch| switch (native) {
                inline else => |own| comptime arch.triple() ++ "-" ++ switch (os) {
                    .linux => if (own) "linux-gnu" else "linux-musl",
                    .macos => "macos." ++ @import("target.zig").macos_min ++ "-none",
                    .windows => "windows-gnu",
                },
            },
        },
    };
}
