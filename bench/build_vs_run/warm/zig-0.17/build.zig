const std = @import("std");

pub fn build(b: *std.Build) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .link_libcpp = true,
    });
    mod.addCSourceFile(.{ .file = b.path("src/ready.cpp") });
    b.installArtifact(b.addExecutable(.{ .name = "ready", .root_module = mod }));
    // Zig builds compiler_rt again for each set of these options; libghostty-vt's generators have this one.
    const tool = b.createModule(.{
        .root_source_file = b.path("src/tool.zig"),
        .target = b.graph.host,
        .strip = false,
        .omit_frame_pointer = false,
        .unwind_tables = .sync,
    });
    b.installArtifact(b.addExecutable(.{ .name = "tool", .root_module = tool, .use_llvm = true }));
}
