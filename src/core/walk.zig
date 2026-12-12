//! Recursive value recipes. Display, equality, clone and hash plan one recipe
//! per type; a recipe that can reach itself (through an `indirect` box or a
//! run of items) is walked by one runner per operation with an explicit work
//! stack, so a value's depth never grows the native stack. Other recipes keep
//! their own entries and call the runner's entry for a recursive child.
//! The runner knows no types: each frame names its visit by code address.
const std = @import("std");
const G = @import("graph.zig");
const V = @import("values.zig");
const A = std.mem.Allocator;
const Error = A.Error;
const image = @import("../native/image.zig");
const TraceRun = @import("runtime.zig").TraceRun;

pub const Kind = enum { display, equal, clone, hash };
pub const scope = "core walk";

pub fn name(kind: Kind) image.Name {
    return .{ .scope = scope, .spelling = @tagName(kind) };
}

/// Planned recipes and the recipes each one reaches. A recipe is reserved
/// before its children are planned, so a back edge names it, with the
/// operation whose runner walks it. `settle` decides each strongly connected
/// component once: valid when every recipe it reaches was planned, recursive
/// when it reaches itself.
pub const Book = struct {
    nodes: std.ArrayList(Node) = .empty,
    trail: std.ArrayList(u32) = .empty,
    clock: u32 = 0,
    recursive_count: std.EnumArray(Kind, u32) = .initFill(0),

    const Node = struct {
        operation: Kind,
        children: []const u32 = &.{},
        planned: bool = false,
        state: enum { open, visiting, valid, invalid } = .open,
        recursive: bool = false,
        ordinal: u32 = undefined,
        order: u32 = 0,
        low: u32 = 0,
    };

    pub fn reserve(b: *Book, a: A, kind: Kind) Error!u32 {
        try b.nodes.append(a, .{ .operation = kind });
        return @intCast(b.nodes.items.len - 1);
    }

    /// `planned` is false where the recipe itself has no plan (a gap).
    pub fn define(b: *Book, id: u32, children: []const u32, planned: bool) void {
        b.nodes.items[id].children = children;
        b.nodes.items[id].planned = planned;
    }

    /// Call only once every recipe `id` reaches is defined: from a use site,
    /// never while a recipe's children are being planned.
    pub fn settle(b: *Book, a: A, id: u32) Error!bool {
        if (b.nodes.items[id].state == .open) try b.visit(a, id);
        return b.nodes.items[id].state == .valid;
    }

    pub fn recursive(b: *const Book, id: u32) bool {
        return b.nodes.items[id].recursive;
    }

    pub fn entry(b: *const Book, base: usize, id: u32) G.Entry {
        std.debug.assert(b.recursive(id));
        return @fromBackingInt(@intCast(base + b.nodes.items[id].ordinal));
    }

    pub fn anyRecursive(b: *const Book, kind: Kind) bool {
        return b.recursive_count.get(kind) != 0;
    }

    // Tarjan's components; recursion depth is bounded by the number of recipes.
    fn visit(b: *Book, a: A, id: u32) Error!void {
        b.clock += 1;
        const nodes = b.nodes.items;
        nodes[id].order = b.clock;
        nodes[id].low = b.clock;
        nodes[id].state = .visiting;
        try b.trail.append(a, id);
        for (nodes[id].children) |child| switch (nodes[child].state) {
            .open => {
                try b.visit(a, child);
                nodes[id].low = @min(nodes[id].low, nodes[child].low);
            },
            .visiting => nodes[id].low = @min(nodes[id].low, nodes[child].order),
            .valid, .invalid => {},
        };
        if (nodes[id].low != nodes[id].order) return;
        const start = std.mem.lastIndexOfScalar(u32, b.trail.items, id).?;
        const members = b.trail.items[start..];
        // A child still visiting is in this component: one below it on the
        // trail would have lowered this recipe's link.
        var valid = true;
        var self_edge = false;
        for (members) |m| {
            if (!nodes[m].planned) valid = false;
            for (nodes[m].children) |child| {
                if (child == m) self_edge = true;
                if (nodes[child].state == .invalid) valid = false;
            }
        }
        const recursive_ = members.len > 1 or self_edge;
        for (members) |m| {
            if (recursive_) b.recursive_count.getPtr(nodes[m].operation).* += 1;
            nodes[m].state = if (valid) .valid else .invalid;
            nodes[m].recursive = recursive_;
        }
        b.trail.shrinkRetainingCapacity(start);
    }
};

