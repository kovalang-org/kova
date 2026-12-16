//! Typed cleanup recipes. Keys index the plan only. A work frame holds the
//! address of a named step, so neither caller nor runner depends on other
//! types in the image. Partial drops select intact subtrees in parts.zig.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const G = @import("graph.zig");
const D = @import("descriptor.zig");
const F = @import("../checked.zig").facts;
const V = @import("values.zig");
const Walk = @import("walk.zig");
const image = @import("../native/image.zig");
const A = std.mem.Allocator;
const Error = A.Error;
const Key = u32;
const TraceRun = @import("runtime.zig").TraceRun;

pub const runner_name: image.Name = .init("core cleanup", "run");
pub const push_name: image.Name = .init("core cleanup", "push");
pub const runner_shape: G.Shape = .{ .params = &.{ .ptr, .ptr, G.word }, .result = null };
pub const push_shape: G.Shape = .{ .params = &.{ .ptr, .ptr, .ptr, G.word }, .result = null };

const Field = struct { member: V.Member, child: ?Key };
const Run = struct {
    list_offset: u32 = 0,
    list: V.List,
    child: ?Key,
    live: union(enum) {
        all,
        table: struct { dead_offset: u32, dead: V.List, holes_offset: u32 },
        handle_slots: struct { used: u32, generation: u32, value: u32 },
    } = .all,
};
const Recipe = union(enum) {
    gap,
    empty,
    string,
    record: []const Field,
    variants: []const []const Field,
    optional: ?Key,
    result: [2]?Key,
    list: Run,
    contiguous: struct { layout: D.Layout, child: Key },
    map: struct { fields: []const Field, run: Run },
};

const Job = struct {
    ty: F.ValueTypeId,
    recipe: Recipe = .gap,
    cleanup: ?u32 = null,
    visited: u32 = 0,
    step: Step,
    boxed: ?Step = null,
};

// The first two steps are shared. The others have the type's identity,
// with a separate body for a detachable box's contents.
const Step = enum(u32) {
    release,
    leave_std,
    _,

    fn entry(step: Step, runner: G.Entry) G.Entry {
        return @fromBackingInt(@backingInt(runner) + 2 + @backingInt(step));
    }
};
const Body = union(enum) { release, leave_std, drop: Key, boxed: Key };
const Definition = struct { name: image.Name, body: Body };
pub const step_shape: G.Shape = .{ .params = &.{ .ptr, .ptr, G.word }, .result = .ptr };

