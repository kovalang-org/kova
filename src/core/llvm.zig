//! Print verified scalar core as LLVM IR. No target selection or optimization.
const std = @import("std");
const G = @import("graph.zig");
const image = @import("../native/image.zig");
const Bindings = @import("bindings.zig");
const runtime = @import("../native/symbols.zig").runtime;
const calls = @import("runtime.zig");
const abi = @import("abi.zig");
const Foreign = @import("foreign.zig");
const W = std.Io.Writer;
const A = std.mem.Allocator;
const Error = W.Error || A.Error;

pub const Link = struct { name: image.Name, visibility: Bindings.Visibility = .private };

pub const Module = struct {
    a: A,
    w: *W,
    labels: image.NameMap([]const u8) = .empty,
    links: std.StringHashMapUnmanaged(Link) = .empty,
    decls: std.StringArrayHashMapUnmanaged(Declaration) = .empty,
    data_count: usize = 0,
    static_count: usize = 0,

    const Declaration = struct { shape: G.Shape, never_returns: bool };

    fn label(m: *Module, name: image.Name) A.Error![]const u8 {
        const item = try m.labels.getOrPut(m.a, name);
        if (!item.found_existing) {
            const label_text = try std.fmt.allocPrint(m.a, "kova.{d}", .{m.labels.count()});
            item.value_ptr.* = label_text;
            try m.links.putNoClobber(m.a, label_text, .{ .name = name });
        }
        return item.value_ptr.*;
    }

    fn declare(m: *Module, name: image.Name, shape: G.Shape, builtin: bool, never_returns: bool) A.Error![]const u8 {
        const sym = if (builtin) name.spelling else try m.label(name);
        const item = try m.decls.getOrPut(m.a, sym);
        if (!item.found_existing) {
            item.value_ptr.* = .{ .shape = shape, .never_returns = never_returns };
            if (builtin) try m.links.putNoClobber(m.a, sym, .{ .name = name });
        } else std.debug.assert(@import("foreign.zig").sameLanes(item.value_ptr.shape, shape) and item.value_ptr.never_returns == never_returns);
        return sym;
    }

    pub fn body(m: *Module, g: *const G.Graph, name: image.Name, visibility: Bindings.Visibility, bindings: Bindings.Set) Error!void {
        const sym = try m.label(name);
        m.links.getPtr(sym).?.visibility = visibility;
        const w = m.w;
        try w.print("\n; {s} | {s}\ndefine {s}", .{ name.scope, name.spelling, if (visibility == .private) "internal " else "dso_local " });
        const plan: ?abi.Plan = if (g.shape.foreign) try cPlan(m.a, g.shape, &.{}) else null;
        try retType(w, g.shape, plan);
        try w.print(" @{s}(", .{sym});
        if (plan) |*c| {
            _ = try cParams(w, g.shape, c, .defined);
        } else for (g.types.items[0..g.shape.inputs()], 0..) |ty, i| {
            if (i != 0) try w.writeAll(", ");
            try paramType(w, ty);
            try w.print(" %v{d}", .{i});
        }
        // A body C calls realigns its stack: some C callers only guarantee a word.
        try w.writeAll(if (g.shape.foreign) ") \"stackrealign\" {\n" else ") {\n");
        var b: Body = .{ .m = m, .g = g, .bindings = bindings, .w = w, .data_start = m.data_count, .plan = plan };
        // Each parameter is a phi over the jumps to its block.
        const Incoming = struct { from: usize, args: []const G.Value };
        const incoming = try m.a.alloc(std.ArrayList(Incoming), g.blocks.items.len);
        @memset(incoming, .empty);
        for (g.blocks.items, 0..) |block, id| if (block.term) |term| if (term == .jump and term.jump.args.len != 0) {
            try incoming[n(term.jump.to)].append(m.a, .{ .from = id, .args = term.jump.args });
        };
        for (g.blocks.items, 0..) |block, id| {
            const term = block.term orelse continue;
            try w.print("b{d}:\n", .{id});
            for (0..block.params.len) |k| {
                const param = g.param(@fromBackingInt(@intCast(id)), k);
                try w.print("  %v{d} = phi {f} ", .{ n(param), llvmTy(g.ty(param)) });
                for (incoming[id].items, 0..) |edge, j| {
                    if (j != 0) try w.writeAll(", ");
                    try w.print("[ %v{d}, %b{d} ]", .{ n(edge.args[k]), edge.from });
                }
                try w.writeAll("\n");
            }
            if (id == 0) try b.prologue();
            for (g.insts.items[block.start..][0..block.count]) |inst| try b.instruction(inst);
            try b.terminator(term);
        }
        try w.writeAll("}\n");
        for (b.constants.items, b.data_start..) |bytes, id| {
            // Each address has its own identity, even for equal byte strings.
            try w.print("@.bytes.{d} = private constant [{d} x i8] c\"", .{ id, bytes.len + 1 });
            for (bytes) |byte| try w.print("\\{X:0>2}", .{byte});
            try w.writeAll("\\00\", align 1\n");
        }
        for (b.statics.items) |static| {
            try w.print("@.static.{d} = private constant <{{ ", .{static.id});
            try staticFields(w, static.data, static.texts, false);
            try w.writeAll(" }> <{ ");
            try staticFields(w, static.data, static.texts, true);
            try w.print(" }}>, align {d}\n", .{static.data.alignment});
        }
    }

    /// The packed struct type, or its value, of a static object: byte runs
    /// with a pointer field at each text slot.
    fn staticFields(w: *W, s: G.Static, texts: []const usize, values: bool) W.Error!void {
        var at: usize = 0;
        var first = true;
        for (0..s.texts.len + 1) |i| {
            const end = if (i < s.texts.len) s.texts[i].offset else s.bytes.len;
            if (end > at) {
                if (!first) try w.writeAll(", ");
                first = false;
                try w.print("[{d} x i8]", .{end - at});
                if (values) {
                    try w.writeAll(" c\"");
                    for (s.bytes[at..end]) |byte| try w.print("\\{X:0>2}", .{byte});
                    try w.writeAll("\"");
                }
            }
            if (i == s.texts.len) break;
            if (!first) try w.writeAll(", ");
            first = false;
            try w.writeAll("ptr");
            if (values) try w.print(" @.bytes.{d}", .{texts[i]});
            at = end + 8;
        }
    }

    pub fn witness(m: *Module, sym: image.Name, slots: []const ?image.Name) Error!void {
        try m.w.print("@{s} = internal constant [{d} x ptr] [", .{ try m.label(sym), slots.len });
        for (slots, 0..) |method, i| {
            if (i != 0) try m.w.writeAll(", ");
            if (method) |f| try m.w.print("ptr @{s}", .{try m.label(f)}) else try m.w.writeAll("ptr null");
        }
        try m.w.writeAll("], align 8\n");
    }

    pub fn finish(m: *const Module) Error!void {
        for (m.decls.keys(), m.decls.values()) |name, decl| {
            try m.w.writeAll("declare ");
            const plan: ?abi.Plan = if (decl.shape.foreign) try cPlan(m.a, decl.shape, &.{}) else null;
            try retType(m.w, decl.shape, plan);
            try m.w.print(" @{s}(", .{name});
            try paramTypes(m.w, decl.shape, plan);
            try m.w.print("){s}\n", .{if (decl.never_returns) " cold noreturn" else ""});
        }
        try m.w.writeAll("declare ptr @llvm.returnaddress(i32 immarg)\n" ++
            "declare float @llvm.sqrt.f32(float)\n" ++
            "declare double @llvm.sqrt.f64(double)\n" ++
            "declare i16 @llvm.bswap.i16(i16)\n" ++
            "declare i32 @llvm.bswap.i32(i32)\n" ++
            "declare i64 @llvm.bswap.i64(i64)\n" ++
            "declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1 immarg)\n" ++
            "declare void @llvm.memset.p0.i64(ptr, i8, i64, i1 immarg)\n");
        for ([_]u8{ 8, 16, 32, 64 }) |width| {
            for ([_][]const u8{ "sadd", "uadd", "ssub", "usub", "smul", "umul" }) |op| {
                try m.w.print("declare {{ i{d}, i1 }} @llvm.{s}.with.overflow.i{d}(i{d}, i{d})\n", .{ width, op, width, width, width });
            }
            for ([_][]const u8{ "fshl", "fshr" }) |op| {
                try m.w.print("declare i{d} @llvm.{s}.i{d}(i{d}, i{d}, i{d})\n", .{ width, op, width, width, width, width });
            }
        }
    }
};