/// A frame is {recipe, first address, second word, item}: the second word is
/// the other operand's address, or in a hash walk the hash so far of the
/// recipe to resume; the item is a run's next index or the point to resume a
/// recipe at. A visit pushes at most two frames (where to resume, then the
/// child), so one capacity check per pop covers every push.
const frame_bytes = 32;
const inline_frames = 16;
const buffer = 0;
const count = 8;
const capacity = 16;
// The runner and its visits share the last hash, or the development trace's
// suspended frame count. A hash walk never counts frames.
const state = 24;

/// Grow a work stack. Pass null for its first heap allocation, not the address
/// of the inline frames (which the caller copies into the new buffer).
pub fn resizeStack(g: *G.Graph, heap: G.Value, n: G.Value, stride: u32, at: G.Value) Error!G.Value {
    return g.emit(.ptr, .{ .runtime_call = .{
        .callee = .walk_stack_resize,
        .args = try g.a.dupe(G.Value, &.{ heap, n, try word(g, stride), at }),
    } });
}

pub fn visitShape(kind: Kind) G.Shape {
    return .{ .params = if (kind == .hash) &.{ .ptr, .ptr, G.word, G.word } else &.{ .ptr, .ptr, .ptr, G.word }, .result = if (kind == .equal) .bool_ else null };
}

/// One runner per operation. A visit returns to this loop, even to resume
/// itself. Only an equality mismatch stops it before the stack is empty.
pub fn runnerGraph(a: A, kind: Kind, entry: G.Shape, sanitize: G.Sanitizer) Error!G.Graph {
    var graph = try G.Graph.init(a, try runnerShape(a, entry));
    const g = &graph;
    g.sanitize = sanitize;
    const second: G.Value = if (kind == .hash) try word(g, 0) else @fromBackingInt(2);
    const site: G.Value = @fromBackingInt(@as(u32, @intCast(g.shape.params.len)));
    const stack = try V.slot(g, .{ .size = 32, .alignment = 8 });
    const local = try V.slot(g, .{ .size = inline_frames * frame_bytes, .alignment = 8 });
    const head = try g.block();
    const done = try g.block();
    try V.write(g, try V.itemAddress(g, stack, state), try word(g, 0));
    try V.write(g, stack, local);
    try V.write(g, try V.itemAddress(g, stack, count), try word(g, 0));
    try V.write(g, try V.itemAddress(g, stack, capacity), try word(g, inline_frames));
    try push(g, stack, @fromBackingInt(0), @fromBackingInt(1), second, try word(g, 0));
    g.end(.{ .jump = .{ .to = head } });
    g.begin(head);
    const n = try load(g, G.word, stack, count);
    const pop = try g.block();
    g.end(.{ .branch = .{ .cond = try cmp(g, .eq, n, try word(g, 0)), .yes = done, .no = pop } });
    g.begin(pop);
    const cap = try load(g, G.word, stack, capacity);
    const grow = try g.block();
    const ready = try g.block();
    g.end(.{ .branch = .{ .cond = try cmp(g, .eq, n, cap), .yes = grow, .no = ready } });
    g.begin(grow);
    // The first buffer is the frame's own storage, not a realloc operand.
    const current = try load(g, .ptr, stack, buffer);
    const next = try arith(g, .mul, cap, try word(g, 2));
    try V.write(g, try V.itemAddress(g, stack, capacity), next);
    const first = try g.block();
    const resize = try g.block();
    g.end(.{ .branch = .{ .cond = try cmp(g, .eq, current, local), .yes = first, .no = resize } });
    g.begin(first);
    const memory = try resizeStack(g, try g.emit(.ptr, .pnull), next, frame_bytes, site);
    try g.effect(.{ .runtime_call = .{ .callee = .memmove, .args = try g.a.dupe(G.Value, &.{ memory, current, try word(g, inline_frames * frame_bytes) }) } });
    try V.write(g, stack, memory);
    g.end(.{ .jump = .{ .to = ready } });
    g.begin(resize);
    try V.write(g, stack, try resizeStack(g, current, next, frame_bytes, site));
    g.end(.{ .jump = .{ .to = ready } });
    g.begin(ready);
    const tail = try arith(g, .sub, n, try word(g, 1));
    try V.write(g, try V.itemAddress(g, stack, count), tail);
    const frame = try frameAt(g, try load(g, .ptr, stack, buffer), tail);
    const shape = visitShape(kind);
    const call: G.Op = .{ .call_indirect = .{
        .code = try V.read(g, .ptr, frame),
        .shape = shape,
        .site = null,
        .args = try a.dupe(G.Value, &.{ stack, try load(g, .ptr, frame, 8), try load(g, shape.params[2], frame, 16), try load(g, G.word, frame, 24) }),
    } };
    if (kind == .equal) {
        const equal = try g.emit(.bool_, call);
        const mismatch = try g.block();
        g.end(.{ .branch = .{ .cond = equal, .yes = head, .no = mismatch } });
        g.begin(mismatch);
        try release(g, stack, local);
        g.end(.{ .ret = equal });
    } else {
        try g.effect(call);
        g.end(.{ .jump = .{ .to = head } });
    }
    g.begin(done);
    try release(g, stack, local);
    const result = if (kind == .hash) try load(g, G.word, stack, state) else if (entry.result) |ty| try g.emit(ty, .{ .iconst = 1 }) else null;
    g.end(.{ .ret = result });
    return graph;
}

