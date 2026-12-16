//! Inbound C entries of Kova functions: an `export fn`, a header callback or a
//! function given an `export fn` type. The declaration says how C passes each
//! parameter; the entry converts its C lanes to the private formal and fails
//! on a NULL where the declaration names it, before calling the private body.
const std = @import("std");
const C = @import("../checked.zig");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");
const V = @import("values.zig");
const D = @import("descriptor.zig");
const Foreign = @import("foreign.zig");
const abi = @import("abi.zig");
const X = @import("../c_type_spelling.zig");

pub const Param = struct {
    convert: union(enum) {
        /// One lane; C's own integer signedness converts to the formal's.
        value: struct { c: G.Ty, private: G.Ty },
        /// A writable number, a raw pointer or a borrowed handle: the address as it is.
        address,
        /// `?Ptr<T>`: C's NULL is absence.
        nullable: F.ValueTypeId,
        /// A pointer and a count: a non-owning descriptor of the formal's type.
        run: F.ValueTypeId,
        /// A C record by value: the address of its bytes, wherever the
        /// convention put them (selection gives the entry that address).
        record,
        /// The address of a handle's heap value, of the formal's type, given
        /// up (`own`: moved out and its box freed) or a `?T` read into the
        /// formal's home; NULL is absence for an optional formal.
        handle: Handle,
    },
    /// The panic of a NULL C passes where the declaration takes a value; for a
    /// run, only a NULL with a nonzero count fails.
    null_fail: ?Fail = null,

    /// Its C lanes.
    pub fn lanes(p: Param) usize {
        return if (p.convert == .run) 2 else 1;
    }
};
pub const Fail = struct { site: G.Site, message: []const u8 };
pub const Handle = struct { formal: F.ValueTypeId, own: bool };

pub const Recipe = struct {
    /// The C operands of the declared parameters.
    operands: []const Foreign.Operand,
    params: []const Param,
    /// What C is given back: a handle result is the private result moved
    /// into a fresh heap box, NULL for an absent `?T`.
    result: C.Export.Ret = .value,
    /// The type of the `io` the function declares last, which the entry gives it: the
    /// real one, as `main`'s.
    io: ?F.ValueTypeId = null,
};

/// The conversions of `f`'s export declaration to its private formals, or
/// null where a kind or its type is not covered here.
pub fn recipe(a: std.mem.Allocator, types: V.Types, convention: abi.Convention, f: C.Function, private: G.Shape, result_home: bool) !?Recipe {
    const decl = f.exported orelse return null;
    const facts = f.body.facts orelse return null;
    const hidden = @intFromBool(result_home);
    const io = @intFromBool(decl.io);
    if (decl.params.len + hidden + io != private.params.len) return null;
    // A handle result, one of our objects, is boxed from its private result home.
    if (decl.ret != .value and !result_home) return null;
    const params = try a.alloc(Param, decl.params.len);
    var operands: std.ArrayList(Foreign.Operand) = .empty;
    for (decl.params, params, private.params[hidden..][0..decl.params.len], 0..) |p, *out, lane, i| {
        const formal = facts.binding(facts.formal(@intCast(i))).type;
        out.* = switch (p.kind) {
            .value => if (V.entryLane(types, formal)) |l| blk: {
                if (!std.meta.eql(l, lane)) return null;
                break :blk .{ .convert = .{ .value = .{ .c = l, .private = l } } };
            } else blk: {
                // The formal reads the record's bytes where they are.
                const record = V.layout(types, .{ .source = formal.source }) orelse return null;
                const l = V.layout(types, formal) orelse return null;
                if (record != .object or (l != .object and l != .address) or try Foreign.recordValue(a, types, convention, formal.source) == null) return null;
                break :blk .{ .convert = .record };
            },
            .pointer => .{ .convert = .address, .null_fail = try fail(a, types, f, p, i, .writable_value) },
            .raw => if (p.optional) switch (V.cPointer(types, formal) orelse return null) {
                .lane => .{ .convert = .address },
                .home => .{ .convert = .{ .nullable = formal } },
            } else .{ .convert = .address, .null_fail = try fail(a, types, f, p, i, .raw_address) },
            .handle => if (p.optional and (V.layout(types, formal) orelse return null) == .nullable_address)
                .{ .convert = .address }
            else if (p.optional or p.mode == .own)
                .{ .convert = .{ .handle = .{ .formal = formal, .own = p.mode == .own } }, .null_fail = if (p.optional) null else try fail(a, types, f, p, i, .handle) }
            else
                .{ .convert = .address, .null_fail = try fail(a, types, f, p, i, .handle) },
            .string, .slice, .mut_slice => blk: {
                const run = D.layout(types, formal) orelse return null;
                if (run.backing != .descriptor or (F.layout(types, formal) == .string and F.layout(types, formal).string != .non_owning)) return null;
                break :blk .{ .convert = .{ .run = formal }, .null_fail = try fail(a, types, f, p, i, .run) };
            },
        };
        if (out.convert == .handle and !(V.layout(types, formal) orelse return null).isHome()) return null;
        if (out.convert != .value and lane != .ptr) return null;
        try operands.append(a, switch (out.convert) {
            .value => |v| .{ .lane = v.c },
            .record => .{ .record = formal.source },
            else => .{ .lane = .ptr },
        });
        if (out.convert == .run) try operands.append(a, .{ .lane = G.word });
    }
    const real: ?F.ValueTypeId = if (decl.io) facts.binding(facts.formal(@intCast(decl.params.len))).type else null;
    if (real) |ty| if (V.layout(types, ty) == null) return null;
    return .{ .operands = operands.items, .params = params, .result = decl.ret, .io = real };
}