pub const Book = struct {
    full: std.AutoHashMapUnmanaged(F.ValueTypeId, Key) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    steps: std.ArrayList(Definition) = .empty,
    search: u32 = 0,

    fn add(b: *Book, a: A, name: image.Name, body: Body) Error!Step {
        const step: Step = @fromBackingInt(@intCast(b.steps.items.len));
        try b.steps.append(a, .{ .name = name, .body = body });
        return step;
    }

    pub fn require(b: *Book, a: A, types: V.Types, ty: F.ValueTypeId, planner: anytype) Error!bool {
        const entry = try b.intern(a, types, ty, planner) orelse return true;
        // Validate the reachable recipes as a graph. A back edge is fine,
        // but must not cache a positive answer before the whole walk succeeds.
        b.search += 1;
        return b.valid(entry);
    }

    fn valid(b: *Book, key: Key) bool {
        const j = &b.jobs.items[key];
        if (j.visited == b.search) return true;
        j.visited = b.search;
        return switch (j.recipe) {
            .gap => false,
            .empty, .string => true,
            .optional => |child| b.validChild(child),
            .result => |r| b.validChild(r[0]) and b.validChild(r[1]),
            .list => |run| b.validChild(run.child),
            .contiguous => |run| b.valid(run.child),
            .record => |fields| b.validFields(fields),
            .variants => |arms| for (arms) |fields| {
                if (!b.validFields(fields)) break false;
            } else true,
            .map => |m| b.validChild(m.run.child) and b.validFields(m.fields),
        };
    }

    fn validFields(b: *Book, fields: []const Field) bool {
        for (fields) |field| if (!b.validChild(field.child)) return false;
        return true;
    }

    fn validChild(b: *Book, child: ?Key) bool {
        return if (child) |k| b.valid(k) else true;
    }

    fn intern(b: *Book, a: A, types: V.Types, ty: F.ValueTypeId, planner: anytype) Error!?Key {
        if (!ty.needsDrop(types)) return null;
        if (b.full.get(ty)) |k| return k;
        if (b.steps.items.len == 0) {
            _ = try b.add(a, try planner.dropName("release", null), .release);
            _ = try b.add(a, try planner.dropName("leave_std", null), .leave_std);
        }
        // Reserve before visiting children: a box or List<Tree> can lead back here.
        const key: Key = @intCast(b.jobs.items.len);
        try b.full.put(a, ty, key);
        const step = try b.add(a, try planner.dropName("drop", ty), .{ .drop = key });
        try b.jobs.append(a, .{ .ty = ty, .step = step });
        const recipe = try b.makeRecipe(a, types, ty, key, planner);
        const job = &b.jobs.items[key];
        job.recipe = recipe;
        if (b.detaches(key)) {
            job.boxed = try b.add(a, try planner.dropName("boxed", ty), .{ .boxed = key });
        }
        return key;
    }

    fn makeRecipe(b: *Book, a: A, types: V.Types, ty: F.ValueTypeId, key: Key, planner: anytype) Error!Recipe {
        if (V.layout(types, ty) == null) return .gap;
        switch (F.layout(types, ty)) {
            .string => return .string,
            .optional => |p| return .{ .optional = try b.intern(a, types, p.payload, planner) },
            .result => |r| return .{ .result = .{ try b.intern(a, types, r.ok, planner), try b.intern(a, types, r.err, planner) } },
            .object, .item_run => {},
            else => return .gap,
        }
        if (ty.mode == .item_run or V.layout(types, ty).? == .array) {
            const l = D.layout(types, ty) orelse return .gap;
            // An inline array of length zero has no child cleanup to reach.
            // A nonempty array of zero-byte items can still own cleanups.
            if (l.backing == .inline_array and l.backing.inline_array == 0) return .empty;
            if (l.stride == null) return .gap;
            const child = try b.intern(a, types, l.item, planner) orelse return .gap;
            return .{ .contiguous = .{ .layout = l, .child = child } };
        }
        // A run's release needs the item stride even when items own nothing.
        if (V.list(types, ty)) |list| {
            if (V.layout(types, list.item) == null) return .gap;
            return .{ .list = .{ .list = list, .child = try b.intern(a, types, list.item, planner) } };
        }
        const decl = declAt(types, ty.source.namedIndex().?).*;
        if (decl.array != null) return .gap;
        if (decl.drop_storage == .table_entries) {
            const list_index = V.namedField(types, ty, "list").?;
            const storage = V.field(types, ty, list_index);
            const table = V.field(types, ty, V.namedField(types, ty, "table").?);
            const table_ty: F.ValueTypeId = .{ .source = table.source };
            const dead = V.field(types, table_ty, V.namedField(types, table_ty, "dead").?);
            const holes = V.field(types, table_ty, V.namedField(types, table_ty, "holes").?);
            const list = V.list(types, .{ .source = storage.source }).?;
            if (V.layout(types, list.item) == null) return .gap;
            return .{ .map = .{
                .fields = try b.makeFields(a, types, ty, null, decl.fields.len, list_index, planner) orelse return .gap,
                .run = .{
                    .list_offset = storage.offset,
                    .list = list,
                    .child = try b.intern(a, types, list.item, planner),
                    .live = .{ .table = .{
                        .dead_offset = table.offset + dead.offset,
                        .dead = V.list(types, .{ .source = dead.source }).?,
                        .holes_offset = table.offset + holes.offset,
                    } },
                },
            } };
        }
        if (decl.drop_storage == .handle_slots) {
            const storage = V.field(types, ty, V.namedField(types, ty, "slots").?);
            const used = V.field(types, ty, V.namedField(types, ty, "used").?);
            const list = V.list(types, .{ .source = storage.source }).?;
            if (V.layout(types, list.item) == null) return .gap;
            const entry_handle = V.field(types, list.item, V.namedField(types, list.item, "handle").?);
            const handle: F.ValueTypeId = .{ .source = entry_handle.source };
            const value = V.field(types, list.item, V.namedField(types, list.item, "value").?);
            const generation = V.field(types, handle, declAt(types, handle.source.namedIndex().?).null_field.?);
            // The checked std slot recipe consumes live values rather than
            // whole slots. Keep their drops on the work stack even when a
            // slot's value contains another handle map.
            return .{ .list = .{
                .list_offset = storage.offset,
                .list = list,
                .child = try b.intern(a, types, .{ .source = value.source }, planner),
                .live = .{ .handle_slots = .{ .used = used.offset, .generation = entry_handle.offset + generation.offset, .value = value.offset } },
            } };
        }
        // Endpoints and mutexes use their written cleanup. The legacy backing tag does
        // not replace the typed std hook on this path.
        switch (decl.drop_storage) {
            .none, .sender, .receiver, .mutex, .rwmutex => {},
            else => return .gap,
        }
        if (decl.drops) {
            const cleanup = decl.drop orelse return .gap;
            try planner.request(cleanup);
            b.jobs.items[key].cleanup = cleanup;
        }
        if (decl.variants) |variants| {
            const arms = try a.alloc([]const Field, variants.len);
            for (variants, arms, 0..) |arm, *fields, i| fields.* = try b.makeFields(a, types, ty, @intCast(i), arm.fields.len, null, planner) orelse return .gap;
            return .{ .variants = arms };
        }
        return .{ .record = try b.makeFields(a, types, ty, null, decl.fields.len, null, planner) orelse return .gap };
    }

    fn makeFields(b: *Book, a: A, types: V.Types, ty: F.ValueTypeId, arm: ?u32, len: usize, skip: ?u32, planner: anytype) Error!?[]const Field {
        var out: std.ArrayList(Field) = .empty;
        for (0..len) |i| {
            const index: u32 = @intCast(i);
            if (skip == index) continue;
            const member = if (arm) |v| V.variantField(types, ty, v, index) else V.field(types, ty, index);
            const child_ty: F.ValueTypeId = .{ .source = member.source };
            if (member.indirect and V.layout(types, child_ty) == null) return null;
            const child = try b.intern(a, types, child_ty, planner);
            if (child != null or member.indirect) try out.append(a, .{ .member = member, .child = child });
        }
        return out.items;
    }

    pub fn emit(b: *const Book, g: *G.Graph, types: V.Types, runner: G.Entry, ty: F.ValueTypeId, address: G.Value, start: ?G.Value, plain_tables: bool) Error!void {
        if (!ty.needsDrop(types)) return;
        const key = b.full.get(ty) orelse @panic("core: unplanned cleanup key");
        // Keep standalone tables shared: expanding four releases at every
        // scope exit grows large callers. Expand them inside a small owner
        // recipe, where otherwise even a fixed drop enters the runner.
        if (start == null and b.jobs.items[key].recipe != .map) {
            var frees: u32 = 0;
            // A cleanup that frees nothing (an empty array's) is the runner's,
            // which the action audit sees as the drop.
            if (b.direct(key, 0, &frees, plain_tables) and frees != 0) return b.emitDirect(g, types, key, address);
        }
        const skip = if (plain_tables and start == null) try b.unlessEmpty(g, types, key, address) else null;
        try call(g, runner, &.{ try g.emit(.ptr, .{ .entry_addr = b.jobs.items[key].step.entry(runner) }), address, start orelse try integer(g, 0) });
        if (skip) |done| close(g, done);
    }

    /// Enter the runner for a list only if it has a backing: most lists
    /// dropped at a scope's end never allocated, and then the runner's work,
    /// two calls and a walk of no items, does nothing. A list of items of
    /// some size with no backing holds none; one of zero-size items can.
    fn unlessEmpty(b: *const Book, g: *G.Graph, types: V.Types, key: Key, addr: G.Value) Error!?G.Block {
        const run = switch (b.jobs.items[key].recipe) {
            .list => |run| run,
            else => return null,
        };
        if (V.layout(types, run.list.item).?.bytes().size == 0) return null;
        const list = try V.itemAddress(g, addr, run.list_offset);
        return try when(g, try cmp(g, .ne, try load(g, .ptr, list, run.list.items.offset), try g.emit(.ptr, .pnull)));
    }

    /// Whether `key`'s cleanup is dropped where it is needed, not by the
    /// runner: a fixed shape of strings, boxes and plain-item backing, freeing
    /// at most `direct_frees` blocks, with no written cleanup and no
    /// recursive type (the depth bound stops a cycle).
    fn direct(b: *const Book, key: Key, depth: u32, frees: *u32, plain_tables: bool) bool {
        if (depth > direct_depth) return false;
        const j = b.jobs.items[key];
        if (j.cleanup != null) return false;
        switch (j.recipe) {
            .empty => return true,
            .string => frees.* += 1,
            .list => |run| {
                if (run.child != null or run.live != .all) return false;
                frees.* += 1;
            },
            .map => |m| {
                // With no owning entry there is no run to resume or hole to test.
                if (!plain_tables or m.run.child != null) return false;
                frees.* += 1;
                if (!b.directFields(m.fields, depth, frees, plain_tables)) return false;
            },
            .optional => |child| if (!b.directChild(child, depth, frees, plain_tables)) return false,
            .result => |arms| for (arms) |child| {
                if (!b.directChild(child, depth, frees, plain_tables)) return false;
            },
            .record => |fields| if (!b.directFields(fields, depth, frees, plain_tables)) return false,
            .variants => |arms| for (arms) |fields| {
                if (!b.directFields(fields, depth, frees, plain_tables)) return false;
            },
            .gap, .contiguous => return false,
        }
        return frees.* <= direct_frees;
    }

    /// A record or enum whose every cleanup field is a box: its work reads
    /// the boxes' addresses and needs no more of its own storage, so a box
    /// that holds it is released by that work (`boxed`), not after it.
    fn detaches(b: *const Book, key: Key) bool {
        const j = b.jobs.items[key];
        if (j.cleanup != null) return false;
        switch (j.recipe) {
            .record => |fields| for (fields) |f| {
                if (!f.member.indirect) return false;
            },
            .variants => |arms| for (arms) |fields| for (fields) |f| {
                if (!f.member.indirect) return false;
            },
            else => return false,
        }
        return true;
    }

    fn directChild(b: *const Book, child: ?Key, depth: u32, frees: *u32, plain_tables: bool) bool {
        return if (child) |k| b.direct(k, depth + 1, frees, plain_tables) else true;
    }

    fn directFields(b: *const Book, fields: []const Field, depth: u32, frees: *u32, plain_tables: bool) bool {
        for (fields) |f| {
            if (f.member.indirect) {
                // The runner frees a detachable box before its children.
                if (f.child) |child| if (b.detaches(child)) return false;
                frees.* += 1;
                if (frees.* > direct_frees) return false;
            }
            if (!b.directChild(f.child, depth, frees, plain_tables)) return false;
        }
        return true;
    }

    /// The runner's recipe for `key`, in its order: fields in source order,
    /// each box freed after its contents.
    fn emitDirect(b: *const Book, g: *G.Graph, types: V.Types, key: Key, addr: G.Value) Error!void {
        const j = b.jobs.items[key];
        switch (j.recipe) {
            .empty => {},
            .string => try string(g, addr),
            .list => |run| try directRun(g, types, run, addr),
            .map => |m| {
                // The runner finishes the entry run before the table fields.
                try directRun(g, types, m.run, addr);
                try b.emitFields(g, types, m.fields, addr);
            },
            .optional => |child| if (child) |c| {
                const done = try when(g, try V.present(g, types, .{ .type = j.ty, .repr = .{ .object = .{ .address = addr } } }));
                try b.emitDirect(g, types, c, addr);
                close(g, done);
            },
            .result => |arms| {
                const tag = try V.read(g, .bool_, try V.sumTag(g, types, j.ty, addr));
                for (arms, 0..) |child, arm| if (child) |c| {
                    const done = try when(g, try cmp(g, .eq, tag, try g.emit(.bool_, .{ .iconst = arm })));
                    try b.emitDirect(g, types, c, addr);
                    close(g, done);
                };
            },
            .record => |fields| try b.emitFields(g, types, fields, addr),
            .variants => |arms| {
                const tag = try V.read(g, V.enum_tag, try V.sumTag(g, types, j.ty, addr));
                for (arms, 0..) |fields, arm| {
                    if (fields.len == 0) continue;
                    const done = try when(g, try cmp(g, .eq, tag, try g.emit(V.enum_tag, .{ .iconst = arm })));
                    try b.emitFields(g, types, fields, addr);
                    close(g, done);
                }
            },
            .gap, .contiguous => unreachable,
        }
    }

    fn emitFields(b: *const Book, g: *G.Graph, types: V.Types, fields: []const Field, addr: G.Value) Error!void {
        for (fields) |f| {
            const at = try f.member.address(g, addr);
            if (f.child) |c| try b.emitDirect(g, types, c, at);
            if (f.member.indirect) try V.free(g, at);
        }
    }
};