fn release(g: *G.Graph, stack: G.Value, local: G.Value) Error!void {
    const frames = try load(g, .ptr, stack, buffer);
    const heap = try g.block();
    const after = try g.block();
    g.end(.{ .branch = .{ .cond = try cmp(g, .eq, frames, local), .yes = after, .no = heap } });
    g.begin(heap);
    try V.free(g, frames);
    g.end(.{ .jump = .{ .to = after } });
    g.begin(after);
}

fn push(g: *G.Graph, stack: G.Value, recipe: G.Value, a: G.Value, b: G.Value, item: G.Value) Error!void {
    const n = try load(g, G.word, stack, count);
    const frame = try frameAt(g, try load(g, .ptr, stack, buffer), n);
    try V.write(g, frame, recipe);
    try V.write(g, try V.itemAddress(g, frame, 8), a);
    try V.write(g, try V.itemAddress(g, frame, 16), b);
    try V.write(g, try V.itemAddress(g, frame, 24), item);
    try V.write(g, try V.itemAddress(g, stack, count), try arith(g, .add, n, try word(g, 1)));
}

/// A hash so far and the hash of the child just walked.
pub const Folded = struct { acc: G.Value, child: G.Value };

/// One recipe's visit inside a runner. A recursive child ends the visit: the
/// frame to resume this recipe goes under the child's, so the child and all
/// it reaches finish first and members keep their order.
pub const Visit = struct {
    g: *G.Graph,
    base: usize,
    stack: G.Value = @fromBackingInt(0),
    first: G.Value = @fromBackingInt(1),
    second: G.Value = @fromBackingInt(2),
    cursor: G.Value = @fromBackingInt(3),
    site: G.Value = @fromBackingInt(4),
    result: ?G.Value,
    std_depth: ?G.Value,
    head: G.Block,
    dispatch: G.Block,
    book: *const Book,
    self: u32,
    resumes: std.ArrayList(G.Block) = .empty,
    start: G.Block,
    /// The hidden std calls this run stands for while suspended.
    run_frames: u32 = 0,

    /// Begins the visit's first block; the caller emits the recipe's body.
    pub fn begin(g: *G.Graph, base: usize, book: *const Book, self: u32, trace: bool) Error!Visit {
        const kind = book.nodes.items[self].operation;
        const cell = try V.itemAddress(g, @fromBackingInt(0), state);
        const v: Visit = .{ .g = g, .base = base, .book = book, .self = self, .result = if (kind == .hash) cell else null, .std_depth = if (trace and (kind == .equal or kind == .clone)) cell else null, .start = try g.block(), .dispatch = try g.block(), .head = try g.block() };
        g.end(.{ .jump = .{ .to = v.dispatch } });
        g.begin(v.start);
        return v;
    }

    fn code(v: *const Visit, id: u32) Error!G.Value {
        return v.g.emit(.ptr, .{ .entry_addr = v.book.entry(v.base, id) });
    }

    /// A child the runner walks rather than calls.
    pub fn walks(v: *const Visit, child: u32) bool {
        return v.book.recursive(child);
    }

    /// Walk `child` at the given addresses, then resume here.
    pub fn descend(v: *Visit, child: u32, a: G.Value, b: G.Value) Error!void {
        try v.suspendFor(v.second, child, a, b);
    }

    /// Hash `child` at `at`, keeping `acc`, this recipe's hash so far, in its
    /// frame; then resume here with both.
    pub fn fold(v: *Visit, child: u32, at: G.Value, acc: G.Value) Error!Folded {
        try v.suspendFor(acc, child, at, try word(v.g, 0));
        return .{ .acc = v.second, .child = try v.hashed() };
    }

    fn suspendFor(v: *Visit, keep: G.Value, child: u32, a: G.Value, b: G.Value) Error!void {
        const g = v.g;
        const after = try g.block();
        try v.resumes.append(g.a, after);
        try push(g, v.stack, try v.code(v.self), v.first, keep, try word(g, v.resumes.items.len));
        try push(g, v.stack, try v.code(child), a, b, try word(g, 0));
        g.end(.{ .jump = .{ .to = v.head } });
        g.begin(after);
    }

    /// A run's visit standing for `frames` hidden std calls (as `List<T> == List<T>`
    /// calls `[]T == []T`): they count while its frame waits under an item's.
    /// A visit at a nonzero item resumes the run, whose frames no longer wait.
    pub fn run(v: *Visit, frames: u32) Error!void {
        const depth = v.std_depth orelse return;
        if (frames == 0) return;
        v.run_frames = frames;
        const g = v.g;
        const resumed = try g.emit(G.word, .{ .convert = try cmp(g, .ne, v.cursor, try word(g, 0)) });
        try V.write(g, depth, try arith(g, .sub, try V.read(g, G.word, depth), try arith(g, .mul, resumed, try word(g, frames))));
    }

    /// A run keeps its next index in the frame instead of a resume point:
    /// walk `child`, then visit this run again at `next`.
    pub fn item(v: *Visit, child: u32, a: G.Value, b: G.Value, next: G.Value) Error!void {
        try v.itemKeeping(v.second, child, a, b, next);
    }

    /// A hashed run also keeps its hash so far; on the next visit it is the
    /// frame's second word and the item's hash is `hashed`.
    pub fn itemFold(v: *Visit, child: u32, at: G.Value, acc: G.Value, next: G.Value) Error!void {
        try v.itemKeeping(acc, child, at, try word(v.g, 0), next);
    }

    fn itemKeeping(v: *Visit, keep: G.Value, child: u32, a: G.Value, b: G.Value, next: G.Value) Error!void {
        const g = v.g;
        if (v.run_frames != 0) {
            const depth = v.std_depth.?;
            try V.write(g, depth, try arith(g, .add, try V.read(g, G.word, depth), try word(g, v.run_frames)));
        }
        try push(g, v.stack, try v.code(v.self), v.first, keep, next);
        try push(g, v.stack, try v.code(child), a, b, try word(g, 0));
        g.end(.{ .jump = .{ .to = v.head } });
    }

    /// The hash the last finished visit gave.
    pub fn hashed(v: *const Visit) Error!G.Value {
        return V.read(v.g, G.word, v.result.?);
    }

    /// Ends a hash visit with its hash; the walk goes on.
    pub fn give(v: *Visit, hash: G.Value) Error!void {
        const g = v.g;
        try V.write(g, v.result.?, hash);
        g.end(.{ .jump = .{ .to = v.head } });
    }

    /// Ends the visit's last open block, then dispatches its entry block to
    /// the start or to the point after each child.
    pub fn end(v: *Visit) Error!void {
        const g = v.g;
        if (g.current != null) g.end(.{ .jump = .{ .to = v.head } });
        g.begin(v.head);
        g.end(.{ .ret = if (g.shape.result) |ty| try g.emit(ty, .{ .iconst = 1 }) else null });
        g.begin(v.dispatch);
        for (v.resumes.items, 1..) |after, point| {
            const no = try g.block();
            g.end(.{ .branch = .{ .cond = try cmp(g, .eq, v.cursor, try word(g, point)), .yes = after, .no = no } });
            g.begin(no);
        }
        g.end(.{ .jump = .{ .to = v.start } });
    }
};