/// Use a C prototype's own integer lanes where only signedness differs, as
/// for a plain `char` callback parameter. Its records are the formals' own
/// types, which classified them.
pub fn adopt(r: Recipe, a: std.mem.Allocator, c: G.Shape) !?Recipe {
    const params = try a.dupe(Param, r.params);
    const operands = try a.dupe(Foreign.Operand, r.operands);
    var lane: usize = 0;
    var operand: usize = 0;
    var records: usize = 0;
    for (params) |*p| {
        if (p.convert == .record) {
            if (c.recordAt(lane) == null) return null;
            records += 1;
            operand += 1;
            lane += 1;
            continue;
        }
        const n: usize = if (p.convert == .run) 2 else 1;
        if (lane + n > c.params.len or c.recordAt(lane) != null) return null;
        if (p.convert == .value) {
            const own = sameWidth(c.params[lane], p.convert.value.private) orelse return null;
            p.convert.value.c = own;
            operands[operand] = .{ .lane = own };
        } else for (c.params[lane..][0..n], operands[operand..][0..n]) |x, y| if (!std.meta.eql(Foreign.Operand{ .lane = x }, y)) return null;
        operand += n;
        lane += n;
    }
    var declared_records: usize = 0;
    for (0..c.params.len) |i| declared_records += @intFromBool(c.recordAt(i) != null);
    if (lane != c.params.len or records != declared_records) return null;
    return .{ .operands = operands, .params = params, .result = r.result, .io = r.io };
}

/// `c` when it is `private` or an integer of its width.
pub fn sameWidth(c: G.Ty, private: G.Ty) ?G.Ty {
    if (std.meta.eql(c, private)) return c;
    if (c == .int and private == .int and c.int.bits == private.int.bits) return c;
    return null;
}

const What = enum { writable_value, raw_address, handle, run };

fn fail(a: std.mem.Allocator, types: V.Types, f: C.Function, p: C.Export.Param, i: usize, what: What) !Fail {
    const param = f.body.locals[i].name;
    const named = param.len != 0 and !std.mem.eql(u8, param, "_");
    const said = if (named) try std.fmt.allocPrint(a, "`{s}`", .{param}) else try std.fmt.allocPrint(a, "parameter {d}", .{i + 1});
    const t = f.body.locals[i].type;
    const message = switch (what) {
        .run => blk: {
            const kind = if (p.kind == .string) "String" else try std.fmt.allocPrint(a, "{s}[]{s}", .{ if (p.kind == .mut_slice) "mut " else "", X.typeName(types, p.item) });
            const len = if (named) try std.fmt.allocPrint(a, "a length `{s}_len`", .{param}) else "its length";
            break :blk try std.fmt.allocPrint(a, "NULL for {s} and {s} other than 0, where `{s}` takes a `{s}`", .{ said, len, f.name, kind });
        },
        else => blk: {
            const name = if (what == .raw_address) try X.rawTypeName(a, types, t) else X.typeName(types, t);
            const left: []const u8 = switch (what) {
                .writable_value => "a `mut ",
                .raw_address => if (std.mem.startsWith(u8, name, "export") or std.mem.startsWith(u8, name, "AnyPtr")) "an `" else "a `",
                .handle => switch (p.mode) {
                    .borrow => "a `",
                    .mut => "a `mut ",
                    .own => "an `own ",
                },
                .run => unreachable,
            };
            break :blk try std.fmt.allocPrint(a, "NULL for {s}, where `{s}` takes {s}{s}`", .{ said, f.name, left, name });
        },
    };
    return .{ .site = .{ .file = p.at.file, .line = p.at.line, .col = p.at.col }, .message = message };
}