pub fn string(g: *G.Graph, addr: G.Value) Error!void {
    const done = try when(g, try hasStringAllocation(g, addr, try integer(g, 0)));
    try V.free(g, try V.read(g, .ptr, addr));
    close(g, done);
}

fn hasStringAllocation(g: *G.Graph, addr: G.Value, zero: G.Value) Error!G.Value {
    return cmp(g, .ne, try load(g, G.word, addr, V.string_cap_offset), zero);
}

fn directRun(g: *G.Graph, types: V.Types, run: Run, addr: G.Value) Error!void {
    std.debug.assert(run.child == null);
    const list = try V.itemAddress(g, addr, run.list_offset);
    const items = try load(g, .ptr, list, run.list.items.offset);
    try releaseRun(g, list, run.list, items, V.layout(types, run.list.item).?.bytes().size);
}

/// A list that never allocated has no items, and freeing them would be a call that does
/// nothing: most of a short-lived record's lists, such as an empty map's.
fn releaseRun(g: *G.Graph, list: G.Value, layout: V.List, items: G.Value, stride: u32) Error!void {
    const done = try when(g, try cmp(g, .ne, items, try g.emit(.ptr, .pnull)));
    const gap = try load(g, G.word, list, layout.gap.offset);
    const neg_gap = try arith(g, .sub, try integer(g, 0), gap);
    try V.free(g, try offset(g, items, neg_gap, stride));
    close(g, done);
}