/// In development, links the hidden std calls a call out of a recipe runs
/// under as one counted frame: `own`, those of the run whose item it is
/// (zero outside development), and in a walk those its suspended runs stand
/// for. `unlinkStd` ends it after the call.
pub fn linkStd(g: *G.Graph, walk: ?*const Visit, own: u32) Error!?G.Value {
    const depth = if (walk) |v| v.std_depth else null;
    if (depth == null and own == 0) return null;
    const at = try V.slot(g, .{ .size = @sizeOf(TraceRun), .alignment = @alignOf(TraceRun) });
    var frames = try word(g, own);
    if (depth) |d| frames = try arith(g, .add, try V.read(g, G.word, d), frames);
    try g.effect(.{ .runtime_call = .{ .callee = .trace_enter_run, .args = try g.a.dupe(G.Value, &.{ at, frames }) } });
    return at;
}

pub fn unlinkStd(g: *G.Graph, link: ?G.Value) Error!void {
    const at = link orelse return;
    try g.effect(.{ .runtime_call = .{ .callee = .trace_leave, .args = try g.a.dupe(G.Value, &.{at}) } });
}

/// A recursive recipe's own entry: run the walk from it.
pub fn stub(a: A, shape: G.Shape, runner: G.Entry, recipe: G.Entry, sanitize: G.Sanitizer) Error!G.Graph {
    var g = try G.Graph.init(a, shape);
    g.sanitize = sanitize;
    const args = try a.alloc(G.Value, shape.params.len + 1);
    args[0] = try g.emit(.ptr, .{ .entry_addr = recipe });
    for (args[1..], 0..) |*arg, i| arg.* = @fromBackingInt(@as(u32, @intCast(i)));
    const result = if (shape.result) |ty|
        try g.emit(ty, .{ .call = .{ .callee = runner, .args = args, .site = null } })
    else blk: {
        try g.effect(.{ .call = .{ .callee = runner, .args = args, .site = null } });
        break :blk null;
    };
    g.end(.{ .ret = result });
    return g;
}

