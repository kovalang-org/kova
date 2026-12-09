//! Render a test invocation for replay in a POSIX shell.

const std = @import("std");
const Writer = std.Io.Writer;
const Sanitizer = @import("c_build.zig").Sanitizer;
const Target = @import("../target.zig").Target;
const host = @import("../host/target.zig");

// A different indent from captured test output makes runner records distinct.
pub const prefix = "    replay: ";

pub const Paths = struct {
    cwd: []const u8,
    dir: []const u8,
    env: *const std.process.Environ.Map,

    pub fn file(paths: Paths, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        if (std.mem.eql(u8, paths.dir, ".") or std.mem.eql(u8, paths.dir, paths.cwd)) return name;
        const within = try std.fs.path.join(arena, &.{ paths.dir, name });
        return std.fs.path.relativeAlloc(arena, paths.cwd, paths.env, paths.cwd, within);
    }
};

pub const Invocation = struct {
    exe: []const u8,
    paths: Paths,
    release: bool,
    sanitize: Sanitizer,
    /// What the tests were built for; the replay names it only when it isn't this machine's.
    target: Target,
};

/// `seed`: the one the replay passes as `--seed`; `show_seed` prints it on a line of its own
/// too, as for a simulated test, whose seed is otherwise derived from its name unseen.
pub fn write(arena: std.mem.Allocator, out: *Writer, invocation: Invocation, file: []const u8, name: []const u8, seed: ?u64, show_seed: bool) !void {
    const path = try invocation.paths.file(arena, file);
    const exe = invocation.exe;
    const command = Arg{ .text = exe, .quote = !std.mem.eql(u8, exe, "kova") and std.mem.indexOfScalar(u8, exe, '/') == null };
    if (show_seed) try out.print("      seed: {d}\n", .{seed.?});
    try out.print(prefix ++ "{f} test", .{command});
    if (invocation.release) try out.writeAll(" --release");
    switch (invocation.sanitize) {
        .none => {},
        .address => try out.writeAll(" --sanitize"),
        .thread => try out.writeAll(" --sanitize=thread"),
    }
    if (!invocation.target.eql(host.target)) try out.print(" --target={s}", .{invocation.target.name()});
    try out.print(" --name={f}", .{Arg{ .text = name, .quote = true }});
    if (seed) |n| try out.print(" --seed={d}", .{n});
    try out.print(" {s}{f}\n", .{ if (std.mem.startsWith(u8, path, "-")) "./" else "", Arg{ .text = path } });
}

pub const Arg = struct {
    text: []const u8,
    quote: bool = false,

    pub fn format(arg: Arg, out: *Writer) Writer.Error!void {
        const bare = for (arg.text) |b| {
            if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "-._/:=", b) == null) break false;
        } else arg.text.len != 0;
        if (bare and !arg.quote) return out.writeAll(arg.text);
        try out.writeByte('\'');
        var parts = std.mem.splitScalar(u8, arg.text, '\'');
        try out.writeAll(parts.next().?);
        while (parts.next()) |part| try out.print("'\\''{s}", .{part});
        try out.writeByte('\'');
    }
};