const direct_depth = 4;
const direct_frees = 4;

/// Continue where `cond` holds; `close` joins the other edge after.
fn when(g: *G.Graph, cond: G.Value) Error!G.Block {
    const yes = try g.block();
    const done = try g.block();
    g.end(.{ .branch = .{ .cond = cond, .yes = yes, .no = done } });
    g.begin(yes);
    return done;
}

fn close(g: *G.Graph, done: G.Block) void {
    g.end(.{ .jump = .{ .to = done } });
    g.begin(done);
}

fn integer(g: *G.Graph, n: u64) Error!G.Value {
    return g.emit(G.word, .{ .iconst = n });
}

fn arith(g: *G.Graph, op: G.Arithmetic, lhs: G.Value, rhs: G.Value) Error!G.Value {
    return g.emit(G.word, .{ .arithmetic = .{ .op = op, .operands = .{ lhs, rhs } } });
}

fn shift(g: *G.Graph, op: G.Arithmetic, lhs: G.Value, rhs: G.Value) Error!G.Value {
    // Both shift amounts are below 64 by construction; the check cannot fail.
    const proof = try g.guard(.{ .unsigned_limit = .{ .value = rhs, .bound = 63 } }, .{ .file = "cleanup", .line = 0, .col = 0 });
    return g.emit(G.word, .{ .arithmetic = .{ .op = op, .operands = .{ lhs, rhs }, .checked_at = proof } });
}

fn cmp(g: *G.Graph, op: G.Comparison, lhs: G.Value, rhs: G.Value) Error!G.Value {
    return g.emit(.bool_, .{ .compare = .{ .op = op, .operands = .{ lhs, rhs } } });
}

fn call(g: *G.Graph, entry: G.Entry, args: []const G.Value) Error!void {
    var site: ?G.Site = if (g.shape.foreign) .{ .file = "main", .line = 0, .col = 0 } else g.drop_site orelse g.latest_site;
    if (site) |*at| at.untraced = true;
    try g.effect(.{ .call = .{ .callee = entry, .args = try g.a.dupe(G.Value, args), .site = site } });
}

