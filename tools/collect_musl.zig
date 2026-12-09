//! Materialize the pinned Zig toolchain's non-PIE musl link inputs. The seed
//! executable itself is neither run nor shipped (this also works cross-host).
//!
//! The cache directory must be the seed's own (build.zig passes one under Zig's
//! global cache), and the seed runs with `-j1`: Zig 0.17.1's compiler-rt and
//! zigc bytes (`__anon_N` numbering, section offsets) depend on its thread count
//! and, above one worker, on scheduling, while `-j` is not in their cache key.
//! A cache shared with other Zig invocations would hand us whichever build
//! filled the entry first.
const std = @import("std");
const static_archive = @import("static_archive.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 6) return error.ExpectedZigTargetLibCacheAndOutputPaths;
    const zig, const triple, const zig_lib, const cache, const out = args[1..6].*;
    const cwd = std.Io.Dir.cwd();
    const dir = try cwd.createDirPathOpen(io, out, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "seed.c", .data = "int main(void) { return 0; }\n" });
    const seed = try std.process.run(gpa, io, .{
        .cwd = .{ .dir = dir },
        .argv = &.{ zig, "build-exe", "-j1", "--zig-lib-dir", zig_lib, "--global-cache-dir", cache, "--cache-dir", ".zig-cache", "-target", triple, "-mcpu", "baseline", "-O", "ReleaseFast", "-static", "-flld", "-lc", "--verbose-link", "-femit-bin=seed", "seed.c" },
    });
    if (seed.term != .exited or seed.term.exited != 0) {
        std.debug.print("musl seed link failed:\n{s}", .{seed.stderr});
        return error.MuslSeedLinkFailed;
    }
    // Only read the actual link invocation, never scan the cache: other targets
    // or other builds may have identically named inputs there. Zig 0.17.1 uses
    // crt1.o alone for static non-PIE. Its musl port implements some libc
    // calls in zigc (e.g. close) and compiler-rt (e.g. memcpy).
    var lines = std.mem.tokenizeScalar(u8, seed.stderr, '\n');
    // A cold cache also prints the CRT's intermediate `ld.lld -r` link.
    // The executable link follows all of its inputs' builds.
    var last_link: ?[]const u8 = null;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "ld.lld ")) last_link = line;
    }
    const link = last_link orelse return error.MissingMuslLinkCommand;
    const prefix = try std.fs.path.join(gpa, &.{ cache, "o" ++ std.fs.path.sep_str });
    for ([_][]const u8{ "crt1.o", "libc.a", "libzigc.a", "libcompiler_rt.a" }) |file| {
        const path = findInput(link, prefix, file) orelse {
            std.debug.print("missing {s} in Zig musl seed link:\n{s}\n", .{ file, link });
            return error.MissingMuslLinkInput;
        };
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        const original = try cwd.readFileAlloc(io, path, alloc, .limited(64 * 1024 * 1024));
        const stripped = static_archive.strip(alloc, original) catch |err| {
            std.debug.print("cannot strip debug from {s}: {s}\n", .{ file, @errorName(err) });
            return err;
        };
        try dir.writeFile(io, .{ .sub_path = file, .data = stripped });
    }
    try dir.deleteFile(io, "seed.c");
    try dir.deleteFile(io, "seed");
    try dir.deleteTree(io, ".zig-cache");
}

fn findInput(link: []const u8, prefix: []const u8, name: []const u8) ?[]const u8 {
    // The cache prefix can contain spaces. Only the hash and basename after
    // that prefix are space-free (Zig's verbose line is not a shell command).
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, link, offset, prefix)) |start| {
        offset = start + prefix.len;
        const end = std.mem.indexOfScalarPos(u8, link, offset, ' ') orelse link.len;
        const candidate = std.mem.trimEnd(u8, link[start..end], "\r");
        if (std.mem.eql(u8, std.fs.path.basename(candidate), name)) return candidate;
    }
    return null;
}