/// Convert the entry's C lanes to the private arguments, failing where
/// `null_fail` says.
pub fn arguments(g: *G.Graph, types: V.Types, r: Recipe, out: []G.Value) !void {
    var lane: usize = 0;
    for (r.params, out) |p, *arg| {
        defer lane += p.lanes();
        const input: G.Value = @fromBackingInt(@intCast(lane));
        if (p.null_fail) |f| {
            const nil = try g.emit(.ptr, .pnull);
            const missing = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ input, nil } } });
            const bad = try g.block();
            const good = try g.block();
            if (p.convert == .run) {
                // An empty run may have no address.
                const counted = try g.block();
                g.end(.{ .branch = .{ .cond = missing, .yes = counted, .no = good } });
                g.begin(counted);
                const count: G.Value = @fromBackingInt(@intCast(lane + 1));
                const nonempty = try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ count, try g.emit(G.word, .{ .iconst = 0 }) } } });
                g.end(.{ .branch = .{ .cond = nonempty, .yes = bad, .no = good } });
            } else g.end(.{ .branch = .{ .cond = missing, .yes = bad, .no = good } });
            g.begin(bad);
            g.end(.{ .panic = .{ .site = f.site, .reason = .{ .message = f.message } } });
            g.begin(good);
        }
        arg.* = switch (p.convert) {
            .value => |v| if (std.meta.eql(v.c, v.private)) input else try g.emit(v.private, .{ .convert = input }),
            .address => input,
            .nullable => |ty| (try V.fromCPointer(g, types, ty, input)).object.address,
            .run => |ty| blk: {
                const run: D.Run = .{ .items = input, .count = @fromBackingInt(@intCast(lane + 1)), .layout = D.layout(types, ty).? };
                break :blk (try run.view(g, types, ty)).address;
            },
            .record => input,
            .handle => |h| try handleArgument(g, types, h, input),
        };
    }
}

/// The formal's value from a handle's heap box (`box`, NULL for an absent
/// optional): moved out and the box freed for `own`, else read in place.
fn handleArgument(g: *G.Graph, types: V.Types, h: Handle, box: G.Value) !G.Value {
    const shape = F.layout(types, h.formal);
    if (shape != .optional) {
        std.debug.assert(h.own);
        const value = try V.readStored(g, types, .{ .type = h.formal }, .{ .source = h.formal.source }, box);
        try V.free(g, box);
        return value.repr.object.address;
    }
    const payload = shape.optional.payload;
    const l = V.layout(types, h.formal).?;
    const home = try V.reserve(g, l);
    try V.zeroBytes(g, home, l.bytes());
    const yes = try g.block();
    const done = try g.block();
    const nil = try g.emit(.ptr, .pnull);
    g.end(.{ .branch = .{ .cond = try g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ box, nil } } }), .yes = yes, .no = done } });
    g.begin(yes);
    try V.install(g, types, payload, home, try V.readStored(g, types, .{ .type = payload }, .{ .source = payload.source }, box));
    if (shape.optional.niche == .none) try V.write(g, try V.itemAddress(g, home, V.layout(types, payload).?.bytes().size), try g.emit(.bool_, .{ .iconst = 1 }));
    if (h.own) try V.free(g, box);
    g.end(.{ .jump = .{ .to = done } });
    g.begin(done);
    return home;
}
