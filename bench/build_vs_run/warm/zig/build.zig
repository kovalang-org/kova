const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "") orelse .ReleaseFast;
    b.installArtifact(b.addExecutable(.{ .name = "ready", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = optimize,
        .strip = optimize != .Debug,
        .link_libc = true,
        .single_threaded = true,
    }) }));
}