fn bulkLibcallShape(callee: G.Runtime) G.Shape {
    var shape = calls.shape(callee);
    shape.result = .ptr; // C returns the destination; core discards it.
    return shape;
}

fn llvmTy(t: G.Ty) Type {
    return .{ .ty = t };
}

const Type = struct {
    ty: G.Ty,

    pub fn format(t: Type, w: *W) W.Error!void {
        switch (t.ty) {
            .ptr => try w.writeAll("ptr"),
            .f32 => try w.writeAll("float"),
            .f64 => try w.writeAll("double"),
            .bool_ => try w.writeAll("i1"),
            .int => |i| try w.print("i{d}", .{i.bits}),
        }
    }
};

/// Every lane narrower than 32 bits is extended as C's ABI does, private entries'
/// too: the runtime calls some (a task's run callback) as C functions.
fn extension(ty: G.Ty) []const u8 {
    return switch (ty) {
        .ptr, .f32, .f64 => "",
        .bool_ => "zeroext",
        .int => |i| if (i.bits >= 32) "" else if (i.signed) "signext" else "zeroext",
    };
}

/// The oracle's C convention: x86-64's System V, the only target it runs on. A
/// C prototype's plan, its declared parameters then a variadic call's `extras`.
fn cPlan(a: A, shape: G.Shape, extras: []const G.Ty) A.Error!abi.Plan {
    const params = try a.alloc(abi.Value, shape.params.len + extras.len);
    for (params, 0..) |*p, i| p.* = shape.recordAt(i) orelse Foreign.scalarValue(if (i < shape.params.len) shape.params[i] else extras[i - shape.params.len]);
    const sig: abi.Signature = .{
        .params = params,
        .result = shape.recordResult() orelse if (shape.result) |r| Foreign.scalarValue(r) else null,
        .named = if (shape.variadic) @intCast(shape.params.len) else null,
    };
    return abi.sysv.place(a, sig) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported, error.Disputed => unreachable,
    };
}

/// The scalar a record's part travels as: a word, a float of its size, or x87's `long double`.
fn partType(part: abi.Part) []const u8 {
    return switch (part.loc.reg) {
        .gpr => "i64",
        .fpr => if (part.size <= 4) "float" else "double",
        .x87 => "x86_fp80",
    };
}

/// The LLVM aggregate whose members take a record result's registers.
const RecordType = struct {
    parts: []const abi.Part,

    pub fn format(t: RecordType, w: *W) W.Error!void {
        if (t.parts.len == 1) return w.writeAll(partType(t.parts[0]));
        try w.print("{{ {s}, {s} }}", .{ partType(t.parts[0]), partType(t.parts[1]) });
    }
};

/// A record result's parts in registers, from the plan.
fn recordParts(shape: G.Shape, plan: ?abi.Plan) ?[]const abi.Part {
    if (shape.recordResult() == null) return null;
    return if (plan.?.ret == .direct) plan.?.ret.direct else null;
}

/// A private result of several lanes as a first-class struct.
const LanesType = struct {
    shape: G.Shape,

    pub fn format(t: LanesType, w: *W) W.Error!void {
        try w.print("{{ {f}", .{llvmTy(t.shape.result.?)});
        for (t.shape.results) |ty| try w.print(", {f}", .{llvmTy(ty)});
        try w.writeAll(" }");
    }
};

fn retType(w: *W, shape: G.Shape, plan: ?abi.Plan) W.Error!void {
    if (recordParts(shape, plan)) |r| return w.print("{f}", .{RecordType{ .parts = r }});
    if (shape.results.len != 0) return w.print("{f}", .{LanesType{ .shape = shape }});
    if (plan != null and plan.?.ret == .indirect) return w.writeAll("ptr");
    const ty = shape.result orelse return w.writeAll("void");
    const ext = extension(ty);
    if (ext.len != 0) try w.print("{s} ", .{ext});
    try w.print("{f}", .{llvmTy(ty)});
}

fn paramTypes(w: *W, shape: G.Shape, plan: ?abi.Plan) W.Error!void {
    const none = if (plan) |*c| try cParams(w, shape, c, .types) else none: {
        for (shape.params, 0..) |ty, i| {
            if (i != 0) try w.writeAll(", ");
            try paramType(w, ty);
        }
        break :none shape.params.len == 0;
    };
    if (shape.variadic) try w.writeAll(if (none) "..." else ", ...");
}

