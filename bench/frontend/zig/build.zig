const std = @import("std");

pub fn build(b: *std.Build) void {
    const source = b.option(std.Build.LazyPath, "upstream-src", "Path to the pinned upstream src directory") orelse
        @panic("-Dupstream-src is required");
    // Zig's relative imports must stay in one module; stage the sources without changing upstream.
    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(source, "upstream", .{ .include_extensions = &.{".zig"} });
    const main = files.addCopyFile(b.path("main.zig"), "main.zig");
    b.installArtifact(b.addExecutable(.{
        .name = "zig-bench",
        .root_module = b.createModule(.{
            .root_source_file = main,
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
            .link_libc = true,
        }),
    }));
}