// The stack stores {recipe, address, item index}. A list reschedules just
// the rest of its run, not every item. Only the unfinished path takes space.
const frame_bytes = 24;
const inline_frames = 16;
const buffer = 0;
const count = 8;
const capacity = 16;
const depth_offset = 24;
// A step returns its last child's code address and leaves the operands
// here. Null asks the runner to pop. Only earlier work needs stack space.
const next_addr = 32;
const next_item = 40;

fn offset(g: *G.Graph, base: G.Value, n: G.Value, stride: u32) Error!G.Value {
    return g.emit(.ptr, .{ .ptr_add = .{ base, try arith(g, .mul, n, try integer(g, stride)) } });
}

fn load(g: *G.Graph, ty: G.Ty, base: G.Value, at: u32) Error!G.Value {
    return V.read(g, ty, try V.itemAddress(g, base, at));
}

pub fn pushGraph(a: A, sanitize: G.Sanitizer) Error!G.Graph {
    const stack: G.Value = @fromBackingInt(0);
    const code: G.Value = @fromBackingInt(1);
    const addr: G.Value = @fromBackingInt(2);
    const item: G.Value = @fromBackingInt(3);
    const at: G.Value = @fromBackingInt(4);
    var g = try G.Graph.init(a, push_shape);
    g.sanitize = sanitize;
    const n = try load(&g, G.word, stack, count);
    const cap = try load(&g, G.word, stack, capacity);
    const current = try load(&g, .ptr, stack, buffer);
    const grow = try g.block();
    const ready = try g.block();
    g.end(.{ .branch = .{ .cond = try cmp(&g, .eq, n, cap), .yes = grow, .no = ready } });
    g.begin(grow);
    // The first buffer is private stack storage, not a realloc operand.
    const first = try g.block();
    const resize = try g.block();
    const next = try arith(&g, .mul, cap, try integer(&g, 2));
    // Runtime rejects overflow in next * frame_bytes; cap itself is bounded
    // by the size of its preceding successful allocation.
    try V.write(&g, try V.itemAddress(&g, stack, capacity), next);
    g.end(.{ .branch = .{ .cond = try cmp(&g, .eq, cap, try integer(&g, inline_frames)), .yes = first, .no = resize } });
    g.begin(first);
    const memory = try Walk.resizeStack(&g, try g.emit(.ptr, .pnull), next, frame_bytes, at);
    try g.effect(.{ .runtime_call = .{ .callee = .memmove, .args = try a.dupe(G.Value, &.{ memory, current, try integer(&g, frame_bytes * inline_frames) }) } });
    try V.write(&g, stack, memory);
    g.end(.{ .jump = .{ .to = ready } });
    g.begin(resize);
    try V.write(&g, stack, try Walk.resizeStack(&g, current, next, frame_bytes, at));
    g.end(.{ .jump = .{ .to = ready } });
    g.begin(ready);
    const frame = try offset(&g, try load(&g, .ptr, stack, buffer), n, frame_bytes);
    try V.write(&g, frame, code);
    try V.write(&g, try V.itemAddress(&g, frame, 8), addr);
    try V.write(&g, try V.itemAddress(&g, frame, 16), item);
    try V.write(&g, try V.itemAddress(&g, stack, count), try arith(&g, .add, n, try integer(&g, 1)));
    g.end(.{ .ret = null });
    return g;
}

const Work = struct { step: Step, addr: G.Value, item: G.Value };