/// The runner's own shape: the recipe, then the entry's parameters.
pub fn runnerShape(a: A, entry: G.Shape) Error!G.Shape {
    const params = try a.alloc(G.Ty, entry.params.len + 1);
    params[0] = .ptr;
    @memcpy(params[1..], entry.params);
    return .{ .params = params, .result = entry.result };
}

fn word(g: *G.Graph, n: u64) Error!G.Value {
    return g.emit(G.word, .{ .iconst = n });
}

fn arith(g: *G.Graph, op: G.Arithmetic, lhs: G.Value, rhs: G.Value) Error!G.Value {
    return g.emit(G.word, .{ .arithmetic = .{ .op = op, .operands = .{ lhs, rhs } } });
}

fn cmp(g: *G.Graph, op: G.Comparison, lhs: G.Value, rhs: G.Value) Error!G.Value {
    return g.emit(.bool_, .{ .compare = .{ .op = op, .operands = .{ lhs, rhs } } });
}

fn load(g: *G.Graph, ty: G.Ty, base: G.Value, at: u32) Error!G.Value {
    return V.read(g, ty, try V.itemAddress(g, base, at));
}

fn frameAt(g: *G.Graph, frames: G.Value, n: G.Value) Error!G.Value {
    return g.emit(.ptr, .{ .ptr_add = .{ frames, try arith(g, .mul, n, try word(g, frame_bytes)) } });
}
