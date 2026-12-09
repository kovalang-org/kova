//! Recursive value recipes. Display, equality, clone and hash plan one recipe
//! per type; a recipe that can reach itself (through an `indirect` box or a
//! run of items) is walked by one runner per operation with an explicit work
//! stack, so a value's depth never grows the native stack. Other recipes keep
//! their own entries and call the runner's entry for a recursive child.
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

/// Grow a work stack. Pass null for its first heap allocation, not the address
/// of the inline frames (which the caller copies into the new buffer).
pub fn resizeStack(g: *G.Graph, heap: G.Value, n: G.Value, stride: u32, at: G.Value) Error!G.Value {
    return g.emit(.ptr, .{ .runtime_call = .{
        .callee = .walk_stack_resize,
        .args = try g.a.dupe(G.Value, &.{ heap, n, try word(g, stride), at }),
    } });
}

pub const Runner = struct {
    g: *G.Graph,
    stack: G.Value,
    local: G.Value,
    head: G.Block,
    done: G.Block,
    /// The inherited call site, for allocation faults.
    site: G.Value,
    /// In a hash walk, where a finished visit leaves its hash.
    result: ?G.Value = null,
    recipe: G.Value = undefined,
    a: G.Value = undefined,
    b: G.Value = undefined,
    item: G.Value = undefined,
    /// In development, the hidden std calls the suspended runs stand for,
    /// and the counted frame that links them around a call out of the walk.
    std_depth: ?G.Value = null,
    std_link: ?G.Value = null,

    /// Seeds the stack with the requested recipe and leaves the graph in the
    /// block that dispatches on each popped frame.
    pub fn begin(g: *G.Graph, kind: Kind, recipe: G.Value, a: G.Value, b: G.Value, site: G.Value, trace: bool) Error!Runner {
        var r: Runner = .{
            .g = g,
            .stack = try V.slot(g, .{ .size = 24, .alignment = 8 }),
            .local = try V.slot(g, .{ .size = inline_frames * frame_bytes, .alignment = 8 }),
            .head = try g.block(),
            .done = try g.block(),
            .site = site,
            .result = if (kind == .hash) try V.slot(g, .{ .size = 8, .alignment = 8 }) else null,
        };
        if (trace) {
            r.std_depth = try V.slot(g, .{ .size = 8, .alignment = 8 });
            r.std_link = try V.slot(g, .{ .size = @sizeOf(TraceRun), .alignment = @alignOf(TraceRun) });
            try V.write(g, r.std_depth.?, try word(g, 0));
        }
        try V.write(g, r.stack, r.local);
        try V.write(g, try V.itemAddress(g, r.stack, count), try word(g, 0));
        try V.write(g, try V.itemAddress(g, r.stack, capacity), try word(g, inline_frames));
        try r.push(recipe, a, b, try word(g, 0));
        g.end(.{ .jump = .{ .to = r.head } });
        g.begin(r.head);
        const n = try load(g, G.word, r.stack, count);
        const pop = try g.block();
        g.end(.{ .branch = .{ .cond = try cmp(g, .eq, n, try word(g, 0)), .yes = r.done, .no = pop } });
        g.begin(pop);
        const cap = try load(g, G.word, r.stack, capacity);
        const grow = try g.block();
        const ready = try g.block();
        g.end(.{ .branch = .{ .cond = try cmp(g, .eq, n, cap), .yes = grow, .no = ready } });
        g.begin(grow);
        // The first buffer is the frame's own storage, not a realloc operand.
        const current = try load(g, .ptr, r.stack, buffer);
        const next = try arith(g, .mul, cap, try word(g, 2));
        try V.write(g, try V.itemAddress(g, r.stack, capacity), next);
        const first = try g.block();
        const resize = try g.block();
        g.end(.{ .branch = .{ .cond = try cmp(g, .eq, current, r.local), .yes = first, .no = resize } });
        g.begin(first);
        const memory = try resizeStack(g, try g.emit(.ptr, .pnull), next, frame_bytes, site);
        try g.effect(.{ .runtime_call = .{ .callee = .memmove, .args = try g.a.dupe(G.Value, &.{ memory, current, try word(g, inline_frames * frame_bytes) }) } });
        try V.write(g, r.stack, memory);
        g.end(.{ .jump = .{ .to = ready } });
        g.begin(resize);
        try V.write(g, r.stack, try resizeStack(g, current, next, frame_bytes, site));
        g.end(.{ .jump = .{ .to = ready } });
        g.begin(ready);
        const tail = try arith(g, .sub, n, try word(g, 1));
        try V.write(g, try V.itemAddress(g, r.stack, count), tail);
        const frame = try frameAt(g, try load(g, .ptr, r.stack, buffer), tail);
        r.recipe = try V.read(g, G.word, frame);
        r.a = try load(g, .ptr, frame, 8);
        r.b = try load(g, if (kind == .hash) G.word else .ptr, frame, 16);
        r.item = try load(g, G.word, frame, 24);
        return r;
    }

    fn push(r: Runner, recipe: G.Value, a: G.Value, b: G.Value, item: G.Value) Error!void {
        const g = r.g;
        const n = try load(g, G.word, r.stack, count);
        const frame = try frameAt(g, try load(g, .ptr, r.stack, buffer), n);
        try V.write(g, frame, recipe);
        try V.write(g, try V.itemAddress(g, frame, 8), a);
        try V.write(g, try V.itemAddress(g, frame, 16), b);
        try V.write(g, try V.itemAddress(g, frame, 24), item);
        try V.write(g, try V.itemAddress(g, r.stack, count), try arith(g, .add, n, try word(g, 1)));
    }

    /// Ends the current dispatch test: `visit` is where `recipe`'s visit
    /// enters, `other` tests the next recipe. Neither block is begun.
    pub fn arm(r: Runner, recipe: u32) Error!struct { visit: G.Block, other: G.Block } {
        const g = r.g;
        const visit = try g.block();
        const other = try g.block();
        g.end(.{ .branch = .{ .cond = try cmp(g, .eq, r.recipe, try word(g, recipe)), .yes = visit, .no = other } });
        return .{ .visit = visit, .other = other };
    }

    /// No recipe matched: the stack holds only planned recipes.
    pub fn close(r: Runner) void {
        r.g.end(.{ .panic = .{ .site = .{ .file = "walk", .line = 0, .col = 0 }, .reason = .{ .message = "invalid walk recipe" } } });
    }

    /// Frees a grown stack. The graph continues after it.
    pub fn release(r: Runner) Error!void {
        const g = r.g;
        const frames = try load(g, .ptr, r.stack, buffer);
        const heap = try g.block();
        const after = try g.block();
        g.end(.{ .branch = .{ .cond = try cmp(g, .eq, frames, r.local), .yes = after, .no = heap } });
        g.begin(heap);
        try V.free(g, frames);
        g.end(.{ .jump = .{ .to = after } });
        g.begin(after);
    }

    /// The empty stack: release it; the caller returns.
    pub fn finish(r: Runner) Error!void {
        r.g.begin(r.done);
        try r.release();
    }
};