const Runner = struct {
    g: *G.Graph,
    book: *const Book,
    types: V.Types,
    runner: G.Entry,
    stack: G.Value,
    addr: G.Value,
    item: G.Value,
    zero: G.Value,
    done: ?G.Block = null,
    self: Step,
    repeat: G.Block,
    std_depth: ?G.Value,
    pending: ?Work = null,
    pushed_self: bool = false,

    fn deferWork(r: *Runner, step: Step, addr: G.Value, item: G.Value) Error!void {
        try r.flush();
        r.pending = .{ .step = step, .addr = addr, .item = item };
    }

    /// Push the pending work, before an edge that leaves the arm for the stack.
    fn flush(r: *Runner) Error!void {
        const w = r.pending orelse return;
        r.pending = null;
        const g = r.g;
        if (w.step == r.self) r.pushed_self = true;
        const code = try g.emit(.ptr, .{ .entry_addr = w.step.entry(r.runner) });
        const n = try load(g, G.word, r.stack, count);
        const room = try g.block();
        const full = try g.block();
        const join = try g.block();
        g.end(.{ .branch = .{ .cond = try cmp(g, .eq, n, try load(g, G.word, r.stack, capacity)), .yes = full, .no = room } });
        g.begin(room);
        const frame = try offset(g, try load(g, .ptr, r.stack, buffer), n, frame_bytes);
        try V.write(g, frame, code);
        try V.write(g, try V.itemAddress(g, frame, 8), w.addr);
        try V.write(g, try V.itemAddress(g, frame, 16), w.item);
        try V.write(g, try V.itemAddress(g, r.stack, count), try arith(g, .add, n, try integer(g, 1)));
        g.end(.{ .jump = .{ .to = join } });
        g.begin(full);
        try call(g, @fromBackingInt(@backingInt(r.runner) + 1), &.{ r.stack, code, w.addr, w.item });
        g.end(.{ .jump = .{ .to = join } });
        g.begin(join);
    }

    fn exit(r: *Runner) Error!G.Block {
        if (r.done == null) r.done = try r.g.block();
        return r.done.?;
    }

    fn finish(r: *Runner) Error!void {
        const g = r.g;
        const w = r.pending orelse return g.end(.{ .jump = .{ .to = try r.exit() } });
        r.pending = null;
        if (w.step == r.self) return g.jumpWith(r.repeat, &.{ w.addr, w.item });
        try V.write(g, try V.itemAddress(g, r.stack, next_addr), w.addr);
        try V.write(g, try V.itemAddress(g, r.stack, next_item), w.item);
        g.end(.{ .ret = try g.emit(.ptr, .{ .entry_addr = w.step.entry(r.runner) }) });
    }

    fn fields(r: *Runner, fs: []const Field) Error!void {
        // The last scheduled child is the next to run. Keep source field
        // order, and release each box only after its entire cleanup: a box
        // whose contents point only to other boxes is released by its
        // contents' own work, once it has read them (`Book.detaches`).
        // A bounded prefix of plain leaves can run now, before any child
        // suspends. Never move a release across a box or a written cleanup.
        var frees: u32 = 0;
        var prefix: usize = 0;
        for (fs) |f| {
            if (f.member.indirect or !r.book.directChild(f.child, 0, &frees, false)) break;
            prefix += 1;
        }
        try r.book.emitFields(r.g, r.types, fs[0..prefix], r.addr);
        var reversed = std.mem.reverseIterator(fs[prefix..]);
        while (reversed.next()) |f| {
            const addr = try f.member.address(r.g, r.addr);
            if (f.member.indirect) if (f.child) |child| if (r.book.jobs.items[child].boxed) |boxed| {
                try r.deferWork(boxed, addr, r.zero);
                continue;
            };
            if (f.member.indirect) try r.deferWork(.release, addr, r.zero);
            if (f.child) |child| try r.deferWork(r.book.jobs.items[child].step, addr, r.zero);
        }
    }

    /// The fields of the active case; `release` frees the work's box after
    /// reading them, on every path.
    fn variants(r: *Runner, types: V.Types, ty: F.ValueTypeId, cases: []const []const Field, release: bool) Error!void {
        const tag = try V.read(r.g, V.enum_tag, try V.sumTag(r.g, types, ty, r.addr));
        for (cases, 0..) |fs, case| {
            if (fs.len == 0) continue;
            const other = try r.arm(tag, V.enum_tag, case);
            try r.fields(fs);
            if (release) try V.free(r.g, r.addr);
            try r.finish();
            r.g.begin(other);
        }
    }

    fn arm(r: *Runner, which: G.Value, lane: G.Ty, index: usize) Error!G.Block {
        const yes = try r.g.block();
        const no = try r.g.block();
        const tag = try r.g.emit(lane, .{ .iconst = index });
        r.g.end(.{ .branch = .{ .cond = try cmp(r.g, .eq, which, tag), .yes = yes, .no = no } });
        r.g.begin(yes);
        return no;
    }

    /// Schedule a single item and the tail. Array and item-run backing
    /// belong to the caller, so this doesn't release the backing storage.
    fn contiguous(r: *Runner, run: D.Run, child: Key) Error!void {
        const g = r.g;
        const pass = try g.block();
        g.end(.{ .branch = .{ .cond = try cmp(g, .lt, r.item, run.count), .yes = pass, .no = try r.exit() } });
        g.begin(pass);
        try r.deferWork(r.self, r.addr, try arith(g, .add, r.item, try integer(g, 1)));
        try r.deferWork(r.book.jobs.items[child].step, try run.item(g, r.item), r.zero);
    }

    fn runItems(r: *Runner, types: V.Types, run: Run) Error!void {
        const g = r.g;
        const list = try V.itemAddress(g, r.addr, run.list_offset);
        const items = try load(g, .ptr, list, run.list.items.offset);
        const stride = V.layout(types, run.list.item).?.bytes().size;
        if (run.child) |child| {
            const pass = try g.block();
            const done = try g.block();
            const len = if (run.live == .handle_slots) try load(g, G.word, r.addr, run.live.handle_slots.used) else try load(g, G.word, list, run.list.count.offset);
            g.end(.{ .branch = .{ .cond = try cmp(g, .lt, r.item, len), .yes = pass, .no = done } });
            g.begin(pass);
            const next = try arith(g, .add, r.item, try integer(g, 1));
            const item = try offset(g, items, r.item, stride);
            var value = item;
            // Dead entries need no child or suspension.
            const skip = if (run.live != .all) try g.block() else null;
            if (run.live == .table) {
                const table = run.live.table;
                const bits = try V.itemAddress(g, r.addr, table.dead_offset);
                const word = try shift(g, .shr, r.item, try integer(g, 6));
                const len_bits = try load(g, G.word, bits, table.dead.count.offset);
                const masked = try g.block();
                const live = try g.block();
                g.end(.{ .branch = .{ .cond = try cmp(g, .lt, word, len_bits), .yes = masked, .no = live } });
                g.begin(masked);
                const words = try load(g, .ptr, bits, table.dead.items.offset);
                const flags = try V.read(g, G.word, try offset(g, words, word, 8));
                const bit = try arith(g, .bit_and, r.item, try integer(g, 63));
                const mask = try shift(g, .shl, try integer(g, 1), bit);
                g.end(.{ .branch = .{ .cond = try cmp(g, .eq, try arith(g, .bit_and, flags, mask), r.zero), .yes = live, .no = skip.? } });
                g.begin(live);
            }
            if (run.live == .handle_slots) {
                const slot = run.live.handle_slots;
                const generation_ty = V.scalar(.u32).?;
                const generation = try load(g, generation_ty, item, slot.generation);
                const one = try g.emit(generation_ty, .{ .iconst = 1 });
                const odd = try g.emit(generation_ty, .{ .arithmetic = .{ .op = .bit_and, .operands = .{ generation, one } } });
                const live = try g.block();
                g.end(.{ .branch = .{ .cond = try cmp(g, .eq, odd, one), .yes = live, .no = skip.? } });
                g.begin(live);
                value = try V.itemAddress(g, item, slot.value);
            }
            // The same leaf expansion as at a call site, once in the loop
            // body. It cannot call a hook, so no std frame waits for it.
            var frees: u32 = 0;
            if (r.book.direct(child, 0, &frees, false)) {
                try r.book.emitDirect(g, types, child, value);
                try g.jumpWith(r.repeat, &.{ r.addr, next });
            } else {
                try r.deferWork(r.self, r.addr, next);
                if (r.std_depth) |depth| {
                    // List.cleanup calls List.clear. A table's cleanup calls
                    // drop_entries, which also calls List.clear when hole-free.
                    // HandleMap.cleanup calls HandleMap.clear.
                    const two = try integer(g, 2);
                    const frames = if (run.live == .table) extra: {
                        const table = run.live.table;
                        const holes = try load(g, G.word, r.addr, table.holes_offset);
                        const dense = try cmp(g, .eq, holes, r.zero);
                        break :extra try arith(g, .add, two, try g.emit(G.word, .{ .convert = dense }));
                    } else two;
                    try r.deferWork(.leave_std, r.addr, frames);
                    try adjustDepth(g, depth, .add, frames);
                }
                try r.deferWork(r.book.jobs.items[child].step, value, r.zero);
                try r.finish();
            }
            if (skip) |dead| {
                g.begin(dead);
                try g.jumpWith(r.repeat, &.{ r.addr, next });
            }
            g.begin(done);
        }
        try releaseRun(g, list, run.list, items, stride);
    }
};