/// A C prototype's declared parameters as the plan passes them: a result's address
/// first, a scalar as its lane, a record's parts in registers each as its scalar, and
/// a record on the stack as a `byval` copy of its home. `defined`: with the names a
/// definition gives them (`%vI` for an input, `%cI.K` for a part `prologue` stores).
/// Whether it wrote none.
fn cParams(w: *W, shape: G.Shape, plan: *const abi.Plan, how: enum { types, defined }) W.Error!bool {
    var first = true;
    if (plan.ret == .indirect) {
        try w.writeAll(if (how == .defined) "ptr %dest" else "ptr");
        first = false;
    }
    for (plan.args[0..shape.params.len], shape.params, 0..) |arg, ty, i| {
        const record = shape.recordAt(i) orelse {
            if (!first) try w.writeAll(", ");
            first = false;
            try paramType(w, ty);
            if (how == .defined) try w.print(" %v{d}", .{i});
            continue;
        };
        for (arg.direct, 0..) |part, k| {
            if (!first) try w.writeAll(", ");
            first = false;
            switch (part.loc) {
                .reg => {
                    try w.writeAll(partType(part));
                    if (how == .defined) try w.print(" %c{d}.{d}", .{ i, k });
                },
                .stack => {
                    try w.print("ptr byval([{d} x i8]) align {d}", .{ record.size, @max(8, record.alignment) });
                    if (how == .defined) try w.print(" %v{d}", .{i});
                },
            }
        }
    }
    return first;
}

fn paramType(w: *W, ty: G.Ty) W.Error!void {
    try w.print("{f}", .{llvmTy(ty)});
    const ext = extension(ty);
    if (ext.len != 0) try w.print(" {s}", .{ext});
}

fn n(id: anytype) u32 {
    return @backingInt(id);
}

fn arith(op: G.Arithmetic) []const u8 {
    return switch (op) {
        .add => "add",
        .sub => "sub",
        .mul => "mul",
        .bit_and => "and",
        .bit_or => "or",
        .bit_xor => "xor",
        .div => "udiv",
        .rem => "urem",
        .shl => "shl",
        .shr => "lshr",
        .rotl, .rotr => unreachable, // a funnel shift (`rotate`)
    };
}

fn bits(ty: G.Ty) u8 {
    return switch (ty) {
        .bool_ => 1,
        .int => |i| i.bits,
        .ptr, .f32, .f64 => unreachable,
    };
}

fn signed(ty: G.Ty) bool {
    return ty == .int and ty.int.signed;
}

fn slabSize(s: G.Storage) u32 {
    return std.mem.alignForward(u32, @max(1, s.size), 8);
}

