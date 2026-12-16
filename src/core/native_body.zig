//! The native graph-to-fragment boundary, independent of discovery and linking.
const std = @import("std");
const G = @import("graph.zig");
const M = @import("../mir/mir.zig");
const emit = @import("../mir/emit.zig");
const arm = @import("../mir/emit_arm64.zig");
const B = @import("bindings.zig");
const image = @import("../image/image.zig");
const Pool = @import("constant.zig").Pool;
const Target = @import("../target.zig").Target;
const A = std.mem.Allocator;

pub const Gap = arm.Gap;
pub const Options = struct {
    target: Target,
    direct_code: bool,
    release: bool,
    schedule_float: bool,
    read_seed: bool,
};

pub fn fragment(a: A, g: *const G.Graph, name: image.Name, bindings: B.Set, pool: *Pool, opts: Options, rows: *M.Rows, gap: *Gap) !image.Fragment {
    const selected = try M.selectWithRows(g, .{
        .rules = switch (opts.target.arch) {
            .x86_64 => &@import("../mir/x86_64_env.zig").rules,
            .arm64 => if (opts.target.os == .macos) &@import("../mir/arm64_env.zig").apple_rules else &@import("../mir/arm64_env.zig").rules,
        },
        .direct_code = opts.direct_code,
        .mul_immediate = opts.release,
        .matcher = opts.release,
        .scalar_float = opts.release,
        .schedule_float = opts.schedule_float,
        .shifted_operands = opts.release,
        .block_layout = opts.release,
        .read_seed = opts.read_seed,
        .shapes = bindings.shapes,
    }, rows);
    defer rows.recycle(&selected);
    const mode: @import("../mir/allocate.zig").Mode = if (opts.release) .full else .fast;
    return switch (opts.target.arch) {
        .x86_64 => emit.fragment(a, &selected, name, bindings, pool, mode),
        .arm64 => arm.fragment(a, &selected, name, bindings, pool, mode, gap),
    };
}

pub fn visibility(a: A, f: image.Fragment, kind: B.Visibility) !image.Fragment {
    if (kind != .exported) return f;
    const symbols = try a.dupe(image.Symbol, f.symbols);
    const def = symbols[0].linkage.global;
    symbols[0].linkage = .{ .exported = def };
    var out = f;
    out.symbols = symbols;
    return out;
}