fn adjustDepth(g: *G.Graph, depth: G.Value, op: G.Arithmetic, frames: G.Value) Error!void {
    try V.write(g, depth, try arith(g, op, try V.read(g, G.word, depth), frames));
}

fn traceCall(g: *G.Graph, callee: G.Runtime, args: []const G.Value) Error!void {
    try g.effect(.{ .runtime_call = .{ .callee = callee, .args = try g.a.dupe(G.Value, args) } });
}

/// Pop the next step and its operands. A step draining its own siblings
/// leaves a different step untouched for the dispatcher.
fn pop(g: *G.Graph, stack: G.Value, stop: G.Block, expected: ?G.Entry) Error![3]G.Value {
    const n = try load(g, G.word, stack, count);
    const peek = try g.block();
    g.end(.{ .branch = .{ .cond = try cmp(g, .eq, n, try integer(g, 0)), .yes = stop, .no = peek } });
    g.begin(peek);
    const tail = try arith(g, .sub, n, try integer(g, 1));
    const frame = try offset(g, try load(g, .ptr, stack, buffer), tail, frame_bytes);
    const code = try V.read(g, .ptr, frame);
    if (expected) |entry| {
        const take = try g.block();
        const self = try g.emit(.ptr, .{ .entry_addr = entry });
        g.end(.{ .branch = .{ .cond = try cmp(g, .eq, code, self), .yes = take, .no = stop } });
        g.begin(take);
    }
    try V.write(g, try V.itemAddress(g, stack, count), tail);
    return .{ code, try load(g, .ptr, frame, 8), try load(g, G.word, frame, 16) };
}

pub fn runnerGraph(a: A, sanitize: G.Sanitizer) Error!G.Graph {
    var g = try G.Graph.init(a, runner_shape);
    g.sanitize = sanitize;
    const stack = try V.slot(&g, .{ .size = 48, .alignment = 8 });
    const local_frames = try V.slot(&g, .{ .size = inline_frames * frame_bytes, .alignment = 8 });
    const zero = try integer(&g, 0);
    try V.write(&g, try V.itemAddress(&g, stack, depth_offset), zero);
    try V.write(&g, stack, local_frames);
    try V.write(&g, try V.itemAddress(&g, stack, count), zero);
    try V.write(&g, try V.itemAddress(&g, stack, capacity), try integer(&g, inline_frames));
    const head = try g.block();
    const done = try g.block();
    const dispatch = try g.blockWith(runner_shape.params);
    try g.jumpWith(dispatch, &.{ @fromBackingInt(0), @fromBackingInt(1), @fromBackingInt(2) });
    g.begin(head);
    const work = try pop(&g, stack, done, null);
    try g.jumpWith(dispatch, &work);

    g.begin(dispatch);
    const next = try g.emit(.ptr, .{ .call_indirect = .{ .code = g.param(dispatch, 0), .shape = step_shape, .args = try a.dupe(G.Value, &.{ stack, g.param(dispatch, 1), g.param(dispatch, 2) }), .site = null } });
    const child = try g.block();
    g.end(.{ .branch = .{ .cond = try cmp(&g, .eq, next, try g.emit(.ptr, .pnull)), .yes = head, .no = child } });
    g.begin(child);
    try g.jumpWith(dispatch, &.{ next, try load(&g, .ptr, stack, next_addr), try load(&g, G.word, stack, next_item) });
    g.begin(done);
    const frames = try load(&g, .ptr, stack, buffer);
    const release = try g.block();
    const leave = try g.block();
    g.end(.{ .branch = .{ .cond = try cmp(&g, .eq, frames, local_frames), .yes = leave, .no = release } });
    g.begin(release);
    try V.free(&g, frames);
    g.end(.{ .jump = .{ .to = leave } });
    g.begin(leave);
    g.end(.{ .ret = null });
    return g;
}

