//! Compile embedded std for one native development image form.
const std = @import("std");
const checker = @import("../checker.zig");
const units = @import("std_units.zig");
const host = @import("../host/target.zig");
const V = @import("../core/values.zig");
const plan = @import("../core/plan.zig");

pub fn write(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, err: *std.Io.Writer, args: []const [:0]const u8) !u8 {
    const bare = args.len == 3 and std.mem.eql(u8, args[2], "--bare");
    if (!bare and args.len != 2) return 2;
    const hosted = std.mem.eql(u8, args[0], "hosted");
    if (!hosted and !std.mem.eql(u8, args[0], "written")) return 2;
    const machine = (if (hosted) @import("../host/hosted.zig").native_target else @import("../native/machine.zig").Machine.written(host.target, host.writes(host.target))) orelse return error.UnsupportedTarget;
    var c: units.StdC = .{ .io = io, .env = env, .target = host.target, .bare = bare };
    var all: units.StdUnits = .{ .c = &c };
    var diags: @import("../diag.zig").List = .{ .arena = a };
    var demand: @import("../checker/std_demand.zig").Roots = .{};
    const module = try checker.check(a, try all.every(a, &diags), units.std_modules, &diags, .{ .purpose = .fast, .require_std = true, .emit = true, .export_facts = true, .std_roots = &demand }, "") orelse {
        for (diags.items.items) |d| try err.print("{s}:{d}: {s}\n", .{ d.file, d.line, d.message });
        return 1;
    };
    var layouts: V.Layouts = try .init(a, module.typeDecls());
    layouts.error_traces = true;
    const outer = V.Layouts.active;
    V.Layouts.active = &layouts;
    defer V.Layouts.active = outer;
    const p = try plan.standard(a, module, @import("../core/abi.zig").ofTarget(host.target).?, &demand, hosted);
    if (p.gaps.items.len != 0) {
        for (p.gaps.items) |gap| try err.print("{s}: {s}\n", .{ gap.entry, gap.reason });
        return 1;
    }
    var batch: ?@import("../core/fragment_cache.zig").TestBatch = null;
    const fragments = switch (try @import("../core/build.zig").fragments(a, &p, machine, &batch)) {
        .fragments => |fs| fs,
        else => return error.StdEmissionFailed,
    };
    const bytes = try @import("../std_pack.zig").encode(a, &p, fragments);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, args[1], .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
    return 0;
}