const Body = struct {
    m: *Module,
    g: *const G.Graph,
    bindings: Bindings.Set,
    w: *W,
    data_start: usize,
    constants: std.ArrayList([]const u8) = .empty,
    statics: std.ArrayList(struct { id: usize, data: G.Static, texts: []const usize }) = .empty,
    temps: usize = 0,
    slab: u32 = 0,
    /// A C entry's plan.
    plan: ?abi.Plan = null,
    /// By call value: the callee's shape where it has several result lanes,
    /// all of which `%lanes<call>` holds.
    lane_calls: ?std.AutoHashMapUnmanaged(G.Value, G.Shape) = null,

    fn laneShape(b: *Body, of: G.Value) A.Error!G.Shape {
        if (b.lane_calls == null) {
            var map: std.AutoHashMapUnmanaged(G.Value, G.Shape) = .empty;
            for (b.g.insts.items) |i| if (i.op == .call) {
                const shape = b.bindings.shapes[n(i.op.call.callee)];
                if (shape.results.len != 0) try map.put(b.g.a, i.result.?, shape);
            };
            b.lane_calls = map;
        }
        return b.lane_calls.?.get(of).?;
    }

    fn temp(b: *Body) usize {
        defer b.temps += 1;
        return b.temps;
    }

    fn data(b: *Body, bytes: []const u8) A.Error!usize {
        const id = b.m.data_count;
        try b.constants.append(b.g.a, bytes);
        b.m.data_count += 1;
        return id;
    }

    fn rt(b: *Body, name: [:0]const u8, params: []const G.Ty, result: ?G.Ty, never_returns: bool) A.Error![]const u8 {
        return b.m.declare(runtime(name), .{ .params = params, .result = result, .foreign = true }, false, never_returns);
    }

    fn prologue(b: *Body) Error!void {
        var alignment: u32 = 16;
        for (b.g.slots.items) |slot| if (b.inSlab(slot)) {
            alignment = @max(alignment, slot.alignment);
            b.slab = std.mem.alignForward(u32, b.slab, slot.alignment) + slabSize(slot);
        };
        if (b.slab != 0) try b.w.print("  %slab = call ptr @{s}(i64 {d}, i64 {d})\n", .{ try b.rt("kova_asan_frame_enter", &.{ G.word, G.word }, .ptr, false), b.slab, alignment });
        var offset: u32 = 0;
        for (b.g.slots.items, 0..) |slot, i| {
            if (b.inSlab(slot)) {
                offset = std.mem.alignForward(u32, offset, slot.alignment);
                try b.w.print("  %s{d} = getelementptr i8, ptr %slab, i64 {d}\n", .{ i, offset });
                offset += slabSize(slot);
            } else try b.w.print("  %s{d} = alloca [{d} x i8], align {d}\n", .{ i, @max(1, slot.size), slot.alignment });
        }
        // A C entry's record in registers: a home of whole words its parts are stored to.
        if (b.plan) |plan| for (plan.args[0..b.g.shape.params.len], 0..) |arg, i| {
            const record = b.g.shape.recordAt(i) orelse continue;
            if (arg.direct[0].loc == .stack) continue;
            try b.w.print("  %v{d} = alloca [{d} x i8], align {d}\n", .{ i, std.mem.alignForward(u32, record.size, 8), @max(8, record.alignment) });
            for (arg.direct, 0..) |part, k| {
                const at = b.temp();
                try b.w.print("  %t{d} = getelementptr i8, ptr %v{d}, i64 {d}\n", .{ at, i, part.offset });
                try b.w.print("  store {s} %c{d}.{d}, ptr %t{d}, align 1\n", .{ partType(part), i, k, at });
            }
        };
        if (b.g.sanitize == .thread) {
            try b.w.writeAll("  %caller = call ptr @llvm.returnaddress(i32 0)\n");
            try b.w.print("  call void @{s}(ptr %caller)\n", .{try b.rt("kova_tsan_enter", &.{.ptr}, null, false)});
        }
    }

    /// AddressSanitizer keeps an exposed slot in a poisoned frame of its own.
    fn inSlab(b: *const Body, slot: G.Storage) bool {
        return b.g.sanitize == .address and slot.exposed;
    }

    fn life(b: *Body, slot: G.Slot, live: bool) Error!void {
        const s = b.g.slots.items[n(slot)];
        if (b.inSlab(s)) try b.w.print("  call void @{s}(ptr %s{d}, i64 {d}, i1 zeroext {d})\n", .{
            try b.rt("kova_asan_lifetime", &.{ .ptr, G.word, .bool_ }, null, false), n(slot), slabSize(s), @intFromBool(live),
        });
    }

    fn sanitizerAccess(b: *Body, write: bool, p: G.Value, len: union(enum) { width: u32, value: G.Value }) Error!void {
        const hook: [2][:0]const u8 = switch (b.g.sanitize) {
            .none => unreachable,
            .address => .{ "kova_asan_read", "kova_asan_write" },
            .thread => .{ "kova_tsan_read", "kova_tsan_write" },
        };
        const sym = try b.rt(hook[@intFromBool(write)], &.{ .ptr, G.word }, null, false);
        try b.w.print("  call void @{s}(ptr %v{d}, i64 ", .{ sym, n(p) });
        switch (len) {
            .width => |width| try b.w.print("{d}", .{width}),
            .value => |value| try b.w.print("%v{d}", .{n(value)}),
        }
        try b.w.writeAll(")\n");
    }

    fn sanitizerScalar(b: *Body, write: bool, ptr: G.Value, ty: G.Ty) Error!void {
        if (b.g.sanitize == .none) return;
        if (b.g.slotOf(ptr)) |slot| if (!b.g.slots.items[n(slot)].exposed) return;
        try b.sanitizerAccess(write, ptr, .{ .width = ty.bytes() });
    }

    fn sanitizerBulk(b: *Body, write: bool, ptr: G.Value, bytes: u32) Error!void {
        if (b.g.sanitize == .none) return;
        if (b.g.slotOf(ptr)) |slot| if (!b.g.slots.items[n(slot)].exposed) return;
        try b.sanitizerAccess(write, ptr, .{ .width = bytes });
    }

    /// Keep the libc interceptors reachable in sanitized graphs.
    fn opaqueBulkSymbol(b: *Body, callee: G.Runtime) A.Error![]const u8 {
        return b.m.declare(calls.name(callee, b.bindings.hosted), bulkLibcallShape(callee), false, false);
    }

    fn site(b: *Body, loc: G.Site) A.Error!usize {
        std.debug.assert(!loc.inherited);
        return b.data(if (loc.line == 0) loc.file else try std.fmt.allocPrint(b.g.a, "{s}:{d}:{d}", .{ loc.file, loc.line, loc.col }));
    }

    fn siteArg(b: *Body, literal: ?usize) W.Error!void {
        if (literal) |s| return b.w.print("ptr @.bytes.{d}", .{s});
        std.debug.assert(!b.g.shape.foreign);
        try b.w.print("ptr %v{d}", .{b.g.shape.params.len});
    }

    fn call(b: *Body, result: ?G.Value, symbol: []const u8, code: ?G.Value, shape: G.Shape, args: []const G.Value, loc: ?G.Site) Error!void {
        if (shape.foreign) return b.cCall(result, symbol, code, shape, args);
        const literal = if (loc != null and loc.?.passed()) try b.site(loc.?) else null;
        try b.w.writeAll("  ");
        const lanes = shape.results.len != 0;
        if (result) |v| try b.w.print("%{s}{d} = ", .{ if (lanes) "lanes" else "v", n(v) });
        try b.w.writeAll("call ");
        try retType(b.w, shape, null);
        if (code) |v| try b.w.print(" %v{d}(", .{n(v)}) else try b.w.print(" @{s}(", .{symbol});
        for (args, 0..) |arg, i| {
            if (i != 0) try b.w.writeAll(", ");
            try paramType(b.w, shape.params[i]);
            try b.w.print(" %v{d}", .{n(arg)});
        }
        if (args.len != 0) try b.w.writeAll(", ");
        try b.siteArg(literal);
        try b.w.writeAll(")\n");
        if (lanes) if (result) |v| try b.w.print("  %v{d} = extractvalue {f} %lanes{d}, 0\n", .{ n(v), LanesType{ .shape = shape }, n(v) });
    }

    /// A call of a C prototype as its plan passes it: `all` is a record result's
    /// destination, then the operands; a record operand is its home's address.
    fn cCall(b: *Body, result: ?G.Value, symbol: []const u8, code: ?G.Value, shape: G.Shape, all: []const G.Value) Error!void {
        const hidden = shape.hidden();
        const args = all[hidden..];
        const extras = try b.g.a.alloc(G.Ty, args.len - shape.params.len);
        for (extras, args[shape.params.len..]) |*t, arg| t.* = b.g.ty(arg);
        const plan = try cPlan(b.g.a, shape, extras);
        // Each record part in a register is a word or float of its home.
        const loaded = try b.g.a.alloc([2]usize, args.len);
        for (plan.args, args, loaded, 0..) |arg, value, *temps, i| if (shape.recordAt(i) != null) for (arg.direct, 0..) |part, k| if (part.loc == .reg) {
            const at = b.temp();
            temps[k] = b.temp();
            try b.w.print("  %t{d} = getelementptr i8, ptr %v{d}, i64 {d}\n", .{ at, n(value), part.offset });
            try b.w.print("  %t{d} = load {s}, ptr %t{d}, align 1\n", .{ temps[k], partType(part), at });
        };
        const record = recordParts(shape, plan);
        const returned = b.temp();
        try b.w.writeAll("  ");
        if (record != null or plan.ret == .indirect) try b.w.print("%t{d} = ", .{returned}) else if (result) |v| try b.w.print("%v{d} = ", .{n(v)});
        try b.w.writeAll("call ");
        try retType(b.w, shape, plan);
        if (shape.variadic) {
            // A variadic call names its function type; extras carry their promoted lanes.
            try b.w.writeAll(" (");
            try paramTypes(b.w, shape, plan);
            try b.w.writeAll(")");
        }
        if (code) |v| try b.w.print(" %v{d}(", .{n(v)}) else try b.w.print(" @{s}(", .{symbol});
        var first = true;
        if (plan.ret == .indirect) {
            try b.w.print("ptr %v{d}", .{n(all[0])});
            first = false;
        }
        for (plan.args, args, loaded, 0..) |arg, value, temps, i| {
            const r = shape.recordAt(i) orelse {
                if (!first) try b.w.writeAll(", ");
                first = false;
                try paramType(b.w, b.g.ty(value));
                try b.w.print(" %v{d}", .{n(value)});
                continue;
            };
            for (arg.direct, 0..) |part, k| {
                if (!first) try b.w.writeAll(", ");
                first = false;
                switch (part.loc) {
                    .reg => try b.w.print("{s} %t{d}", .{ partType(part), temps[k] }),
                    .stack => try b.w.print("ptr byval([{d} x i8]) align {d} %v{d}", .{ r.size, @max(8, r.alignment), n(value) }),
                }
            }
        }
        try b.w.writeAll(")\n");
        if (record) |parts| {
            // Each part's register to its place in the destination's whole words.
            for (parts, 0..) |part, k| {
                const value = if (parts.len == 1) returned else value: {
                    const v = b.temp();
                    try b.w.print("  %t{d} = extractvalue {f} %t{d}, {d}\n", .{ v, RecordType{ .parts = parts }, returned, k });
                    break :value v;
                };
                const at = b.temp();
                try b.w.print("  %t{d} = getelementptr i8, ptr %v{d}, i64 {d}\n", .{ at, n(all[0]), part.offset });
                try b.w.print("  store {s} %t{d}, ptr %t{d}, align 1\n", .{ partType(part), value, at });
            }
            if (result) |v| try b.ptrAlias(n(v), "%v", n(all[0]), "{d}");
        } else if (plan.ret == .indirect) {
            if (result) |v| try b.ptrAlias(n(v), "%v", n(all[0]), "{d}");
        }
    }

    fn cast(b: *Body, prefix: u8, dest: usize, to: u8, source: G.Value) W.Error!void {
        const ty = b.g.ty(source);
        const from = bits(ty);
        if (from == to) return b.w.print("  %{c}{d} = add i{d} %v{d}, 0\n", .{ prefix, dest, to, n(source) });
        try b.w.print("  %{c}{d} = {s} i{d} %v{d} to i{d}\n", .{
            prefix, dest, if (from > to) "trunc" else if (signed(ty)) "sext" else "zext", from, n(source), to,
        });
    }

    fn ptrAlias(b: *Body, out: u32, prefix: []const u8, suffix: anytype, comptime fmt: []const u8) W.Error!void {
        try b.w.print("  %v{d} = getelementptr i8, ptr {s}" ++ fmt ++ ", i64 0\n", .{ out, prefix, suffix });
    }

    fn instruction(b: *Body, i: G.Inst) Error!void {
        const out = if (i.result) |v| n(v) else undefined;
        const w = b.w;
        switch (i.op) {
            .iconst => |value| {
                const width = bits(b.g.ty(i.result.?));
                const mask = @as(u64, std.math.maxInt(u64)) >> @as(u6, @intCast(64 - width));
                try w.print("  %v{d} = add i{d} 0, {d}\n", .{ out, width, value & mask });
            },
            .fconst => |value| {
                const ty = b.g.ty(i.result.?);
                try w.print("  %v{d} = bitcast {f} {d} to {f}\n", .{ out, llvmTy(ty.floatBits()), value, llvmTy(ty) });
            },
            .slot_addr => |id| {
                if (!b.g.slots.items[n(id)].source) try b.life(id, true);
                try b.ptrAlias(out, "%s", n(id), "{d}");
            },
            // The address is a byte displacement, not an inbounds claim.
            .ptr_add => |pair| try w.print("  %v{d} = getelementptr i8, ptr %v{d}, i64 %v{d}\n", .{ out, n(pair[0]), n(pair[1]) }),
            .load => |l| {
                const ty = b.g.ty(i.result.?);
                try b.sanitizerScalar(false, l.pointer, ty);
                if (ty == .bool_) {
                    const t = b.temp();
                    try w.print("  %t{d} = load i8, ptr %v{d}, align 1\n  %v{d} = trunc i8 %t{d} to i1\n", .{ t, n(l.pointer), out, t });
                } else try w.print("  %v{d} = load {f}, ptr %v{d}, align 1\n", .{ out, llvmTy(ty), n(l.pointer) });
            },
            .store => |s| {
                const ty = b.g.ty(s.value);
                try b.sanitizerScalar(true, s.pointer, ty);
                if (ty == .bool_) {
                    const t = b.temp();
                    try w.print("  %t{d} = zext i1 %v{d} to i8\n  store i8 %t{d}, ptr %v{d}, align 1\n", .{ t, n(s.value), t, n(s.pointer) });
                } else try w.print("  store {f} %v{d}, ptr %v{d}, align 1\n", .{ llvmTy(ty), n(s.value), n(s.pointer) });
            },
            // Fixed extents carry no alignment or disjointness guarantee.
            .mem_copy => |c| if (c.bytes != 0) {
                try b.sanitizerBulk(false, c.src, c.bytes);
                try b.sanitizerBulk(true, c.dest, c.bytes);
                if (b.g.sanitize == .none) {
                    try w.print("  call void @llvm.memmove.p0.p0.i64(ptr align 1 %v{d}, ptr align 1 %v{d}, i64 {d}, i1 false)\n", .{ n(c.dest), n(c.src), c.bytes });
                } else {
                    const sym = try b.opaqueBulkSymbol(.memmove);
                    try w.print("  call ptr @{s}(ptr %v{d}, ptr %v{d}, i64 {d})\n", .{ sym, n(c.dest), n(c.src), c.bytes });
                }
            },
            .mem_fill => |f| if (f.bytes != 0) {
                try b.sanitizerBulk(true, f.dest, f.bytes);
                if (b.g.sanitize == .none) {
                    try w.print("  call void @llvm.memset.p0.i64(ptr align 1 %v{d}, i8 %v{d}, i64 {d}, i1 false)\n", .{ n(f.dest), n(f.byte), f.bytes });
                } else {
                    const sym = try b.opaqueBulkSymbol(.memset);
                    const byte = b.temp();
                    try w.print("  %t{d} = zext i8 %v{d} to i32\n  call ptr @{s}(ptr %v{d}, i32 %t{d}, i64 {d})\n", .{
                        byte, n(f.byte), sym, n(f.dest), byte, f.bytes,
                    });
                }
            },
            .sym_addr => |id| try b.ptrAlias(out, "@", try b.m.label(b.bindings.callbacks[n(id)]), "{s}"),
            .import_addr => |id| try b.ptrAlias(out, "@", try b.m.declare(b.bindings.imports[n(id)], b.bindings.import_shapes[n(id)], false, false), "{s}"),
            .witness_addr => |id| try b.ptrAlias(out, "@", try b.m.label(b.bindings.witnesses[n(id)]), "{s}"),
            .outline_addr => |id| try b.ptrAlias(out, "@", try b.m.label(b.bindings.outlines[n(id)]), "{s}"),
            .closure_addr => |id| try b.ptrAlias(out, "@", try b.m.label(b.bindings.closures[n(id)]), "{s}"),
            .entry_addr => |id| try b.ptrAlias(out, "@", try b.m.label(b.bindings.private[n(id)]), "{s}"),
            .call_indirect => |c| try b.call(i.result, "", c.code, c.shape, c.args, c.site),
            .pnull => try w.print("  %v{d} = inttoptr i64 0 to ptr\n", .{out}),
            .select => |s| {
                const ty = llvmTy(b.g.ty(s.yes));
                try w.print("  %v{d} = select i1 %v{d}, {f} %v{d}, {f} %v{d}\n", .{ out, n(s.cond), ty, n(s.yes), ty, n(s.no) });
            },
            .data_addr => |bytes| try b.ptrAlias(out, "@.bytes.", try b.data(bytes), "{d}"),
            .static_addr => |object| {
                const texts = try b.g.a.alloc(usize, object.texts.len);
                for (object.texts, texts) |text, *id| id.* = try b.data(text.bytes);
                const id = b.m.static_count;
                b.m.static_count += 1;
                try b.statics.append(b.g.a, .{ .id = id, .data = object, .texts = texts });
                try b.ptrAlias(out, "@.static.", id, "{d}");
            },
            .lifetime => |l| try b.life(l.slot, l.live),
            .runtime_call => |c| {
                // Let ordinary libc calls optimize, but don't bypass the ASan
                // interceptors by folding calls or replacing them with loads.
                const bulk = c.callee == .memmove or c.callee == .memset;
                const builtin = b.g.sanitize == .none and (bulk or c.callee == .bytes_equal);
                if (bulk) {
                    if (b.g.sanitize != .none) {
                        if (c.callee == .memmove) try b.sanitizerAccess(false, c.args[1], .{ .value = c.args[2] });
                        try b.sanitizerAccess(true, c.args[0], .{ .value = c.args[2] });
                    }
                }
                const shape = if (bulk) bulkLibcallShape(c.callee) else calls.shape(c.callee);
                const sym = try b.m.declare(calls.name(c.callee, b.bindings.hosted), shape, builtin, false);
                try b.call(i.result, sym, null, shape, c.args, null);
            },
            .foreign_call => |c| {
                const shape = b.bindings.import_shapes[n(c.callee)];
                const sym = try b.m.declare(b.bindings.imports[n(c.callee)], shape, false, false);
                try b.call(i.result, sym, null, shape, c.args, c.site);
            },
            .call => |c| try b.call(i.result, try b.m.label(b.bindings.private[n(c.callee)]), null, b.bindings.shapes[n(c.callee)], c.args, c.site),
            .call_lane => |c| {
                try w.print("  %v{d} = extractvalue {f} %lanes{d}, {d}\n", .{ out, LanesType{ .shape = try b.laneShape(c.call) }, n(c.call), c.index });
            },
            .convert => |v| try b.cast('v', out, bits(b.g.ty(i.result.?)), v),
            .bitcast => |v| {
                const from = b.g.ty(v);
                const to = b.g.ty(i.result.?);
                const how = if (from == .ptr) "ptrtoint" else if (to == .ptr) "inttoptr" else "bitcast";
                try w.print("  %v{d} = {s} {f} %v{d} to {f}\n", .{ out, how, llvmTy(from), n(v), llvmTy(to) });
            },
            .float_sqrt => |v| {
                const ty = b.g.ty(v);
                try w.print("  %v{d} = call {f} @llvm.sqrt.{s}({f} %v{d})\n", .{ out, llvmTy(ty), @tagName(ty), llvmTy(ty), n(v) });
            },
            .byte_swap => |v| {
                const width = b.g.ty(v).int.bits;
                try w.print("  %v{d} = call i{d} @llvm.bswap.i{d}(i{d} %v{d})\n", .{ out, width, width, width, n(v) });
            },
            .numeric_convert => |c| {
                const to = b.g.ty(i.result.?);
                const from = b.g.ty(c.value);
                if (to.isFloat() or from.isFloat()) {
                    const op = if (to.isFloat() and from.isFloat())
                        (if (to == .f32) "fptrunc" else "fpext")
                    else if (to.isFloat())
                        (if (from.int.signed) "sitofp" else "uitofp")
                    else if (to.int.signed) "fptosi" else "fptoui";
                    try w.print("  %v{d} = {s} {f} %v{d} to {f}\n", .{ out, op, llvmTy(from), n(c.value), llvmTy(to) });
                } else try b.cast('v', out, bits(to), c.value);
            },
            .arithmetic => |a| {
                const ty = b.g.ty(i.result.?);
                const lhs, const rhs = a.operands;
                if (ty.isFloat()) {
                    const op = switch (a.op) {
                        .add => "fadd",
                        .sub => "fsub",
                        .mul => "fmul",
                        .div => "fdiv",
                        else => unreachable,
                    };
                    try w.print("  %v{d} = {s} {f} %v{d}, %v{d}\n", .{ out, op, llvmTy(ty), n(lhs), n(rhs) });
                } else if (ty.int.signed and a.op == .rem) {
                    // LLVM srem must not see MIN and -1. A divisor of +1
                    // gives the required zero whenever the divisor is -1.
                    const neg_one = b.temp();
                    const safe = b.temp();
                    try w.print("  %t{d} = icmp eq {f} %v{d}, -1\n", .{ neg_one, llvmTy(ty), n(rhs) });
                    try w.print("  %t{d} = select i1 %t{d}, {f} 1, {f} %v{d}\n", .{ safe, neg_one, llvmTy(ty), llvmTy(ty), n(rhs) });
                    try w.print("  %v{d} = srem {f} %v{d}, %t{d}\n", .{ out, llvmTy(ty), n(lhs), safe });
                } else if (a.op == .rotl or a.op == .rotr) {
                    // A funnel shift of a value with itself is a rotate; its amount is
                    // taken modulo the width.
                    const fsh = if (a.op == .rotl) "fshl" else "fshr";
                    try w.print("  %v{d} = call {f} @llvm.{s}.{f}({f} %v{d}, {f} %v{d}, {f} %v{d})\n", .{ out, llvmTy(ty), fsh, llvmTy(ty), llvmTy(ty), n(lhs), llvmTy(ty), n(lhs), llvmTy(ty), n(rhs) });
                } else {
                    const op = if (ty.int.signed and a.op == .div) "sdiv" else if (ty.int.signed and a.op == .shr) "ashr" else arith(a.op);
                    try w.print("  %v{d} = {s} {f} %v{d}, %v{d}\n", .{ out, op, llvmTy(ty), n(lhs), n(rhs) });
                }
            },
            .compare => |c| {
                const t = b.g.ty(c.operands[0]);
                if (t.isFloat()) {
                    const prefix = if (c.op == .ne) "u" else "o";
                    try w.print("  %v{d} = fcmp {s}{s} {f} %v{d}, %v{d}\n", .{ out, prefix, @tagName(c.op), llvmTy(t), n(c.operands[0]), n(c.operands[1]) });
                } else {
                    const prefix = if (c.op == .eq or c.op == .ne) "" else if (signed(t)) "s" else "u";
                    try w.print("  %v{d} = icmp {s}{s} {f} %v{d}, %v{d}\n", .{ out, prefix, @tagName(c.op), llvmTy(t), n(c.operands[0]), n(c.operands[1]) });
                }
            },
        }
    }

    fn conversion(b: *Body, dest: usize, check: @FieldType(G.Check, "conversion")) W.Error!void {
        const w = b.w;
        const from = b.g.ty(check.value);
        const value = n(check.value);
        if (check.to == .f32) {
            // In range unless rounds_to_infinity <= |bits| < infinity.
            const raw = b.temp();
            const magnitude = b.temp();
            const offset = b.temp();
            try w.print("  %t{d} = bitcast double %v{d} to i64\n", .{ raw, value });
            try w.print("  %t{d} = and i64 %t{d}, {d}\n", .{ magnitude, raw, std.math.maxInt(i64) });
            try w.print("  %t{d} = sub i64 %t{d}, {d}\n", .{ offset, magnitude, G.f32_rounds_to_infinity });
            try w.print("  %t{d} = icmp uge i64 %t{d}, {d}\n", .{ dest, offset, G.f64_infinity - G.f32_rounds_to_infinity });
        } else if (from.isFloat()) {
            const operand: struct { u8, usize } = if (from == .f32) blk: {
                const expanded = b.temp();
                try w.print("  %t{d} = fpext float %v{d} to double\n", .{ expanded, value });
                break :blk .{ 't', expanded };
            } else .{ 'v', value };
            const bounds = check.to.int.floatBounds();
            const lo = b.temp();
            const hi = b.temp();
            try w.print("  %t{d} = fcmp {s} double %{c}{d}, 0x{X:0>16}\n", .{ lo, if (bounds.inclusive) "oge" else "ogt", operand[0], operand[1], @as(u64, @bitCast(bounds.lower)) });
            try w.print("  %t{d} = fcmp olt double %{c}{d}, 0x{X:0>16}\n", .{ hi, operand[0], operand[1], @as(u64, @bitCast(bounds.upper)) });
            try w.print("  %t{d} = and i1 %t{d}, %t{d}\n", .{ dest, lo, hi });
        } else {
            const min = check.to.int.min();
            const max = check.to.int.max();
            const lower = from.int.min() < min;
            const upper = from.int.max() > max;
            if (lower and upper) {
                const lo = b.temp();
                const hi = b.temp();
                try w.print("  %t{d} = icmp sge {f} %v{d}, {d}\n", .{ lo, llvmTy(from), value, min });
                try w.print("  %t{d} = icmp sle {f} %v{d}, {d}\n", .{ hi, llvmTy(from), value, max });
                try w.print("  %t{d} = and i1 %t{d}, %t{d}\n", .{ dest, lo, hi });
            } else if (lower) {
                try w.print("  %t{d} = icmp sge {f} %v{d}, {d}\n", .{ dest, llvmTy(from), value, min });
            } else if (upper) {
                try w.print("  %t{d} = icmp {s} {f} %v{d}, {d}\n", .{ dest, if (from.int.signed) "sle" else "ule", llvmTy(from), value, max });
            } else unreachable;
        }
    }

    fn terminator(b: *Body, t: G.Term) Error!void {
        const w = b.w;
        switch (t) {
            .jump => |edge| try w.print("  br label %b{d}\n", .{n(edge.to)}),
            .branch => |br| try w.print("  br i1 %v{d}, label %b{d}, label %b{d}\n", .{ n(br.cond), n(br.yes), n(br.no) }),
            .switch_ => |sw| {
                const width = b.g.ty(sw.value).int.bits;
                try w.print("  switch i{d} %v{d}, label %b{d} [\n", .{ width, n(sw.value), n(sw.default()) });
                for (sw.keys, sw.targets[0..sw.keys.len]) |key, to| try w.print("    i{d} {d}, label %b{d}\n", .{ width, key, n(to) });
                try w.writeAll("  ]\n");
            },
            .check => |c| {
                const cond = b.temp();
                switch (c.pred) {
                    .fits => |f| {
                        const ty = b.g.ty(f.operands[0]).int;
                        if (f.op == .div) {
                            const lhs_min = b.temp();
                            const rhs_neg_one = b.temp();
                            try w.print("  %t{d} = icmp eq i{d} %v{d}, {d}\n", .{ lhs_min, ty.bits, n(f.operands[0]), ty.min() });
                            try w.print("  %t{d} = icmp eq i{d} %v{d}, -1\n", .{ rhs_neg_one, ty.bits, n(f.operands[1]) });
                            try w.print("  %t{d} = and i1 %t{d}, %t{d}\n", .{ cond, lhs_min, rhs_neg_one });
                        } else {
                            const result = b.temp();
                            try w.print("  %t{d} = call {{ i{d}, i1 }} @llvm.{c}{s}.with.overflow.i{d}(i{d} %v{d}, i{d} %v{d})\n", .{
                                result, ty.bits, @as(u8, if (ty.signed) 's' else 'u'), arith(f.op), ty.bits, ty.bits, n(f.operands[0]), ty.bits, n(f.operands[1]),
                            });
                            try w.print("  %t{d} = extractvalue {{ i{d}, i1 }} %t{d}, 1\n", .{ cond, ty.bits, result });
                        }
                    },
                    .conversion => |x| try b.conversion(cond, x),
                    .nonzero => |v| try w.print("  %t{d} = icmp ne {f} %v{d}, 0\n", .{ cond, llvmTy(b.g.ty(v)), n(v) }),
                    .unsigned_limit => |x| {
                        const wide = b.temp();
                        try b.cast('t', wide, 64, x.value);
                        try w.print("  %t{d} = icmp ule i64 %t{d}, {d}\n", .{ cond, wide, x.bound });
                    },
                    .index => |p| try w.print("  %t{d} = icmp ult i64 %v{d}, %v{d}\n", .{ cond, n(p[0]), n(p[1]) }),
                    .byte_order => |x| try w.print("  %t{d} = icmp eq i64 %v{d}, {d}\n", .{ cond, n(x.count), x.width }),
                    .slice => |s| {
                        const in_range = b.temp();
                        const ordered = b.temp();
                        if (s.end) |end|
                            try w.print("  %t{d} = icmp {s} i64 %v{d}, %v{d}\n", .{ in_range, if (s.inclusive) "ult" else "ule", n(end), n(s.count) })
                        else
                            try w.print("  %t{d} = and i1 true, true\n", .{in_range});
                        if (s.start) |start|
                            try w.print("  %t{d} = icmp ule i64 %v{d}, %v{d}\n", .{ ordered, n(start), n(s.stop) })
                        else
                            try w.print("  %t{d} = and i1 true, true\n", .{ordered});
                        try w.print("  %t{d} = and i1 %t{d}, %t{d}\n", .{ cond, in_range, ordered });
                    },
                }
                const overflow = c.pred == .fits;
                try w.print("  br i1 %t{d}, label %b{d}, label %b{d}\n", .{ cond, n(if (overflow) c.failure else c.success), n(if (overflow) c.success else c.failure) });
            },
            .ret_lanes => |values| {
                const lanes: LanesType = .{ .shape = b.g.shape };
                var aggregate: ?usize = null;
                for (values, 0..) |v, k| {
                    const next = b.temp();
                    try w.print("  %t{d} = insertvalue {f} ", .{ next, lanes });
                    if (aggregate) |prev| try w.print("%t{d}", .{prev}) else try w.writeAll("undef");
                    try w.print(", {f} %v{d}, {d}\n", .{ llvmTy(b.g.ty(v)), n(v), k });
                    aggregate = next;
                }
                try w.print("  ret {f} %t{d}\n", .{ lanes, aggregate.? });
            },
            .ret => |ret| {
                if (b.slab != 0) try w.print("  call void @{s}(ptr %slab)\n", .{try b.rt("kova_asan_frame_leave", &.{.ptr}, null, false)});
                if (b.g.sanitize == .thread) try w.print("  call void @{s}()\n", .{try b.rt("kova_tsan_exit", &.{}, null, false)});
                if (recordParts(b.g.shape, b.plan)) |parts| {
                    // Whole words of the record's home.
                    var aggregate: ?usize = null;
                    for (parts, 0..) |part, k| {
                        const at = b.temp();
                        const value = b.temp();
                        try w.print("  %t{d} = getelementptr i8, ptr %v{d}, i64 {d}\n", .{ at, n(ret.?), part.offset });
                        try w.print("  %t{d} = load {s}, ptr %t{d}, align 1\n", .{ value, partType(part), at });
                        if (parts.len == 1) {
                            aggregate = value;
                            break;
                        }
                        const next = b.temp();
                        try w.print("  %t{d} = insertvalue {f} ", .{ next, RecordType{ .parts = parts } });
                        if (aggregate) |prev| try w.print("%t{d}", .{prev}) else try w.writeAll("undef");
                        try w.print(", {s} %t{d}, {d}\n", .{ partType(part), value, k });
                        aggregate = next;
                    }
                    try w.print("  ret {f} %t{d}\n", .{ RecordType{ .parts = parts }, aggregate.? });
                } else if (b.plan != null and b.plan.?.ret == .indirect) {
                    // The record's bytes to the address C gave, which goes back.
                    try w.print("  call void @llvm.memmove.p0.p0.i64(ptr %dest, ptr %v{d}, i64 {d}, i1 false)\n", .{ n(ret.?), b.g.shape.recordResult().?.size });
                    try w.writeAll("  ret ptr %dest\n");
                } else if (ret) |v| try w.print("  ret {f} %v{d}\n", .{ llvmTy(b.g.ty(v)), n(v) }) else try w.writeAll("  ret void\n");
            },
            .panic => |p| {
                switch (p.reason) {
                    .message => |msg| try w.print("  call void @{s}(ptr @.bytes.{d}, ", .{ try b.rt("kova_panic", &.{ .ptr, .ptr }, null, true), try b.data(msg) }),
                    .inline_message => |frame| {
                        try w.print("  call void @{s}(ptr @.bytes.{d}, ptr @.bytes.{d}, ptr @.bytes.{d}, ptr @.bytes.{d})\n  unreachable\n", .{
                            try b.rt("kova_inline_panic", &.{ .ptr, .ptr, .ptr, .ptr }, null, true),
                            try b.data(frame.message),
                            try b.site(p.site),
                            try b.data(frame.name),
                            try b.site(frame.caller),
                        });
                        return;
                    },
                    .dynamic => |ptr| try w.print("  call void @{s}(ptr %v{d}, ", .{ try b.rt("kova_panic", &.{ .ptr, .ptr }, null, true), n(ptr) }),
                    .index => |idx| try w.print("  call void @{s}(i64 %v{d}, i64 %v{d}, ", .{ try b.rt("kova_index_fail", &.{ G.word, G.word, .ptr }, null, true), n(idx[0]), n(idx[1]) }),
                    .byte_order => |x| try w.print("  call void @{s}(i64 {d}, i64 %v{d}, ", .{ try b.rt("kova_endian_length", &.{ G.word, G.word, .ptr }, null, true), x.width, n(x.count) }),
                    .slice => |s| {
                        try w.print("  call void @{s}(i64 %v{d}, ", .{ try b.rt("kova_native_slice_fail", &.{ G.word, G.word, G.word, G.word, .ptr }, null, true), n(s.count) });
                        for ([_]?G.Value{ s.start, s.end }) |bound| if (bound) |v| try w.print("i64 %v{d}, ", .{n(v)}) else try w.writeAll("i64 0, ");
                        try w.print("i64 {d}, ", .{s.flags()});
                    },
                }
                try b.siteArg(if (p.site.inherited) null else try b.site(p.site));
                try w.writeAll(")\n  unreachable\n");
            },
        }
    }
};