/// A hash so far and the hash of the child just walked.
pub const Folded = struct { acc: G.Value, child: G.Value };

/// One recipe's visit inside a runner. A recursive child ends the visit: the
/// frame to resume this recipe goes under the child's, so the child and all
/// it reaches finish first and members keep their order.
pub const Visit = struct {
    runner: *const Runner,
    book: *const Book,
    self: u32,
    resumes: std.ArrayList(G.Block) = .empty,
    start: G.Block,
    /// The hidden std calls this run stands for while suspended.
    run_frames: u32 = 0,

    /// Begins the visit's first block; the caller emits the recipe's body.
    pub fn begin(runner: *const Runner, book: *const Book, self: u32) Error!Visit {
        const v: Visit = .{ .runner = runner, .book = book, .self = self, .start = try runner.g.block() };
        runner.g.begin(v.start);
        return v;
    }

    /// A child the runner walks rather than calls.
    pub fn walks(v: *const Visit, child: u32) bool {
        return v.book.recursive(child);
    }

    /// Walk `child` at the given addresses, then resume here.
    pub fn descend(v: *Visit, child: u32, a: G.Value, b: G.Value) Error!void {
        try v.suspendFor(v.runner.b, child, a, b);
    }

    /// Hash `child` at `at`, keeping `acc`, this recipe's hash so far, in its
    /// frame; then resume here with both.
    pub fn fold(v: *Visit, child: u32, at: G.Value, acc: G.Value) Error!Folded {
        try v.suspendFor(acc, child, at, try word(v.runner.g, 0));
        return .{ .acc = v.runner.b, .child = try v.hashed() };
    }

    fn suspendFor(v: *Visit, keep: G.Value, child: u32, a: G.Value, b: G.Value) Error!void {
        const g = v.runner.g;
        const after = try g.block();
        try v.resumes.append(g.a, after);
        try v.runner.push(try word(g, v.self), v.runner.a, keep, try word(g, v.resumes.items.len));
        try v.runner.push(try word(g, child), a, b, try word(g, 0));
        g.end(.{ .jump = .{ .to = v.runner.head } });
        g.begin(after);
    }

    /// A run's visit standing for `frames` hidden std calls (as `List<T> == List<T>`
    /// calls `[]T == []T`): they count while its frame waits under an item's.
    /// A visit at a nonzero item resumes the run, whose frames no longer wait.
    pub fn run(v: *Visit, frames: u32) Error!void {
        const depth = v.runner.std_depth orelse return;
        if (frames == 0) return;
        v.run_frames = frames;
        const g = v.runner.g;
        const resumed = try g.emit(G.word, .{ .convert = try cmp(g, .ne, v.runner.item, try word(g, 0)) });
        try V.write(g, depth, try arith(g, .sub, try V.read(g, G.word, depth), try arith(g, .mul, resumed, try word(g, frames))));
    }

    /// A run keeps its next index in the frame instead of a resume point:
    /// walk `child`, then visit this run again at `next`.
    pub fn item(v: *Visit, child: u32, a: G.Value, b: G.Value, next: G.Value) Error!void {
        try v.itemKeeping(v.runner.b, child, a, b, next);
    }

    /// A hashed run also keeps its hash so far; on the next visit it is the
    /// frame's second word and the item's hash is `hashed`.
    pub fn itemFold(v: *Visit, child: u32, at: G.Value, acc: G.Value, next: G.Value) Error!void {
        try v.itemKeeping(acc, child, at, try word(v.runner.g, 0), next);
    }

    fn itemKeeping(v: *Visit, keep: G.Value, child: u32, a: G.Value, b: G.Value, next: G.Value) Error!void {
        const g = v.runner.g;
        if (v.run_frames != 0) {
            const depth = v.runner.std_depth.?;
            try V.write(g, depth, try arith(g, .add, try V.read(g, G.word, depth), try word(g, v.run_frames)));
        }
        try v.runner.push(try word(g, v.self), v.runner.a, keep, next);
        try v.runner.push(try word(g, child), a, b, try word(g, 0));
        g.end(.{ .jump = .{ .to = v.runner.head } });
    }

    /// The hash the last finished visit gave.
    pub fn hashed(v: *const Visit) Error!G.Value {
        return V.read(v.runner.g, G.word, v.runner.result.?);
    }

    /// Ends a hash visit with its hash; the walk goes on.
    pub fn give(v: *Visit, hash: G.Value) Error!void {
        const g = v.runner.g;
        try V.write(g, v.runner.result.?, hash);
        g.end(.{ .jump = .{ .to = v.runner.head } });
    }

    /// Leaves the whole walk early with `result`.
    pub fn leave(v: *Visit, result: ?G.Value) Error!void {
        try v.runner.release();
        v.runner.g.end(.{ .ret = result });
    }

    /// Ends the visit's last open block, then dispatches its entry block to
    /// the start or to the point after each child.
    pub fn end(v: *Visit, entry: G.Block) Error!void {
        const g = v.runner.g;
        if (g.current != null) g.end(.{ .jump = .{ .to = v.runner.head } });
        g.begin(entry);
        for (v.resumes.items, 1..) |after, point| {
            const no = try g.block();
            g.end(.{ .branch = .{ .cond = try cmp(g, .eq, v.runner.item, try word(g, point)), .yes = after, .no = no } });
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
    const r: ?*const Runner = if (walk) |v| v.runner else null;
    const link = if (r) |runner| runner.std_link else null;
    if (link == null and own == 0) return null;
    const at = link orelse try V.slot(g, .{ .size = @sizeOf(TraceRun), .alignment = @alignOf(TraceRun) });
    var frames = try word(g, own);
    if (link != null) frames = try arith(g, .add, try V.read(g, G.word, r.?.std_depth.?), frames);
    try g.effect(.{ .runtime_call = .{ .callee = .trace_enter_run, .args = try g.a.dupe(G.Value, &.{ at, frames }) } });
    return at;
}

pub fn unlinkStd(g: *G.Graph, link: ?G.Value) Error!void {
    const at = link orelse return;
    try g.effect(.{ .runtime_call = .{ .callee = .trace_leave, .args = try g.a.dupe(G.Value, &.{at}) } });
}

/// The runner of one operation. `entry` is its recipes' entry shape: two
/// addresses (output and input, or two operands) and an optional result that
/// an emptied stack sets to true, or for hash one address and the hash the
/// last visit gave. `visitor.visit(*Visit, id)` emits a recipe's body for
/// each recursive recipe of `kind`. `trace` counts the hidden std frames of
/// suspended runs, for equality and clone in development.
pub fn runnerGraph(a: A, kind: Kind, entry: G.Shape, book: *const Book, sanitize: G.Sanitizer, trace: bool, visitor: anytype) Error!G.Graph {
    const params = entry.params.len;
    std.debug.assert(params == @as(usize, if (kind == .hash) 1 else 2));
    var g = try G.Graph.init(a, try runnerShape(a, entry));
    g.sanitize = sanitize;
    const second: G.Value = if (params == 2) @fromBackingInt(2) else try word(&g, 0);
    const r = try Runner.begin(&g, kind, @fromBackingInt(0), @fromBackingInt(1), second, @fromBackingInt(@as(u32, @intCast(params + 1))), trace);
    for (book.nodes.items, 0..) |n, i| {
        const id: u32 = @intCast(i);
        if (!n.recursive or n.operation != kind) continue;
        const arm = try r.arm(id);
        var v = try Visit.begin(&r, book, id);
        try visitor.visit(&v, id);
        try v.end(arm.visit);
        g.begin(arm.other);
    }
    r.close();
    try r.finish();
    const result = if (r.result) |cell| try V.read(&g, G.word, cell) else if (entry.result) |ty| try g.emit(ty, .{ .iconst = 1 }) else null;
    g.end(.{ .ret = result });
    return g;
}

/// A recursive recipe's own entry: run the walk from it.
pub fn stub(a: A, shape: G.Shape, runner: G.Entry, recipe: u32, sanitize: G.Sanitizer) Error!G.Graph {
    var g = try G.Graph.init(a, shape);
    g.sanitize = sanitize;
    const args = try a.alloc(G.Value, shape.params.len + 1);
    args[0] = try word(&g, recipe);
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
    params[0] = G.word;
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
