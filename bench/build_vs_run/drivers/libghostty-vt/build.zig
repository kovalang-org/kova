// As example/zig-vt in ghostty: the module "ghostty-vt" with its default options (SIMD on).
const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    if (b.lazyDependency("ghostty", .{ .target = target, .optimize = optimize })) |dep| mod.addImport("ghostty-vt", dep.module("ghostty-vt"));
    b.installArtifact(b.addExecutable(.{ .name = "vt", .root_module = mod }));
}