pub fn stepGraph(a: A, b: *const Book, index: usize, types: V.Types, entries: *const std.AutoHashMapUnmanaged(u32, G.Entry), runner: G.Entry, sanitize: G.Sanitizer, trace: bool) Error!G.Graph {
    var g = try G.Graph.init(a, step_shape);
    g.sanitize = sanitize;
    const stack: G.Value = @fromBackingInt(0);
    const zero = try integer(&g, 0);
    const depth = if (trace) try V.itemAddress(&g, stack, depth_offset) else null;
    const repeat = try g.blockWith(&.{ .ptr, G.word });
    try g.jumpWith(repeat, &.{ @fromBackingInt(1), @fromBackingInt(2) });
    g.begin(repeat);
    var r: Runner = .{ .g = &g, .book = b, .types = types, .runner = runner, .stack = stack, .addr = g.param(repeat, 0), .item = g.param(repeat, 1), .zero = zero, .self = @fromBackingInt(@intCast(index)), .repeat = repeat, .std_depth = depth };
    switch (b.steps.items[index].body) {
        .release => try V.free(&g, r.addr),
        .leave_std => if (depth) |d| try adjustDepth(&g, d, .sub, r.item),
        .boxed => |key| {
            const j = b.jobs.items[key];
            switch (j.recipe) {
                .record => |fields| try r.fields(fields),
                .variants => |cases| try r.variants(types, j.ty, cases, true),
                else => unreachable,
            }
            try V.free(&g, r.addr);
        },
        .drop => |key| {
            const j = b.jobs.items[key];
            const ty = j.ty;
            if (j.cleanup) |f| {
                const trace_run = if (trace) try V.slot(&g, .{ .size = @sizeOf(TraceRun), .alignment = @alignOf(TraceRun) }) else null;
                if (trace_run) |run| try traceCall(&g, .trace_enter_run, &.{ run, try V.read(&g, G.word, depth.?) });
                try call(&g, entries.get(f).?, &.{r.addr});
                if (trace_run) |run| try traceCall(&g, .trace_leave, &.{run});
            }
            switch (j.recipe) {
                .gap => unreachable,
                .empty => {},
                .string => {
                    const yes = try g.block();
                    g.end(.{ .branch = .{ .cond = try hasStringAllocation(&g, r.addr, zero), .yes = yes, .no = try r.exit() } });
                    g.begin(yes);
                    try V.free(&g, try V.read(&g, .ptr, r.addr));
                },
                .list => |run| try r.runItems(types, run),
                .contiguous => |run| try r.contiguous(try run.layout.project(&g, r.addr), run.child),
                .map => |m| {
                    // The suspended run resumes here. Only its final visit
                    // releases the backing and proceeds to the table fields.
                    try r.runItems(types, m.run);
                    try r.fields(m.fields);
                },
                .record => |fields| try r.fields(fields),
                .variants => |cases| try r.variants(types, ty, cases, false),
                .result => |cases| {
                    const tag = try V.read(&g, .bool_, try V.sumTag(&g, types, ty, r.addr));
                    for (cases, 0..) |child, case| if (child) |c| {
                        const other = try r.arm(tag, .bool_, case);
                        try r.deferWork(b.jobs.items[c].step, r.addr, zero);
                        try r.finish();
                        g.begin(other);
                    };
                },
                .optional => |child| if (child) |c| {
                    const present = try V.present(&g, types, .{ .type = ty, .repr = .{ .object = .{ .address = r.addr } } });
                    const yes = try g.block();
                    g.end(.{ .branch = .{ .cond = present, .yes = yes, .no = try r.exit() } });
                    g.begin(yes);
                    try r.deferWork(b.jobs.items[c].step, r.addr, zero);
                },
            }
        },
    }
    try r.finish();
    if (r.done) |done| {
        g.begin(done);
        // A branching tree would otherwise return and re-enter this step
        // through an indirect call for every saved sibling.
        if (r.pushed_self and b.steps.items[index].body == .boxed) {
            const leave = try g.block();
            const sibling = try pop(&g, stack, leave, r.self.entry(runner));
            try g.jumpWith(repeat, sibling[1..]);
            g.begin(leave);
        }
        g.end(.{ .ret = try g.emit(.ptr, .pnull) });
    }
    return g;
}
