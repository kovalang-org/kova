//! Translate checked computations once. Boundary operations consume only typed values.
const declAt = @import("../checked.zig").declAt;
const Task = @import("task_record.zig");
const std = @import("std");
const C = @import("../checked.zig");
const F = @import("../facts.zig");
const G = @import("graph.zig");
const abi = @import("abi.zig");
const V = @import("values.zig");
const D = @import("descriptor.zig");
const Intrinsic = @import("intrinsic.zig");
const Text = @import("text.zig");
const W = @import("witness.zig");
const plan = @import("plan.zig");
const Parts = @import("parts.zig");
const roots = @import("roots.zig");
const Cursor = @import("occurrence.zig").Cursor;
const audit = @import("action_audit.zig");
const Error = std.mem.Allocator.Error;

fn requiredFacts(facts: ?*const F.Body) *const F.Body {
    return facts orelse @panic("internal compiler error: admitted core body has no facts");
}

pub fn body(a: std.mem.Allocator, rows: *G.Graph.Rows, p: *const plan.Plan, entry: plan.Entry) !G.Graph {
    const observation = try @import("../result_hashes.zig").watch(.{ .function = entry.function }, "lower");
    defer if (observation) |watcher| watcher.end();
    if (try @import("handoff.zig").body(a, p, entry)) |g| return g;
    if (entry.intrinsic) |recipe| return Intrinsic.body(a, p.module.typeDecls(), entry.shape.?, entry.result, recipe, p.sanitizer, p.checks);
    if (entry.os) |recipe| {
        const channel = @import("channel.zig");
        if (channel.binding(recipe)) |primitive| return channel.body(a, recipe, primitive);
        const proto = entry.shape.?;
        var g = try G.Graph.init(a, proto);
        g.sanitize = p.sanitizer;
        g.checks = p.checks;
        const inherited: G.Value = @fromBackingInt(@intCast(proto.params.len));
        if (recipe == .string_append or recipe == .string_push) {
            try stringGrow(&g, recipe, inherited);
            return g;
        }
        const data: G.Value = @fromBackingInt(2);
        const args = switch (recipe) {
            .find_byte, .find, .find_last => find: {
                const first: G.Value = @fromBackingInt(0);
                const other: G.Value = @fromBackingInt(1);
                // The private entry transports slices by address. The runtime
                // binding takes the checked u8 run as pointer and count lanes.
                const args = .{ try V.read(&g, .ptr, first), try V.read(&g, G.word, try V.itemAddress(&g, first, 8)) };
                break :find if (recipe == .find_byte)
                    try a.dupe(G.Value, &(args ++ .{ other, inherited }))
                else
                    try a.dupe(G.Value, &(args ++ .{ try V.read(&g, .ptr, other), try V.read(&g, G.word, try V.itemAddress(&g, other, 8)), inherited }));
            },
            // The text as pointer and count lanes, as the searches pass it; the rest as they are.
            .regex_skip, .regex_skip_back => skip: {
                const text: G.Value = @fromBackingInt(0);
                const lanes = .{ try V.read(&g, .ptr, text), try V.read(&g, G.word, try V.itemAddress(&g, text, 8)) };
                const rest = [_]G.Value{ @fromBackingInt(1), @fromBackingInt(2), @fromBackingInt(3), inherited };
                break :skip try a.dupe(G.Value, &(lanes ++ rest));
            },
            .append_hex_byte => try a.dupe(G.Value, &.{ @fromBackingInt(0), @fromBackingInt(1) }),
            // The seed is a pure read: no site, so every read in a body is the same operation.
            .hash_seed => &.{},
            // Keyed by the seed, which the runtime reads itself: a load, not a call.
            .hash_bytes => try a.dupe(G.Value, &.{ try V.read(&g, .ptr, @fromBackingInt(0)), try V.read(&g, G.word, try V.itemAddress(&g, @fromBackingInt(0), 8)) }),
            .next_id, .stop_new, .mutex_new, .rwmutex_new => try a.dupe(G.Value, &.{inherited}),
            .mutex_free, .rwmutex_free, .stopped, .os_real, .stop_request, .stop_requested, .stop_drop, .stop_hold, .sim_turn, .task_thread, .task_pool, .cpu_parallelism => try a.dupe(G.Value, &.{ @fromBackingInt(0), inherited }),
            .until => try a.dupe(G.Value, &.{ @fromBackingInt(0), @fromBackingInt(1), @fromBackingInt(2), inherited }),
            .stop_on, .stop_after, .sim_start => try a.dupe(G.Value, &.{ @fromBackingInt(0), @fromBackingInt(1), inherited }),
            .print_write, .sim_write => try a.dupe(G.Value, &.{
                @fromBackingInt(0),                                     @fromBackingInt(1), try V.read(&g, .ptr, data),
                try V.read(&g, G.word, try V.itemAddress(&g, data, 8)), inherited,
            }),
            else => forwarded: {
                std.debug.assert(@import("os.zig").binding(recipe) != null);
                const lanes = try a.alloc(G.Value, proto.params.len + 1);
                for (lanes, 0..) |*lane, i| lane.* = @fromBackingInt(@intCast(i));
                break :forwarded lanes;
            },
        };
        const op: G.Op = .{ .runtime_call = .{ .callee = recipe, .args = args } };
        if (proto.result) |result| g.end(.{ .ret = try g.emit(result, op) }) else {
            try g.effect(op);
            g.end(.{ .ret = null });
        }
        return g;
    }
    if (entry.dispatch_slot) |slot| return W.dispatch(a, entry.shape.?, @intFromBool(entry.result_home), slot, p.sanitizer);
    if (entry.display_word) |word| return W.formatDispatch(a, word, p.sanitizer);
    if (entry.checked_math) |op| {
        var g = try G.Graph.init(a, entry.shape.?);
        const operands: G.Pair = .{ @fromBackingInt(1), @fromBackingInt(2) };
        const predicate: G.Check = if (op == .div) .{ .nonzero = operands[1] } else .{ .fits = .{ .op = op, .operands = operands } };
        const value = try V.optionalLane(&g, p.module.typeDecls(), entry.result, .{ .check = predicate }, .{ .arithmetic = .{ .op = op, .operands = operands } });
        try V.install(&g, p.module.typeDecls(), entry.result, @fromBackingInt(0), .{ .type = entry.result, .repr = .{ .object = value } });
        g.end(.{ .ret = null });
        return g;
    }
    if (entry.heap_check) |recipe| return recipe.body(a, entry.shape.?, p.sanitizer);
    std.debug.assert(entry.summary == null);
    return declaration(a, rows, p, entry, p.module.functionAt(entry.function).body);
}

pub fn declaration(a: std.mem.Allocator, rows: *G.Graph.Rows, p: *const plan.Plan, entry: plan.Entry, source: C.Body) !G.Graph {
    const f = p.module.functionAt(entry.function).*;
    const facts = requiredFacts(source.facts);
    var t = try Translate.init(a, rows, p, entry.function, facts, entry.shape.?, null);
    errdefer rows.recycle(&t.g);
    t.skipCaptureOperands(source.anons);
    t.g.trace = try t.declarationTrace();
    try t.parameters(if (entry.result_home) 1 else 0, null);
    if (f.reader_read != null) {
        const buf = facts.binding(facts.formal(1)).type;
        t.reader_buffer = try D.layout(p.module.typeDecls(), buf).?.project(&t.g, @fromBackingInt(2));
    }
    if (entry.yielded) |item| {
        const code: G.Value = @fromBackingInt(@intCast(entry.shape.?.params.len - 2));
        const stop = try t.storage(1, 1);
        try t.write(stop, try t.status(0));
        t.producer = .{ .code = code, .context = @fromBackingInt(@backingInt(code) + 1), .stop = stop, .item = item };
    }
    if (entry.result_home) t.output = @fromBackingInt(0);
    try t.stmts(source.stmts);
    if (source.end) |end| t.g.drop_site = Translate.site(end);
    if (t.g.current != null) {
        try t.actions(.root, .scope_end);
        if (t.producer != null) try t.endStatus(0) else {
            if (t.g.shape.result != null) @panic("core: missing return");
            t.g.end(.{ .ret = null });
        }
    } else t.noFallthrough(.root, .scope_end);
    return t.finishBody();
}

/// `String.append` and `push` write in place when the bytes and the NUL after
/// them fit the room an owned string already has, and call the runtime only to
/// grow or to copy a literal or a view (capacity 0) to the heap. Inlined, a
/// literal's length is a constant and its copy a few loads and stores. The
/// runtime takes the text as its bytes and count, the lanes already read, so
/// a caller's literal or view needs no descriptor in memory: promotion keeps
/// it in values on both paths.
fn stringGrow(g: *G.Graph, recipe: G.Runtime, site: G.Value) Error!void {
    const s: G.Value = @fromBackingInt(0);
    const arg: G.Value = @fromBackingInt(1);
    const len = try V.read(g, G.word, try V.itemAddress(g, s, 8));
    const cap = try V.read(g, G.word, try V.itemAddress(g, s, 16));
    const n = if (recipe == .string_push) try g.emit(G.word, .{ .iconst = 1 }) else try V.read(g, G.word, try V.itemAddress(g, arg, 8));
    // Read beside the length, where a literal's stores reach both reads.
    const from = if (recipe == .string_push) arg else try V.read(g, .ptr, arg);
    // Neither length can reach half the address space, so the sum doesn't wrap;
    // `end < cap` is false for capacity 0.
    const end = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ len, n } } });
    const fits = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ end, cap } } });
    const fast = try g.block();
    const slow = try g.block();
    const done = try g.block();
    g.end(.{ .branch = .{ .cond = fits, .yes = fast, .no = slow } });
    g.begin(fast);
    const bytes = try V.read(g, .ptr, s);
    const at = try g.emit(.ptr, .{ .ptr_add = .{ bytes, len } });
    if (recipe == .string_push) try V.write(g, at, arg) else {
        try g.effect(.{ .runtime_call = .{ .callee = .memmove, .args = try g.a.dupe(G.Value, &.{ at, from, n }) } });
    }
    try V.write(g, try V.itemAddress(g, s, 8), end);
    const nul = try g.emit(.ptr, .{ .ptr_add = .{ bytes, end } });
    try V.write(g, nul, try g.emit(G.status, .{ .iconst = 0 }));
    g.end(.{ .jump = .{ .to = done, .args = &.{} } });
    g.begin(slow);
    const args: []const G.Value = if (recipe == .string_push) &.{ s, arg, site } else &.{ s, from, n, site };
    try g.effect(.{ .runtime_call = .{ .callee = recipe, .args = try g.a.dupe(G.Value, args) } });
    g.end(.{ .jump = .{ .to = done, .args = &.{} } });
    g.begin(done);
    g.end(.{ .ret = null });
}

/// The context holds addresses of binding cells, not arbitrary values: a
/// snapshot has a distinct caller-owned cell of its checked layout; a shared
/// or forwarded capture keeps the original cell (and its ownership state).
const PassContext = struct {
    base: G.Value,
    offset: u64 = 0,

    fn field(c: *PassContext, t: *Translate) Error!G.Value {
        defer c.offset += 8;
        return V.itemAddress(&t.g, c.base, c.offset);
    }

    fn load(c: *PassContext, t: *Translate, ty: G.Ty) Error!G.Value {
        return t.read(ty, try c.field(t));
    }

    fn store(c: *PassContext, t: *Translate, value: G.Value) Error!void {
        try t.write(try c.field(t), value);
    }
};

pub fn outline(a: std.mem.Allocator, rows: *G.Graph.Rows, p: *const plan.Plan, pass: plan.Pass) !G.Graph {
    const observation = try @import("../result_hashes.zig").watch(.{ .function = pass.function }, "outline");
    defer if (observation) |watcher| watcher.end();
    // A pass in a scoped closure reads the closure's facts and returns from it.
    const lexical = if (pass.lexical) |c| p.closures.items[@backingInt(c)] else null;
    const facts = if (lexical) |c| c.binding.lexical.anon.body.facts orelse @panic("internal compiler error: admitted core closure has no facts") else requiredFacts(p.module.functionAt(pass.function).body.facts);
    var t = try Translate.init(a, rows, p, pass.function, facts, pass.shape, pass.facts);
    errdefer rows.recycle(&t.g);
    t.lexical_entry = pass.lexical;
    // A pass runs above the suspended producer but belongs to its lexical
    // caller. Its own frame leaves both of those older frames intact.
    if (lexical) |c| {
        const anon = c.binding.lexical.anon;
        t.closure_result = c.proto.result;
        if (p.trace) t.g.trace = .{ .linked = if (anon.in_std and !anon.own_lines) null else "anonymous function" };
    } else t.g.trace = try t.declarationTrace();
    const caller = p.entries.items[@backingInt(p.index.get(pass.function).?)];
    const result = if (lexical) |c| c.proto.result else caller.result;
    const ctx: G.Value = @fromBackingInt(0);
    var env: PassContext = .{ .base = ctx };
    t.output = if (result.source != .void) try env.load(&t, .ptr) else null;
    const yielded = if (lexical == null) caller.yielded else null;
    if (yielded) |item| t.producer = .{
        .code = try env.load(&t, .ptr),
        .context = try env.load(&t, .ptr),
        .stop = try env.load(&t, .ptr),
        .item = item,
    };
    const item_type = pass.facts.itemType(t.cursor.body.*).?;
    if (pass.facts.item) |item| {
        const i = @backingInt(item);
        if (!std.meta.eql(t.stored[i], item_type)) {
            t.stored[i] = item_type;
            t.cells[i] = try V.reserveTyped(&t.g, V.layout(t.p.module.typeDecls(), item_type).?, item_type);
            t.g.sourceCell(t.cells[i]);
        }
    }
    t.g.drop_site = Translate.site(pass.item_loc);
    try t.beginStorage(pass.facts.scope, .install);
    if (pass.facts.index) |index| {
        const counter = try env.field(&t);
        const n = try t.read(G.word, counter);
        try t.write(t.cells[@backingInt(index)], n);
        const one = try t.g.emit(G.word, .{ .iconst = 1 });
        try t.write(counter, try t.g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ n, one } } }));
    }
    if (t.cursor.body.capturesAt(pass.facts.site)) |list| {
        var captures = list;
        while (captures.next()) |capture| {
            const binding = @backingInt(capture.source.binding);
            t.cells[binding] = try env.load(&t, .ptr);
            if (t.homes[binding] != null) t.homes[binding] = try env.load(&t, .ptr);
            if (t.captureFlag(capture.source.binding)) |flag| t.flags[flag] = try env.load(&t, .ptr);
            for (t.part_flags[binding]) |*flag| flag.* = try env.load(&t, .ptr);
        }
    }
    if (pass.facts.item) |item| {
        // A yielded place is the producer's storage, not the pass's cell.
        // So is a yielded record that owns nothing: the producer's fresh
        // home is unchanged while the pass runs, and the item is read-only.
        if (t.recordHome(item_type))
            t.cells[@backingInt(item)] = @fromBackingInt(1)
        else
            try t.installInput(item, item_type, @fromBackingInt(1));
        try t.actions(pass.facts.scope, .install);
    } else if (t.cursor.body.temporaryHome(pass.facts.call) != null) {
        // An unnamed owning item is the call's temporary for this pass; the
        // facts drop it at install.
        const layout = V.layout(p.module.typeDecls(), item_type).?;
        const home = try V.reserve(&t.g, layout);
        const incoming: G.Value = @fromBackingInt(1);
        if (layout.isHome()) try V.copyBytes(&t.g, home, incoming, layout.bytes()) else try t.write(home, incoming);
        t.temporaries[@backingInt(pass.facts.call)] = .{ .type = item_type, .repr = .{ .object = .{ .address = home } } };
        try t.actions(pass.facts.scope, .install);
    }
    t.cursor.next = @backingInt(pass.facts.scope) + 1;
    try t.stmts(pass.stmts);
    if (pass.end) |end| t.g.drop_site = Translate.site(end.*);
    try t.scopeExit(pass.facts.scope, pass.facts.site);
    if (t.g.current != null) try t.endStatus(0);
    return t.finishBody();
}

/// The checked publication statement of a task record, run at the
/// successful join in spawn order. The parent's original cells, homes and
/// flags come from the record; `task_result` reads the finished result.
pub fn publication(a: std.mem.Allocator, p: *const plan.Plan, record: Task.Record) !G.Graph {
    const spec = record.publication.?;
    // The saved bindings index the body the spawn stands in. Inside an
    // anonymous function they include its captures, whose saved cells are
    // the ones its context names.
    const facts = record.body;
    var t = try Translate.init(a, null, p, record.parent, facts, Task.shape(.publish), null);
    t.lexical_entry = record.lexical;
    if (audit.enabled) t.consumption = try .initScope(a, facts.*, spec.statement, null);
    const context: G.Value = @fromBackingInt(0);
    for (spec.bindings) |saved| {
        // The same facts give the parent and this body the same homes and flags.
        const i = @backingInt(saved.binding);
        t.cells[i] = try t.savedWord(context, saved.offset);
        if (t.homes[i] != null) t.homes[i] = try t.savedWord(context, saved.offset + 8);
        if (t.flags[i] != null) t.flags[i] = try t.savedWord(context, saved.offset + 16);
        for (t.part_flags[i], Task.binding_words..) |*flag, k| flag.* = try t.savedWord(context, saved.offset + 8 * k);
    }
    t.publishing = .{ .context = context, .result = @fromBackingInt(@backingInt(context) + 1), .slots = spec.slots };
    t.cursor.next = @backingInt(spec.statement);
    const id = t.cursor.take(.statement);
    try t.statement(id, spec.write.*);
    if (t.g.current != null) {
        try t.actions(id, .expression_end);
        t.g.end(.{ .ret = null });
    } else t.noFallthrough(id, .expression_end);
    t.cursor.finish(id);
    return t.finishBody();
}

pub fn closure(a: std.mem.Allocator, rows: *G.Graph.Rows, p: *const plan.Plan, entry_id: G.Closure, spec: plan.Closure) !G.Graph {
    const observation = if (switch (spec.binding) {
        inline .named, .lexical => |x| @as(?usize, x.function),
        .dynamic => null,
    }) |idx| try @import("../result_hashes.zig").watch(.{ .function = idx }, "closure") else null;
    defer if (observation) |watcher| watcher.end();
    const proto = spec.proto;
    const context = proto.contextAt();
    const ctx: G.Value = @fromBackingInt(@intCast(context));
    if (spec.binding != .lexical) {
        const scoped = spec.binding != .named or spec.binding.named.scoped;
        var g = try G.Graph.init(a, if (scoped) proto.scoped else proto.bare);
        g.sanitize = p.sanitizer;
        g.checks = p.checks;
        var owners: std.ArrayList(struct { ty: F.ValueTypeId, address: G.Value }) = .empty;
        const call_op: G.Op = switch (spec.binding) {
            .named => |adapter| blk: {
                const callee = p.index.get(adapter.function).?;
                const shape = p.entries.items[@backingInt(callee)].shape.?;
                const types = p.module.typeDecls();
                const args = try a.alloc(G.Value, shape.params.len);
                if (proto.result_home) args[0] = @fromBackingInt(0);
                var from = context + @intFromBool(scoped);
                var to = context;
                for (adapter.arguments) |item| {
                    const input: G.Value = @fromBackingInt(@intCast(from));
                    switch (item.adapt) {
                        .identity => {
                            args[to] = input;
                            if (item.input.mode == .callback) {
                                args[to + 1] = @fromBackingInt(@intCast(from + 1));
                                from += 1;
                                to += 1;
                            }
                        },
                        .read_home => args[to] = try V.readOfferedHome(&g, types, item.formal, item.input, input),
                        .callback => |dynamic| {
                            args[to] = try g.emit(.ptr, .{ .closure_addr = dynamic });
                            to += 1;
                            args[to] = input;
                        },
                        .borrow_owner => {
                            const l = V.layout(types, item.formal).?;
                            const owner: V.Value = .{ .type = item.input, .repr = .{ .object = .{ .address = input } } };
                            args[to] = if (l == .address) input else try V.callOperand(&g, types, item.formal, owner);
                            try owners.append(a, .{ .ty = item.input, .address = input });
                        },
                    }
                    from += 1;
                    to += 1;
                }
                std.debug.assert(from == g.shape.params.len and to == args.len);
                break :blk .{ .call = .{ .callee = callee, .args = args, .site = null } };
            },
            .dynamic => blk: {
                const args = try a.alloc(G.Value, proto.bare.params.len);
                for (args, 0..) |*arg, i| arg.* = @fromBackingInt(@intCast(i + @intFromBool(i >= context)));
                break :blk .{ .call_indirect = .{ .code = ctx, .shape = proto.bare, .args = args, .site = null } };
            },
            .lexical => unreachable,
        };
        const result = if (proto.bare.result) |lane| try g.emit(lane, call_op) else blk: {
            try g.effect(call_op);
            break :blk null;
        };
        while (owners.pop()) |owner| try p.drop(&g, owner.ty, owner.address);
        g.end(.{ .ret = result });
        return g;
    }
    const lexical = spec.binding.lexical;
    const anon = lexical.anon;
    var t = try Translate.init(a, rows, p, lexical.function, anon.body.facts orelse @panic("internal compiler error: admitted core closure has no facts"), proto.scoped, null);
    errdefer rows.recycle(&t.g);
    t.lexical_entry = entry_id;
    t.closure_result = proto.result;
    if (proto.result_home) t.output = @fromBackingInt(0);
    if (p.trace) t.g.trace = .{ .linked = if (anon.in_std and !anon.own_lines) null else "anonymous function" };
    t.skipCaptureOperands(anon.body.anons);
    try t.parameters(context + 1, proto.formals);
    for (lexical.captures, 0..) |capture, index| {
        const field = try V.itemAddress(&t.g, ctx, index * 8);
        const binding = @backingInt(capture.role.lexical);
        // An addressed capture stores its backing directly in the context
        // field. Other captures name a typed snapshot or a forwarded cell.
        const layout = V.layout(p.module.typeDecls(), t.stored[binding]).?;
        t.cells[binding] = if (layout == .address) field else try t.read(.ptr, field);
    }
    try t.stmts(anon.body.stmts);
    if (anon.body.end) |end| t.g.drop_site = Translate.site(end);
    if (t.g.current != null) {
        try t.actions(.root, .scope_end);
        if (proto.result.source != .void) @panic("core: missing scoped callback return");
        t.g.end(.{ .ret = null });
    } else t.noFallthrough(.root, .scope_end);
    return t.finishBody();
}

const Translate = struct {
    // Not an SSA operand. A declaration chooses these cells after its RHS.
    const unallocated_cell: G.Value = @fromBackingInt(std.math.maxInt(u32));

    p: *const plan.Plan,
    reader_buffer: ?D.Run = null,
    function: u32,
    cursor: Cursor,
    g: G.Graph,
    consumption: if (audit.enabled) audit.Audit else void,
    /// Each binding's read selection.
    cells: []G.Value,
    /// Bindings whose declaration chose a cell, in order: a match arm forgets
    /// those it chose (`matchArm`).
    chosen: std.ArrayList(u32) = .empty,
    /// A binding's owner home where its layout differs from the selection's.
    homes: []?G.Value,
    flags: []?G.Value,
    part_flags: [][]G.Value,
    stored: []F.ValueTypeId,
    temporaries: []?V.Value,
    run_progress: std.AutoHashMapUnmanaged(F.BindingId, G.Value) = .empty,
    /// The address computed by an item or pointer projection, keyed by its result occurrence.
    located: []?G.Value,
    allocations: std.AutoHashMapUnmanaged(F.PlaceId, G.Value) = .empty,
    /// Snapshot backings never allocated: the operand's items are passed as
    /// they are, so their release does nothing.
    borrowed_runs: std.AutoHashMapUnmanaged(F.PlaceId, void) = .empty,
    conditional_temps: std.AutoHashMapUnmanaged(F.OccId, G.Value) = .empty,
    loop: ?struct { head: G.Block, leave: G.Block, breaks: bool = false } = null,
    text_buffers: std.AutoHashMapUnmanaged(F.OccId, G.Value) = .empty,
    text_loop: ?*const TextLoop = null,

    producer: ?struct { code: G.Value, context: G.Value, stop: G.Value, item: F.ValueTypeId } = null,
    in_pass: ?F.IteratorPass = null,
    output: ?G.Value = null,
    closure_result: ?F.ValueTypeId = null,
    lexical_entry: ?G.Closure = null,
    replacement: ?struct { site: F.OccId, place: F.PlaceId, location: Location } = null,
    taken_box: ?G.Value = null,
    waited_group: ?F.BindingId = null,
    lock_holds: std.AutoHashMapUnmanaged(F.BindingId, G.Value) = .empty,
    group_error_type: ?C.Type = null,
    group_error: ?V.Value = null,

    /// A test's group with several `try spawn` error types: the error its
    /// failure takes keeps its own type, selected by the task's tag.
    selected_error: ?SelectedError = null,
    /// Aligned copies of places C put off their alignment, borrowed by the
    /// calls whose operands are being evaluated, innermost last.
    write_backs: std.ArrayList(WriteBack) = .empty,
    /// In a publication callback: the record and the finished result.
    publishing: ?struct { context: G.Value, result: G.Value, slots: []const u32 } = null,
    /// Release builds without a sanitizer bound the extents of call result
    /// homes and argument copies (`bound`).
    bounds: bool = false,
    /// Bounded homes whose extent is still open, innermost last, each with
    /// the occurrence that reserved it: the end of a full expression
    /// containing that occurrence ends it (`endExtents`).
    extents: std.ArrayList(Extent) = .empty,

    const TextLoop = struct { buffers: []const G.Value, outer: ?*const TextLoop };
    const ErrorCause = struct { tag: ?G.Value = null, wrapped: bool = false };
    const WriteBack = struct { place: G.Value, copy: G.Value, extent: V.Extent };
    const Extent = struct { slot: G.Slot, site: u32 };

    const SelectedError = struct {
        types: []const C.Type,
        loc: C.Loc,
        home: G.Value = undefined,
        index: G.Value = undefined,
        trace: ?G.Value = null,

        fn errorType(sel: SelectedError, types: V.Types, i: usize) F.ValueTypeId {
            return F.layout(types, .{ .source = C.Type.errorUnion(.void, sel.types[i]) }).result.err;
        }
    };

    fn init(a: std.mem.Allocator, rows: ?*G.Graph.Rows, p: *const plan.Plan, function: u32, facts: *const F.Body, shape: G.Shape, pass: ?F.IteratorPass) !Translate {
        var t: Translate = .{ .p = p, .function = function, .cursor = .init(facts), .g = undefined, .in_pass = pass, .consumption = if (audit.enabled) try .init(a, facts.*, pass), .cells = try a.alloc(G.Value, facts.template.binding_count), .homes = try a.alloc(?G.Value, facts.template.binding_count), .flags = try a.alloc(?G.Value, facts.template.binding_count), .stored = try a.alloc(F.ValueTypeId, facts.template.binding_count + facts.template.places.len), .part_flags = try a.alloc([]G.Value, facts.template.binding_count + facts.template.places.len), .temporaries = try a.alloc(?V.Value, facts.template.occurrences.len), .located = try a.alloc(?G.Value, facts.template.occurrences.len) };
        t.g = try .initWithRows(a, shape, rows);
        errdefer if (rows) |r| r.recycle(&t.g);
        t.g.sanitize = p.sanitizer;
        t.g.checks = p.checks;
        t.bounds = p.release and p.sanitizer == .none;
        t.g.compact_copies = !p.release;
        t.g.snapshot_copies = p.optimise.passes.contains(.@"forward-snapshots") or p.optimise.passes.contains(.@"path-leaves") or p.optimise.passes.contains(.memory);
        t.g.layout_types = p.module.typeDecls();
        @memset(t.temporaries, null);
        @memset(t.located, null);
        @memset(t.flags, null);
        for (t.cells, 0..) |*cell, i| {
            // A writable `let` names a place, as a `mut` formal does: its cell
            // holds that place's address, never a copy of its contents.
            const place: F.PlaceId = @fromBackingInt(@intCast(i));
            t.stored[i] = facts.binding(@fromBackingInt(@intCast(i))).type;
            cell.* = if (t.canChooseCell(place, t.stored[i]))
                unallocated_cell
            else if (facts.storageAt(place) != null)
                try t.reserveCell(t.stored[i])
            else
                // A selection that owns nothing is no storage root, so the facts
                // give it no storage row: its cell is lowering's own, holding
                // the selected address, and lives for the body.
                try V.reserveTyped(&t.g, V.layout(p.module.typeDecls(), t.stored[i]).?, t.stored[i]);
        }
        for (t.homes, 0..) |*home, i| {
            home.* = null;
            const owner = facts.ownerHome(@fromBackingInt(@intCast(i))) orelse continue;
            const owned = V.layout(p.module.typeDecls(), owner.type).?;
            if (std.meta.eql(owned, V.layout(p.module.typeDecls(), t.stored[i]).?)) continue;
            home.* = try V.reserveTyped(&t.g, owned, owner.type);
            t.g.sourceCell(home.*.?);
        }
        for (facts.template.actions) |act| {
            if (act.guard != .live) continue;
            if (act.target == .temporary) {
                const slot = try t.conditional_temps.getOrPut(a, act.target.temporary);
                if (!slot.found_existing) {
                    const cell = try t.g.addSlot(.{ .size = 8, .alignment = 8, .temporary_flag = t.bounds });
                    slot.value_ptr.* = try t.g.emit(.ptr, .{ .slot_addr = cell });
                    try t.write(slot.value_ptr.*, try t.g.emit(.ptr, .pnull));
                }
            }
            if (act.target != .binding) continue;
            const idx = @backingInt(act.target.binding);
            if (t.flags[idx] != null) continue;
            const flag = try t.storage(1, 1);
            t.flags[idx] = flag;
            try t.write(flag, try t.g.emit(.bool_, .{ .iconst = 0 }));
        }
        for (t.part_flags, 0..) |*flags, i| {
            flags.* = try a.alloc(G.Value, facts.partPaths(@fromBackingInt(@intCast(i))).len);
            for (flags.*) |*flag| {
                flag.* = try t.storage(1, 1);
                try t.write(flag.*, try t.g.emit(.bool_, .{ .iconst = 0 }));
            }
        }
        for (facts.template.run_effects) |effect| {
            if (effect.effect != .take_prefix or facts.occurrence(effect.point.site) == null) continue;
            const progress = try t.run_progress.getOrPut(a, effect.run);
            if (progress.found_existing) continue;
            progress.value_ptr.* = try t.storage(8, 8);
            try t.write(progress.value_ptr.*, try t.g.emit(G.word, .{ .iconst = 0 }));
        }
        try t.beginStorage(.root, .entry);
        return t;
    }

    fn skipCaptureOperands(t: *Translate, anons: []const C.Anon) void {
        for (anons) |anon| for (anon.captures) |_| {
            const id = t.cursor.take(.expression);
            t.cursor.finish(id);
        };
    }

    fn parameters(t: *Translate, first: usize, offered: ?[]const F.ValueTypeId) !void {
        const facts = t.cursor.body;
        const types = t.p.module.typeDecls();
        var n = first;
        for (0..facts.template.signature.formals.len) |i| {
            const binding = facts.formal(@intCast(i));
            const ty = facts.binding(binding).type;
            if (ty.mode == .callback) {
                const value: V.Value = .{ .type = ty, .repr = .{ .callable = .{ @fromBackingInt(@intCast(n)), @fromBackingInt(@intCast(n + 1)) } } };
                try V.install(&t.g, types, ty, t.cells[@backingInt(binding)], value);
                n += 2;
            } else {
                const lane: G.Value = @fromBackingInt(@intCast(n));
                const incoming = if (offered) |prototype| switch (V.offeredFormal(types, ty, prototype[i]).?) {
                    .identity => lane,
                    .read_home => try V.readOfferedHome(&t.g, types, ty, prototype[i], lane),
                } else lane;
                // A parameter that owns nothing is read in its argument home
                // (possibly converted above), not copied into a binding cell:
                // plain data, or a wide read-only view (`m: Groups`), whose
                // home the callee neither changes nor drops.
                const layout = V.layout(types, ty).?;
                const words = t.p.optimise.passes.contains(.simplify) and t.p.optimise.simplify.places;
                // A read-only formal's bytes don't change during the call.
                const view: ?u32 = if (!words or incoming != lane or !readOnly(types, ty)) null else switch (layout) {
                    .object => layout.bytes().size,
                    .address => |stored| if (V.layout(types, stored)) |l| l.bytes().size else null,
                    else => null,
                };
                if (layout.isHome() and (!ty.withMode(.value).needsDrop(types) or wideView(types, ty, layout))) {
                    t.cells[@backingInt(binding)] = incoming;
                    const slice = F.layout(types, ty) == .slice and words;
                    if (incoming == lane and (slice or view != null or t.p.optimise.passes.contains(.@"hoist-invariants") or
                        (t.p.optimise.argument_leaves and layout.bytes().size > 64)))
                        try t.g.input_homes.append(t.g.a, .{ .address = incoming, .bytes = layout.bytes().size, .slice = slice, .view = view != null and !slice });
                } else {
                    try t.installInput(binding, ty, incoming);
                    if (view) |bytes| try t.g.input_homes.append(t.g.a, .{ .address = incoming, .bytes = bytes, .view = true, .copied = true });
                }
                n += 1;
            }
            try t.actionsAt(.{ .site = .root, .role = .entry, .ordinal = @backingInt(binding) });
        }
    }

    /// A read-only view too wide to copy whole at entry. A narrower one (a
    /// `String`) is copied into its cell, which promotion keeps in registers.
    fn wideView(types: V.Types, ty: F.ValueTypeId, layout: V.Layout) bool {
        return readOnly(types, ty) and !ty.needsDrop(types) and layout.bytes().size > V.inline_bytes;
    }

    fn readOnly(types: V.Types, ty: F.ValueTypeId) bool {
        return switch (ty.unpack(types)) {
            .view => |v| v.access == .read,
            .place => |p| p.access == .read,
            else => false,
        };
    }

    fn storageType(ty: F.ValueTypeId) F.ValueTypeId {
        return if (ty.mode == .write_place or ty.mode == .write_place_leaf) ty.withMode(.value) else ty;
    }

    fn installInput(t: *Translate, binding: F.BindingId, ty: F.ValueTypeId, incoming: G.Value) !void {
        const cell = t.cells[@backingInt(binding)];
        const layout = V.layout(t.p.module.typeDecls(), ty).?;
        if (layout.isHome()) try V.copyBytes(&t.g, cell, incoming, layout.bytes()) else try t.write(cell, incoming);
    }

    fn entry(t: *const Translate) plan.Entry {
        return t.p.entries.items[@backingInt(t.p.index.get(t.function).?)];
    }

    fn read(t: *Translate, ty: G.Ty, address: G.Value) !G.Value {
        return t.g.emit(ty, .{ .load = .{ .pointer = address } });
    }

    fn status(t: *Translate, n: u8) !G.Value {
        return t.g.emit(G.status, .{ .iconst = n });
    }

    fn endStatus(t: *Translate, n: u8) !void {
        t.g.end(.{ .ret = try t.status(n) });
    }

    fn storage(t: *Translate, size: u32, align_bytes: u32) !G.Value {
        const slot = try t.g.slot(size, align_bytes);
        return t.g.emit(.ptr, .{ .slot_addr = slot });
    }

    fn write(t: *Translate, pointer: G.Value, value: G.Value) !void {
        try t.g.effect(.{ .store = .{ .pointer = pointer, .value = value } });
    }

    fn declarationTrace(t: *const Translate) !G.Trace {
        const p = t.p;
        if (!p.trace) return .none;
        const f = p.module.functionAt(t.function).*;
        const test_root = p.tests and std.mem.indexOfScalar(u32, p.roots, t.function) != null;
        if (test_root) return .{ .linked = try std.fmt.allocPrintSentinel(t.g.a, "test \"{s}\"", .{f.name}, 0) };
        return .{ .linked = if (f.in_std and !f.own_lines) null else try p.traceName(f) };
    }

    fn site(loc: C.Loc) G.Site {
        return .{ .file = loc.file, .line = loc.line, .col = loc.col, .inherited = loc.in_std };
    }

    /// Under the checking heap, the line of the raw-pointer read or write whose code starts
    /// next, which a fault on a freed block names (`G.Graph.access_lines`). A body a pass may
    /// edit records none. Development operator inlining is off under the checking heap.
    fn accessLine(t: *Translate, at: ?*const C.Loc) !void {
        const loc = at orelse return;
        if (!t.p.checked_heap or t.p.optimise.on() or t.g.trace != .linked or loc.in_std) return;
        try t.g.access_lines.append(t.g.a, .{ .inst = @intCast(t.g.insts.items.len), .site = site(loc.*) });
    }

    fn allocationSite(t: *Translate, at: ?*const C.Loc) !G.Value {
        if (at) |loc| return t.siteValue(loc.*);
        return @fromBackingInt(@intCast(t.g.shape.params.len));
    }

    fn siteValue(t: *Translate, loc: C.Loc) !G.Value {
        return if (loc.in_std) @fromBackingInt(@intCast(t.g.shape.params.len)) else t.g.emit(.ptr, .{ .data_addr = try std.fmt.allocPrint(t.g.a, "{s}:{d}:{d}", .{ loc.file, loc.line, loc.col }) });
    }

    fn errorTraceTag(t: *Translate, ty: F.ValueTypeId, home: G.Value) Error!G.Value {
        return t.read(V.enum_tag, try V.sumTag(&t.g, t.declaredTypes(), ty, home));
    }

    const ErrorSite = enum {
        returned,
        wrapped,
        @"try",
        @"task group",
    };

    fn errorTraceSite(t: *Translate, where: ?C.Loc, label: ErrorSite) Error!G.Value {
        const f = t.p.module.functionAt(t.function).*;
        const loc = where orelse f.loc orelse C.Loc{ .file = f.file, .line = 1, .col = 1 };
        const name = if (t.lexical_entry != null) "anonymous function" else try t.p.traceName(f);
        // Each site is one line even if a standalone path or test name
        // contains control characters.
        const text = try std.fmt.allocPrint(t.g.a, "  {f}:{d}:{d} in {f} ({s})\n", .{ std.zig.fmtString(loc.file), loc.line, loc.col, std.zig.fmtString(name), @tagName(label) });
        return t.g.emit(.ptr, .{ .data_addr = text });
    }

    fn errorTraceStep(t: *Translate, previous: ?G.Value, where: ?C.Loc, label: ErrorSite) Error!G.Value {
        const at = try t.errorTraceSite(where, label);
        const zero = if (previous == null or label == .wrapped) try t.g.emit(V.enum_tag, .{ .iconst = 0 }) else null;
        const from = previous orelse zero.?;
        // An optional cause read can be absent. It then has no trace and
        // starts at this return, just like a wrapper initialized with null.
        const site_value = if (label == .wrapped) try t.g.emit(.ptr, .{ .select = .{
            .cond = try t.g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ from, zero.? } } }),
            .yes = at,
            .no = try t.errorTraceSite(where, .returned),
        } }) else at;
        return (try t.taskRuntime(.error_trace_step, &.{ from, site_value })).?;
    }

    fn lookup(t: *Translate, place: F.PlaceId) G.Value {
        return switch (t.cursor.body.place(place)) {
            .binding, .selection => |b| t.cells[@backingInt(b)],
            else => unreachable,
        };
    }

    fn beginStorage(t: *Translate, id: F.OccId, role: F.Point.Role) Error!void {
        if (t.g.sanitize != .address) return;
        for (t.cursor.body.template.storage) |row| {
            if (row.begin.site != id or row.begin.role != role) continue;
            const binding = switch (t.cursor.body.place(row.place)) {
                .binding, .selection => |b| @backingInt(b),
                else => continue,
            };
            try t.g.localLife(t.cells[binding], true);
            if (t.homes[binding]) |home| try t.g.localLife(home, true);
        }
    }

    fn actions(t: *Translate, id: F.OccId, role: F.Point.Role) Error!void {
        return t.actionsAt(.{ .site = id, .role = role });
    }

    /// The slots reserved since `first` while bounding (`G.Graph.bounding`)
    /// begin an extent the end of a full expression around `site` closes.
    fn bound(t: *Translate, at: F.OccId, first: usize) Error!void {
        t.g.bounding = false;
        for (t.g.slots.items[first..], first..) |s, i| if (s.bounded)
            try t.extents.append(t.g.a, .{ .slot = @fromBackingInt(@intCast(i)), .site = @backingInt(at) });
    }

    /// After the cleanup of the full expression `full`, which drops and
    /// clears every pending owner it held, end the homes reserved inside it.
    /// A home left open by an enclosing expression ends later, at that
    /// expression's end; one on an exit path stays open to the body's end.
    fn endExtents(t: *Translate, full: F.OccId) Error!void {
        const end = (t.cursor.body.occurrence(full) orelse return).end;
        while (t.extents.getLastOrNull()) |e| {
            if (e.site < @backingInt(full) or e.site >= end) break;
            _ = t.extents.pop();
            if (t.g.current != null) try t.g.effect(.{ .lifetime = .{ .slot = e.slot, .live = false } });
        }
    }

    /// C may keep a borrowed address: homes open around a C call stay whole.
    fn unbindOpen(t: *Translate) void {
        for (t.extents.items) |e| t.g.slots.items[@backingInt(e.slot)].bounded = false;
    }

    /// A call's hidden result home, bounded where the facts hold the result
    /// as a pending owner to the end of its full expression.
    fn resultHome(t: *Translate, id: F.OccId, ty: F.ValueTypeId) Error!V.Home {
        if (!t.bounds or !expressionOwner(t.cursor.body, id)) return V.freshHome(&t.g, t.p.module.typeDecls(), ty, .binding);
        const first = t.g.slots.items.len;
        t.g.bounding = true;
        const home = try V.freshHome(&t.g, t.p.module.typeDecls(), ty, .binding);
        try t.bound(id, first);
        return home;
    }

    /// The evaluation a call stands in, its parent occurrence, holds the
    /// call's result as a pending owner of `expression` extent.
    fn expressionOwner(table: *const F.Body, at: F.OccId) bool {
        const home = table.temporaryHome((table.occurrence(at) orelse return false).parent) orelse return false;
        if (table.place(home).synthetic.role != .pending_owner) return false;
        return (table.storageAt(home) orelse return false).extent == .expression;
    }

    /// A borrow or copy whose callee keeps nothing past its return: no `in`
    /// result, task group, item run or write-back.
    fn callScoped(row: F.Boundary) bool {
        return (row.adjustment == .borrow or row.adjustment == .copy) and row.borrow_result == null and
            row.borrow_group == null and row.items == null and !row.write_back and
            row.destination.mode != .write_place and row.destination.mode != .write_view;
    }

    fn finishBody(t: *Translate) G.Graph {
        if (audit.enabled) {
            if (t.consumption.missing(t.cursor.body.*, t)) |id| {
                t.actionError(id.point, "required action was not emitted", id.position);
            }
        }
        return t.g;
    }

    fn noFallthrough(t: *Translate, id: F.OccId, role: F.Point.Role) void {
        if (audit.enabled) {
            const point: F.Point = .{ .site = id, .role = role };
            if (t.cursor.body.cleanupIndex(point)) |i| {
                if (t.consumption.emitted.isSet(i)) t.actionError(point, "actions emitted for a non-fallthrough edge", null);
            }
            t.consumption.noFallthrough(t.cursor.body.*, point);
        }
    }

    fn actionError(t: *const Translate, point: F.Point, reason: []const u8, position: ?u32) noreturn {
        const key = t.cursor.body.key;
        std.debug.panic("internal compiler error: core action audit in {s} '{s}' (function {d}, body {x}, outline scope {?d}): {s}; point {s}[{d}], occurrence site {d}, action {?d}", .{
            if (t.in_pass != null) "continuation" else if (key.lexical != null) "closure" else "body",
            t.p.module.functionAt(t.function).name,
            t.function,
            key.hash(),
            if (t.in_pass) |pass| @backingInt(pass.scope) else null,
            reason,
            @tagName(point.role),
            point.ordinal,
            @backingInt(point.site),
            position,
        });
    }

    fn actionsAt(t: *Translate, point: F.Point) Error!void {
        const table = t.cursor.body;
        const rows = (if (t.in_pass != null and audit.unwindsCaller(point.role))
            table.passExit(t.in_pass.?, point)
        else
            table.actionsAt(point)) orelse {
            if (audit.enabled and audit.requiresRow(point.role)) t.actionError(point, "exit point is absent", null);
            return;
        };
        var it = rows;
        const types = t.p.module.typeDecls();
        var emitted = false;
        while (it.next(types)) |row| {
            if (audit.enabled and t.g.current == null) t.actionError(point, "action has no live block", row[0].position);
            // The selected error's own arm has already dropped it; this row
            // names the first error type's arm in its place.
            if (t.selected_error != null and point.role == .failed_try and row[1].target == .projection and
                std.meta.eql(row[1], F.Action{ .kind = .drop, .target = row[1].target }))
            {
                emitted = true;
                continue;
            }
            const start = if (audit.enabled) t.g.insts.items.len;
            try t.action(point, row[1]);
            if (audit.enabled) {
                const effect = t.actionEffect(row[1]);
                if (!effect.observed(t.g.insts.items[start..])) t.actionError(point, "required action emitted no matching instruction", row[0].position);
                if (effect != .none) emitted = true;
            }
        }
        if (audit.enabled and emitted) {
            const i = table.cleanupIndex(point) orelse t.actionError(point, "emitted action has no template point", null);
            t.completePoint(point, i);
        }
        // Only a full expression has a cleanup row; most evaluations never
        // reach here. Close the homes after their last cleanup reads.
        if (point.role == .expression_end and t.extents.items.len != 0) try t.endExtents(point.site);
    }

    pub fn declaredTypes(t: *const Translate) V.Types {
        return t.p.module.typeDecls();
    }

    fn retainsTextBuilder(t: *const Translate, acquisition: F.Storage.Acquisition) bool {
        return acquisition == .text_builder and t.text_buffers.contains(acquisition.text_builder);
    }

    pub fn actionEffect(t: *const Translate, a: F.Action) audit.Effect {
        const table = t.cursor.body;
        const decls = t.declaredTypes();
        return switch (a.kind) {
            // The typed operation handles the handoff; these rows do not
            // perform a standalone lowering action.
            .end_borrow, .transfer => .none,
            .wait => if (t.waited_group == a.target.binding) .none else .{ .runtime = .group_wait },
            .unlock => .{ .runtime = .lock_release },
            .cancel => .{ .runtime = .group_cancel },
            .publish => .{ .runtime = .group_publish },
            .close => .{ .runtime = .group_close },
            .take_error => .{ .runtime = .group_take_error },
            .set_live, .clear_live => if (t.flagCell(a.target)) |cell| .{ .store = cell } else .none,
            .end_storage => if (a.target == .binding) effect: {
                const i = @backingInt(a.target.binding);
                const cell = t.g.localLifeSlot(t.cells[i]);
                const home = if (t.homes[i]) |h| t.g.localLifeSlot(h) else null;
                break :effect if (cell == null and home == null) .none else .{ .lifetime = .{ cell, home } };
            } else .none,
            .advance_cursor => .{ .store = t.run_progress.get(a.target.binding).? },
            .release_storage => if (a.target == .storage and (t.borrowed_runs.contains(a.target.storage) or
                t.retainsTextBuilder(table.storageAt(a.target.storage).?.acquisition))) .none else .release,
            .drop_remainder => if (V.remainderType(table, a).?.needsDrop(decls)) .drop else .none,
            .drop => if (switch (a.target) {
                .binding => table.ownerHome(a.target.binding).?.type.needsDrop(decls),
                .temporary => !t.text_buffers.contains(a.target.temporary) and t.cursor.value(a.target.temporary).type.needsDrop(decls),
                .projection => (F.ValueTypeId{ .source = table.placeType(a.target.projection, decls).? }).needsDrop(decls),
                else => true,
            }) .drop else .none,
        };
    }

    fn completePoint(t: *Translate, point: F.Point, i: usize) void {
        if (t.consumption.emitted.isSet(i)) t.actionError(point, "point already emitted", null);
        t.consumption.complete(i);
    }

    fn action(t: *Translate, point: F.Point, a: F.Action) Error!void {
        switch (a.kind) {
            .end_borrow => {},
            .wait => if (t.waited_group != a.target.binding) {
                _ = try t.taskRuntime(.group_wait, &.{try t.groupHandle(a.target.binding)});
            },
            .unlock => _ = try t.taskRuntime(.lock_release, &.{t.lock_holds.get(a.target.binding).?}),
            .cancel => _ = try t.taskRuntime(.group_cancel, &.{try t.groupHandle(a.target.binding)}),
            .publish => _ = try t.taskRuntime(.group_publish, &.{try t.groupHandle(a.target.binding)}),
            .close => _ = try t.taskRuntime(.group_close, &.{try t.groupHandle(a.target.binding)}),
            .take_error => try t.takeGroupError(try t.groupHandle(a.target.binding)),
            .end_storage => if (a.target == .binding) {
                const i = @backingInt(a.target.binding);
                try t.g.localLife(t.cells[i], false);
                if (t.homes[i]) |home| try t.g.localLife(home, false);
            },
            .drop_remainder => try t.dropRemainder(point, a),
            .advance_cursor => {
                const progress = t.run_progress.get(a.target.binding).?;
                const next = try t.g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{
                    try t.read(G.word, progress), try t.g.emit(G.word, .{ .iconst = 1 }),
                } } });
                try t.write(progress, next);
            },
            .release_storage => switch (a.target) {
                .part => try V.free(&t.g, t.taken_box.?),
                .storage => |id| if (!t.borrowed_runs.contains(id)) {
                    const backing = t.cursor.body.storageAt(id).?;
                    if (t.retainsTextBuilder(backing.acquisition)) return;
                    const addr = t.allocations.get(id).?;
                    if (backing.acquisition == .text_builder) try @import("drop.zig").string(&t.g, addr) else try V.free(&t.g, addr);
                },
                else => unreachable,
            },
            // The checked primitive or result install has already moved the bytes.
            .transfer => {},
            .set_live => try t.setLive(a.target, true),
            .clear_live => try t.setLive(a.target, false),
            .drop => try t.dropAction(point, a),
        }
    }

    fn dropRemainder(t: *Translate, point: F.Point, a: F.Action) Error!void {
        const ty = V.remainderType(t.cursor.body, a).?;
        if (!ty.needsDrop(t.p.module.typeDecls())) return;
        var done: ?G.Block = null;
        const addr = switch (a.target) {
            .binding => |id| blk: {
                if (a.guard == .live) done = try Parts.whenLive(&t.g, t.flags[@backingInt(id)].?);
                break :blk t.cells[@backingInt(id)];
            },
            .temporary => |id| try t.dropTemporaryAddress(point, id, a.guard == .live, &done),
            else => unreachable,
        };
        // The contiguous recipe drops the items, never the run's backing.
        if (a.target == .binding and t.run_progress.contains(a.target.binding)) {
            const consumed = try t.read(G.word, t.run_progress.get(a.target.binding).?);
            try t.p.dropSuffix(&t.g, ty, addr, consumed);
        } else try t.p.drop(&t.g, ty, addr);
        if (done) |block| Parts.finish(&t.g, block);
    }

    fn flagCell(t: *const Translate, target: F.Target) ?G.Value {
        return switch (target) {
            .binding => |id| t.flags[@backingInt(id)],
            .part => |part| t.part_flags[@backingInt(part.root)][part.ordinal],
            .temporary => |id| t.conditional_temps.get(id),
            else => unreachable,
        };
    }

    fn setLive(t: *Translate, target: F.Target, live: bool) Error!void {
        const cell = t.flagCell(target) orelse return;
        const value = if (target == .temporary)
            (if (live) V.address(t.temporaries[@backingInt(target.temporary)].?) else try t.g.emit(.ptr, .pnull))
        else
            try t.g.emit(.bool_, .{ .iconst = @intFromBool(live) });
        try t.write(cell, value);
    }

    /// Where a pending temporary owner lies when `point` drops it. A raw take
    /// (its facts place an indirection) that is its statement's whole value
    /// is dropped at the end of that statement, before anything else has run:
    /// its storage still holds it, and the cleanup sees its own place. Any
    /// other drop, as on an exit after a later operand wrote that storage,
    /// takes the copy the read made, the value that was taken. A guarded drop
    /// (`guarded`: it branches to `end` when the flag is clear) follows the
    /// same rule: its flag says whether, not where.
    fn dropTemporaryAddress(t: *Translate, point: F.Point, id: F.OccId, guarded: bool, end: *?G.Block) Error!G.Value {
        // On a skipped path there need not be a dominating SSA address, so a
        // guarded copy is found through its flag; the statement's own raw take
        // dominates the end of that statement.
        const copy = if (guarded) blk: {
            const pointer = try t.read(.ptr, t.conditional_temps.get(id).?);
            const nil = try t.g.emit(.ptr, .pnull);
            const live = try t.g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ pointer, nil } } });
            const yes = try t.g.block();
            end.* = try t.g.block();
            t.g.end(.{ .branch = .{ .cond = live, .yes = yes, .no = end.*.? } });
            t.g.begin(yes);
            break :blk pointer;
        } else V.address(t.temporaries[@backingInt(id)] orelse @panic("core: missing cleanup temporary"));
        const table = t.cursor.body;
        if (point.role != .expression_end or table.occurrence(id).?.parent != point.site) return copy;
        const place = t.cursor.value(id).place orelse return copy;
        return switch (table.place(place)) {
            .projected => |p| if (p.step == .indirection) t.located[@backingInt(p.result.?)].? else copy,
            else => copy,
        };
    }

    fn dropAction(t: *Translate, point: F.Point, a: F.Action) Error!void {
        const table = t.cursor.body;
        const types = t.p.module.typeDecls();
        const flag = if (a.guard == .live) switch (a.target) {
            .binding => |id| t.flags[@backingInt(id)].?,
            .temporary => null,
            .part => |part| t.part_flags[@backingInt(part.root)][part.ordinal],
            else => unreachable,
        } else null;
        const done = if (flag) |f| try Parts.whenLive(&t.g, f) else null;
        switch (a.target) {
            .binding => |id| {
                const owner = table.ownerHome(id).?;
                try t.dropTracked(.{ .body = table, .root = owner.place }, owner.type, t.homeCell(@backingInt(id)));
            },
            .temporary => |id| {
                if (t.text_buffers.contains(id)) return;
                const ty = t.cursor.value(id).type;
                if (!ty.needsDrop(types)) return;
                var end: ?G.Block = null;
                const addr = try t.dropTemporaryAddress(point, id, a.guard == .live, &end);
                if (table.temporaryHome(id)) |root|
                    try t.dropTracked(.{ .body = table, .root = root }, ty, addr)
                else
                    try t.p.drop(&t.g, ty, addr);
                if (end) |block| Parts.finish(&t.g, block);
            },
            .part, .projection => if (t.replacement) |dest| {
                const ty: F.ValueTypeId = .{ .source = table.placeType(dest.place, types).? };
                const addr = try dest.location.address(&t.g);
                if (table.replacementAt(dest.site)) |row| {
                    try t.dropTracked(.{ .body = table, .root = row.root, .site = row.site }, ty, addr);
                } else try t.p.drop(&t.g, ty, addr);
            } else {
                const place = a.target.projection;
                const ty: F.ValueTypeId = .{ .source = table.placeType(place, types).? };
                try t.p.drop(&t.g, ty, try t.placeAddress(place));
            },
            .storage => unreachable,
        }
        if (done) |block| Parts.finish(&t.g, block);
    }

    fn dropTracked(t: *Translate, key: Parts.Key, ty: F.ValueTypeId, addr: G.Value) Error!void {
        if (t.p.partial.get(key)) |tree|
            try tree.emit(t.p, &t.g, addr, t.part_flags[@backingInt(key.root)])
        else
            try t.p.drop(&t.g, ty, addr);
    }

    const Location = struct {
        cell: G.Value,
        indirect: bool = false,
        /// The record and index of a field, whose scalar an assignment
        /// stores widened over the padding after it, as the record's
        /// construction and copies write it (`V.fieldStore`).
        field: ?struct { record: F.ValueTypeId, index: u32 } = null,

        fn address(loc: Location, g: *G.Graph) Error!G.Value {
            return if (loc.indirect) V.read(g, .ptr, loc.cell) else loc.cell;
        }
    };

    const Indices = struct {
        rest: []const C.Step,
        mode: enum { evaluate, saved } = .evaluate,
    };

    /// A wide record that owns nothing is built where it is kept.
    fn recordHome(t: *const Translate, ty: F.ValueTypeId) bool {
        return t.p.optimise.record_result_home and V.wideRecord(t.p.module.typeDecls(), ty);
    }

    fn canAdoptCallResult(t: *const Translate, ty: F.ValueTypeId) bool {
        const types = t.p.module.typeDecls();
        return (t.p.optimise.owner_result_home and V.wideOwnedRecord(types, ty)) or
            (t.p.optimise.narrow_result_place and V.wideTaggedResult(types, ty)) or t.recordHome(ty);
    }

    fn canChooseCell(t: *const Translate, place: F.PlaceId, ty: F.ValueTypeId) bool {
        const types = t.p.module.typeDecls();
        const facts = t.cursor.body;
        if (!V.plainObject(types, ty) and !t.canAdoptCallResult(ty)) return false;
        const storage_ = facts.storageAt(place) orelse return false;
        if (storage_.begin.role != .install) return false;
        const row = facts.boundaryAt(storage_.begin.site, 0) orelse return false;
        return row.role == .binding and row.select == null and @backingInt(row.destination.binding) == @backingInt(place);
    }

    fn reserveCell(t: *Translate, ty: F.ValueTypeId) !G.Value {
        const cell = try V.reserveTyped(&t.g, V.layout(t.p.module.typeDecls(), ty).?, ty);
        t.g.sourceCell(cell);
        return cell;
    }

    fn declare(t: *Translate, row: F.Boundary, input: V.Value) Error!void {
        const i = @backingInt(row.destination.binding);
        const table = t.cursor.body;
        if (t.cells[i] == unallocated_cell) {
            try t.chosen.append(t.g.a, i);
            // A direct call's private result is independent from all source
            // places. It becomes this new cell only after normal return;
            // keep the checked temporary handoff and binding flag actions.
            if (input.repr == .object and input.repr.object.reuse == .call_result and
                std.meta.eql(t.stored[i], input.type))
            {
                // The cell outlives the initializer's full expression: the
                // binding's scope ends it. Drop the pending extent end, and
                // keep frame layout from sharing the slot.
                const slot = input.repr.object.reuse.call_result;
                t.g.slots.items[@backingInt(slot)].bounded = false;
                for (t.extents.items, 0..) |e, k| {
                    if (e.slot != slot) continue;
                    _ = t.extents.orderedRemove(k);
                    break;
                }
                t.cells[i] = input.repr.object.address;
                return;
            }
            if (table.temporaryHome(row.input) == null) {
                if (V.bindingHome(t.p.module.typeDecls(), t.stored[i], input)) |home| {
                    // Its physical lifetime already started before the
                    // initializer wrote it; scope exit ends the same slot.
                    t.cells[i] = home;
                    return;
                }
            }
            t.cells[i] = try t.reserveCell(t.stored[i]);
        }
        try t.beginStorage(row.site, .install);
        try t.define(i, row, input);
    }

    fn homeCell(t: *const Translate, i: usize) G.Value {
        return t.homes[i] orelse t.cells[i];
    }

    /// The place a binding's reads denote: its cell, or what an addressed cell points to.
    fn selected(t: *Translate, i: usize) Error!G.Value {
        const cell = t.cells[i];
        return if (V.layout(t.p.module.typeDecls(), t.stored[i]).? == .address) try t.read(.ptr, cell) else cell;
    }

    /// A definition of a binding: install in its owner home and select that place,
    /// or select the adapted operand with no install.
    fn define(t: *Translate, i: usize, row: F.Boundary, v: V.Value) Error!void {
        const types = t.p.module.typeDecls();
        const sel = row.select orelse return V.install(&t.g, types, t.stored[i], t.cells[i], v);
        switch (sel) {
            .operand => try V.install(&t.g, types, t.stored[i], t.cells[i], v),
            .home => {
                const owner = t.cursor.body.ownerHome(@fromBackingInt(@intCast(i))).?;
                try V.install(&t.g, types, owner.type, t.homeCell(i), v);
                if (t.homes[i]) |home_|
                    try V.install(&t.g, types, t.stored[i], t.cells[i], try V.readStored(&t.g, types, .{ .type = t.stored[i] }, owner.type, home_));
            },
        }
    }

    fn placeAddress(t: *Translate, place: F.PlaceId) Error!G.Value {
        return (try t.resolvePlace(place, null)).address(&t.g);
    }

    fn resolvePlace(t: *Translate, place: F.PlaceId, indices: ?*Indices) Error!Location {
        const table = t.cursor.body;
        const types = t.p.module.typeDecls();
        return switch (table.place(place)) {
            .binding => |b| .{ .cell = t.homes[@backingInt(b)] orelse try t.selected(@backingInt(b)) },
            .selection => |b| .{ .cell = try t.selected(@backingInt(b)) },
            .synthetic => |home| .{ .cell = V.address(t.temporaries[@backingInt(home.value)].?) },
            .projected => |p| blk: {
                // A value read already checked its projection. Assignment
                // destinations resolve separately, with their own index operands.
                if (indices == null) switch (p.step) {
                    .item, .raw_item, .indirection => break :blk .{ .cell = t.located[@backingInt(p.result.?)].? },
                    else => {},
                };
                const base, const ty = switch (p.base) {
                    .place => |id| .{ try (try t.resolvePlace(id, indices)).address(&t.g), F.ValueTypeId{ .source = table.placeType(id, types).? } },
                    .operand => |id| value: {
                        const v = t.temporaries[@backingInt(id)].?;
                        break :value .{ V.address(v), v.type };
                    },
                };
                break :blk switch (p.step) {
                    .field => |member| try t.fieldLocation(base, ty, member, null),
                    .variant_field => |f| try t.fieldLocation(base, ty, f.field, f.variant),
                    // A nullable view holds its payload's address; any other
                    // optional or result holds its payload at its start.
                    .payload => .{ .cell = if (p.base == .place and t.nullableHeld(p.base.place))
                        try t.read(.ptr, base)
                    else if (ty.source.isUnion())
                        try V.resultAddress(&t.g, types, ty, base, false)
                    else
                        base },
                    .error_arm => .{ .cell = try V.resultAddress(&t.g, types, ty, base, true) },
                    .item => |id| item: {
                        const input = indices.?;
                        while (input.rest[0] != .index) input.rest = input.rest[1..];
                        const step = input.rest[0].index;
                        input.rest = input.rest[1..];
                        const index = switch (input.mode) {
                            .evaluate => eval: {
                                if (t.cursor.next != @backingInt(id)) t.cursor.fail(id, "assignment index cursor is at {d}", .{t.cursor.next});
                                break :eval try t.expr(step.index);
                            },
                            .saved => t.temporaries[@backingInt(id)].?,
                        };
                        const stored: F.ValueTypeId = .{ .source = table.placeType(place, types).? };
                        std.debug.assert(D.layout(types, ty).?.stride.? == V.layout(types, stored).?.bytes().size);
                        const checked = try t.checkedItem(base, ty, index.repr.lane, step.loc);
                        break :item .{ .cell = checked };
                    },
                    else => unreachable,
                };
            },
        };
    }

    fn nullableHeld(t: *const Translate, place: F.PlaceId) bool {
        const held = t.heldType(place) orelse return false;
        return V.layout(t.p.module.typeDecls(), held).? == .nullable_address;
    }

    /// The type `resolvePlace`'s cell holds where it can differ from the
    /// place's declared type in view-ness: a binding's stored view, a
    /// temporary's, and their payloads, as a `??V` view holds its `?V` view.
    /// Null where the cell holds the declared type, whose optionals are tagged.
    fn heldType(t: *const Translate, place: F.PlaceId) ?F.ValueTypeId {
        const types = t.p.module.typeDecls();
        return switch (t.cursor.body.place(place)) {
            .binding => |b| if (t.homes[@backingInt(b)] != null) null else t.selectedType(@backingInt(b)),
            .selection => |b| t.selectedType(@backingInt(b)),
            .synthetic => |home| valueHeld(types, t.temporaries[@backingInt(home.value)].?),
            .projected => |p| if (p.step != .payload) null else payloadHeld(types, switch (p.base) {
                .place => |id| t.heldType(id),
                .operand => |id| valueHeld(types, t.temporaries[@backingInt(id)].?),
            } orelse return null),
        };
    }

    fn selectedType(t: *const Translate, i: usize) F.ValueTypeId {
        const stored = t.stored[i];
        const layout = V.layout(t.p.module.typeDecls(), stored).?;
        return if (layout == .address) layout.address else stored;
    }

    /// What a temporary's address holds: an object itself, or the object an
    /// addressed view points to. Null for a nullable view, whose address is
    /// already its payload's, of the declared type.
    fn valueHeld(types: V.Types, v: V.Value) ?F.ValueTypeId {
        return switch (v.repr) {
            .object => v.type,
            .backing => switch (V.layout(types, v.type).?) {
                .address => |stored| stored,
                else => null,
            },
            else => null,
        };
    }

    /// What a payload projection's cell holds, from what its base's holds.
    fn payloadHeld(types: V.Types, base: F.ValueTypeId) F.ValueTypeId {
        const payload = switch (F.layout(types, base)) {
            .optional => |o| o.payload,
            .result => |r| r.ok,
            else => unreachable,
        };
        const layout = V.layout(types, base).?;
        return if (layout == .nullable_address) V.layout(types, payload).?.address else payload;
    }

    fn fieldLocation(t: *Translate, base: G.Value, ty: F.ValueTypeId, index: u32, arm: ?u32) Error!Location {
        const types = t.p.module.typeDecls();
        const member = if (arm) |a| V.variantField(types, ty, a, index) else V.field(types, ty, index);
        var location = try t.memberLocation(base, member, index, arm);
        if (arm == null and !t.g.compact_copies) location.field = .{ .record = ty, .index = index };
        return location;
    }

    fn memberLocation(t: *Translate, base: G.Value, member: V.Member, index: u32, arm: ?u32) Error!Location {
        const cell = try V.projectedAddress(&t.g, base, member.offset, .{ .field = .{ .index = index, .arm = arm } });
        return .{ .cell = cell, .indirect = member.indirect };
    }

    fn partLocation(t: *Translate, ty: F.ValueTypeId, base: G.Value, path: []const C.Part) Error!Location {
        const types = t.p.module.typeDecls();
        var source = ty.source;
        var addr = base;
        var location: Location = .{ .cell = base };
        for (path, 0..) |part, i| {
            while (source.isOptional() or source.isUnion()) {
                if (source.isUnion()) addr = try V.resultAddress(&t.g, types, .{ .source = source }, addr, false);
                source = if (source.isOptional()) source.item() else source.unionValue();
            }
            const member = if (part.variant) |arm| V.variantField(types, .{ .source = source }, arm, part.field) else V.field(types, .{ .source = source }, part.field);
            location = try t.memberLocation(addr, member, part.field, part.variant);
            if (i + 1 < path.len) addr = try location.address(&t.g);
            source = member.source;
        }
        return location;
    }

    fn returnedPlace(t: *Translate, binding: u32, value: V.Value) Error!void {
        const layout = V.layout(t.p.module.typeDecls(), value.type).?;
        std.debug.assert(layout == .address);
        t.stored[binding] = value.type;
        t.cells[binding] = try V.reserve(&t.g, layout);
        try V.install(&t.g, t.p.module.typeDecls(), value.type, t.cells[binding], value);
    }

    fn localValue(t: *Translate, fact: F.Value, binding: F.BindingId) !V.Value {
        const i = @backingInt(binding);
        return V.readBinding(&t.g, t.p.module.typeDecls(), fact, t.stored[i], t.cells[i]);
    }

    fn taskRuntime(t: *Translate, op: G.Runtime, args: []const G.Value) Error!?G.Value {
        const call_: G.Op = .{ .runtime_call = .{ .callee = op, .args = try t.g.a.dupe(G.Value, args) } };
        if (@import("runtime.zig").shape(op).result) |lane| return try t.g.emit(lane, call_);
        try t.g.effect(call_);
        return null;
    }

    fn lock(t: *Translate, id: F.OccId, input: C.Lock) Error!void {
        const types = t.declaredTypes();
        const ty = t.cursor.value(@fromBackingInt(t.cursor.next)).type;
        const mutex = try t.exprTo(input.mutex, ty.withMode(.read_place));
        const hold = try t.storage(32, 8); // kova_native_hold
        const state = try t.read(.ptr, try V.field(types, mutex.type, input.state).address(&t.g, V.address(mutex)));
        const item = try t.read(.ptr, try V.field(types, mutex.type, input.value).address(&t.g, V.address(mutex)));
        const kind = declAt(types, mutex.type.source.namedIndex().?).drop_storage;
        const mode = try t.g.emit(V.scalar(.u32).?, .{ .iconst = switch (kind) {
            .mutex => 0,
            .rwmutex => if (input.read_only) 1 else 2,
            else => unreachable,
        } });
        const address = (try t.taskRuntime(.lock_acquire, &.{ hold, state, item, mode, try t.siteValue(input.loc) })).?;
        const binding: F.BindingId = @fromBackingInt(input.hold);
        try t.lock_holds.put(t.g.a, binding, hold);
        defer _ = t.lock_holds.remove(binding);
        try t.beginStorage(id, .acquisition);
        try t.write(t.cells[input.item], address);
        try t.scope(input.body, input.end);
        if (t.g.current != null) try t.actions(id, .scope_end) else t.noFallthrough(id, .scope_end);
    }

    fn groupHandle(t: *Translate, binding: F.BindingId) Error!G.Value {
        return t.read(.ptr, t.cells[@backingInt(binding)]);
    }

    fn takeGroupError(t: *Translate, handle: G.Value) Error!void {
        const payload = (try t.taskRuntime(.group_take_error, &.{handle})).?;
        const trace = if (t.p.trace) try t.taskRuntime(.error_trace_take, &.{handle}) else null;
        if (t.selected_error) |*sel| {
            sel.trace = trace;
            return t.takeSelectedError(sel, handle, payload);
        }
        const dest: F.ValueTypeId = .{ .source = C.Type.errorUnion(.void, t.group_error_type.?) };
        const ty = F.layout(t.declaredTypes(), dest).result.err;
        const value = try V.readStored(&t.g, t.declaredTypes(), .{ .type = ty }, ty, payload);
        t.group_error = try t.sum(dest, value, true, trace);
    }

    /// Move the failed task's error, of the type its tag selects, out of the
    /// record before the group closes and frees it.
    fn takeSelectedError(t: *Translate, sel: *SelectedError, handle: G.Value, payload: G.Value) Error!void {
        const types = t.declaredTypes();
        var extent: V.Extent = .{ .size = 1, .alignment = 1 };
        for (0..sel.types.len) |i| {
            const bytes = V.layout(types, sel.errorType(types, i)).?.bytes();
            extent = .{ .size = @max(extent.size, bytes.size), .alignment = @max(extent.alignment, bytes.alignment) };
        }
        sel.home = try t.storage(extent.size, extent.alignment);
        sel.index = try t.storage(8, 8);
        const join = try t.g.block();
        for (0..sel.types.len) |i| {
            const yes = try t.g.block();
            const no = try t.g.block();
            const tag = try t.g.emit(G.word, .{ .iconst = i + 1 });
            const failed = (try t.taskRuntime(.group_failed, &.{ handle, tag })).?;
            t.g.end(.{ .branch = .{ .cond = try t.g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ failed, try t.g.emit(G.word, .{ .iconst = 0 }) } } }), .yes = yes, .no = no } });
            t.g.begin(yes);
            try V.copyBytes(&t.g, sel.home, payload, V.layout(types, sel.errorType(types, i)).?.bytes());
            try t.write(sel.index, try t.g.emit(G.word, .{ .iconst = i }));
            t.g.end(.{ .jump = .{ .to = join } });
            t.g.begin(no);
        }
        t.g.end(.{ .panic = .{ .site = site(sel.loc), .reason = .{ .message = "missing task error tag" } } });
        t.g.begin(join);
    }

    /// A test's `try` at the group's `}` reports the selected error with its
    /// own type's display, then drops it, before the test's return. Its
    /// checked operand stands for the first error type only.
    fn selectedFailure(t: *Translate, id: F.OccId, op: @FieldType(C.Expr.Kind, "try")) Error!@FieldType(V.Value, "repr") {
        const sel = t.selected_error.?;
        const types = t.declaredTypes();
        const loc = op.loc;
        std.debug.assert(op.ret == null);
        const operand = t.cursor.take(.expression);
        t.cursor.finish(operand);
        const trace = if (t.p.trace) try t.errorTraceStep(sel.trace, loc, .@"task group") else null;
        const index = try t.read(G.word, sel.index);
        const join = try t.g.block();
        // No tag is out of range; that edge continues as the `try`'s success,
        // which the group's failure edge never reaches.
        const miss = try t.g.block();
        for (0..sel.types.len) |i| {
            const yes = try t.g.block();
            const no = if (i + 1 < sel.types.len) try t.g.block() else miss;
            const cond = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ index, try t.g.emit(G.word, .{ .iconst = i }) } } });
            t.g.end(.{ .branch = .{ .cond = cond, .yes = yes, .no = no } });
            t.g.begin(yes);
            try t.reportSelected(sel.errorType(types, i), sel.home, loc, trace);
            t.g.end(.{ .jump = .{ .to = join } });
            if (no != miss) t.g.begin(no);
        }
        t.g.begin(join);
        try t.actions(id, .failed_try);
        try t.endReturn(null);
        t.g.begin(miss);
        return .unit;
    }

    fn reportSelected(t: *Translate, ty: F.ValueTypeId, home: G.Value, loc: C.Loc, trace: ?G.Value) Error!void {
        const types = t.declaredTypes();
        const value = try V.readStored(&t.g, types, .{ .type = ty }, ty, home);
        try roots.recordTestError(&t.g, value, t.p.display(), site(loc), try t.siteValue(loc), trace);
        if (ty.needsDrop(types)) try t.p.drop(&t.g, ty, home);
    }

    fn group(t: *Translate, id: F.OccId, input: C.Group) Error!void {
        const cap = try t.expr(input.cap);
        const limit = if (input.limit) |x| try t.operandLane(x) else try t.g.emit(G.word, .{ .iconst = std.math.maxInt(u64) });
        const backing = try t.read(.ptr, V.address(cap));
        t.g.expose(backing);
        const io = try t.g.emit(.bool_, .{ .iconst = @intFromBool(!input.cpu) });
        const handle = (try t.taskRuntime(.cpu_group_open, &.{ backing, limit, io, try t.siteValue(input.loc) })).?;
        try t.write(t.cells[input.local], handle);
        const block = t.cursor.take(.block);
        try t.stmts(input.body);
        if (input.end) |end| t.g.drop_site = site(end);
        t.cursor.finish(block);
        if (t.g.current == null) {
            t.noFallthrough(block, .scope_end);
            t.noFallthrough(id, .group_success);
            if (input.fail != null and audit.enabled) {
                t.noFallthrough(id, .group_failure);
                t.consumption.deadSubtree(t.cursor.body.*, t.cursor.take(.expression));
            }
            return;
        }
        if (input.fail) |fail| {
            _ = try t.taskRuntime(.group_wait, &.{handle});
            const failed = (try t.taskRuntime(.group_failed, &.{ handle, try t.g.emit(G.word, .{ .iconst = 0 }) })).?;
            const bad = try t.g.block();
            const good = try t.g.block();
            t.g.end(.{ .branch = .{ .cond = try t.g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ failed, try t.g.emit(G.word, .{ .iconst = 0 }) } } }), .yes = bad, .no = good } });
            t.g.begin(bad);
            t.waited_group = @fromBackingInt(input.local);
            if (input.errors.len > 1) {
                t.selected_error = .{ .types = input.errors, .loc = input.loc };
            } else t.group_error_type = input.errors[0];
            try t.actions(id, .group_failure);
            t.waited_group = null;
            _ = try t.expr(fail);
            // This expression propagates the selected error. The success
            // edge of its generic `try` has no runtime predecessor.
            t.g.end(.{ .panic = .{ .site = site(input.loc), .reason = .{ .message = "missing selected task error" } } });
            t.group_error_type = null;
            t.group_error = null;
            t.selected_error = null;
            t.g.begin(good);
            t.waited_group = @fromBackingInt(input.local);
        }
        try t.actions(id, .group_success);
        t.waited_group = null;
        // Normal group outcomes contain the body cleanup, between the
        // publication/error take and the close. The lexical point names
        // that same suffix, not an additional destruction of the body.
        if (audit.enabled) t.consumption.noFallthrough(t.cursor.body.*, .{ .site = block, .role = .scope_end });
    }

    fn spawn(t: *Translate, id: F.OccId, input: C.Spawn) Error!void {
        const index = t.p.task_index.get(.{ .function = t.function, .lexical = t.lexical_entry, .site = id }).?;
        const record = t.p.tasks.items[index];
        const types = t.declaredTypes();
        const group_handle = try t.groupHandle(record.occurrence.group);
        const context = try t.storage(@max(1, record.bytes.size), record.bytes.alignment);
        var cap_offsets: std.ArrayList(u32) = .empty;
        const call_id = t.cursor.take(.call);
        const worker = t.p.index.get(record.worker).?;
        for (input.call.args, record.args, 0..) |operand, arg, ordinal| {
            const field = try V.itemAddress(&t.g, context, arg.offset);
            switch (arg.transport) {
                .list => |list| {
                    _ = try t.expr(operand);
                    try V.install(&t.g, types, arg.stored, field, t.temporaries[@backingInt(list.parent)].?);
                },
                // The record keeps the owner; the worker borrows it, or takes
                // an array's items, there, or reads a copy of its item.
                .retained, .array, .item => {
                    const view = try t.expr(operand);
                    const owner = if (arg.transport == .array) arg.transport.array else arg.capture.source.operand;
                    if (arg.transport == .item) {
                        const item = arg.transport.item;
                        try V.copyBytes(&t.g, try V.itemAddress(&t.g, context, item.offset), V.address(view), V.layout(types, item.type).?.bytes());
                    }
                    try V.install(&t.g, types, arg.stored, field, t.temporaries[@backingInt(owner)].?);
                },
                .value, .forward, .receiver => {
                    var lanes: [2]G.Value = undefined;
                    const n = try t.callOperand(worker, call_id, @intCast(ordinal), operand, &lanes, false);
                    const layout = V.layout(types, arg.stored).?;
                    if (!std.meta.eql(arg.stored, arg.formal)) {
                        // A borrow of plain data: the record keeps a copy of
                        // the value it reads, not its address.
                        const formal = V.layout(types, arg.formal).?;
                        const repr: @FieldType(V.Value, "repr") = if (formal.isHome()) .{ .object = .{ .address = lanes[0] } } else .{ .backing = lanes[0] };
                        try V.install(&t.g, types, arg.stored, field, V.fromFacts(.{ .type = arg.formal }, repr));
                    } else if (layout.isHome()) {
                        try V.copyBytes(&t.g, field, lanes[0], layout.bytes());
                    } else for (lanes[0..n], 0..) |lane, k| try t.write(try V.itemAddress(&t.g, field, 8 * k), lane);
                    if (arg.transport == .receiver) {
                        // The receiver's detached copy may be reused by the
                        // next pass; the record keeps its own.
                        const copy = arg.transport.receiver;
                        const data = try t.read(.ptr, lanes[0]);
                        try V.copyBytes(&t.g, try V.itemAddress(&t.g, context, copy.offset), data, V.layout(types, copy.type).?.bytes());
                    }
                    if (arg.capture.action == .narrow) try cap_offsets.append(t.g.a, arg.offset);
                },
            }
        }
        t.cursor.finish(call_id);
        if (record.publication) |publish| {
            // The publication callback owns the statement's points. The
            // parent saves its original storage and evaluates the indexes.
            const written = t.cursor.take(.statement);
            if (audit.enabled) t.consumption.deadSubtree(t.cursor.body.*, written);
            t.cursor.finish(written);
            for (input.slots, publish.slots) |slot, offset| {
                const value = try t.expr(slot);
                try t.write(try V.itemAddress(&t.g, context, offset), value.repr.lane);
            }
            const none = try t.g.emit(.ptr, .pnull);
            for (publish.bindings) |saved| {
                const i = @backingInt(saved.binding);
                std.debug.assert(t.cells[i] != unallocated_cell);
                const words = [Task.binding_words]?G.Value{ t.cells[i], t.homes[i], t.flags[i] };
                for (words, 0..) |word, k| {
                    if (word) |address| t.g.expose(address);
                    try t.write(try V.itemAddress(&t.g, context, saved.offset + 8 * k), word orelse none);
                }
                for (t.part_flags[i], Task.binding_words..) |flag, k| {
                    t.g.expose(flag);
                    try t.write(try V.itemAddress(&t.g, context, saved.offset + 8 * k), flag);
                }
            }
        }
        const nil = try t.g.emit(.ptr, .pnull);
        const caps = if (cap_offsets.items.len == 0) nil else try t.storage(@intCast(8 * cap_offsets.items.len), 8);
        for (cap_offsets.items, 0..) |offset, i| try t.write(try V.itemAddress(&t.g, caps, i * 8), try t.g.emit(G.word, .{ .iconst = offset }));
        const at = try t.siteValue(input.loc);
        const result_layout = V.layout(types, record.result).?;
        const task_args = [_]G.Value{
            group_handle,                                                                                                          context,                                                    try t.g.emit(G.word, .{ .iconst = record.bytes.size }),
            caps,                                                                                                                  try t.g.emit(G.word, .{ .iconst = cap_offsets.items.len }), at,
            try t.g.emit(G.word, .{ .iconst = @max(@as(u32, @intFromBool(result_layout != .unit)), result_layout.bytes().size) }), try t.g.emit(G.word, .{ .iconst = record.error_tag }),      try t.g.emit(G.word, .{ .iconst = record.bytes.alignment }),
        };
        const task_handle = if (t.p.trace) traced: {
            const offset = if (record.result.source.isUnion()) V.sumTagOffset(result_layout.bytes()) + 1 else 0;
            const tag = try t.g.emit(G.word, .{ .iconst = offset });
            break :traced (try t.taskRuntime(.task_prepare_traced, &(task_args ++ [1]G.Value{tag}))).?;
        } else (try t.taskRuntime(.task_prepare, &task_args)).?;
        for (record.args, 0..) |arg, i| if (arg.transport == .list) {
            try t.actionsAt(F.TaskRecord.argumentPoint(id, .task_enqueue, @intCast(i)));
        };
        _ = try t.taskRuntime(.task_enqueue, &.{
            group_handle,                                                                 task_handle,                                                                          try t.taskAddress(index, .run),                                              at,                                     try t.taskSite(record.worker, input.loc),
            if (record.result.needsDrop(types)) try t.taskAddress(index, .drop) else nil, if (record.hasCallback(.discard, types)) try t.taskAddress(index, .discard) else nil, if (record.publication != null) try t.taskAddress(index, .publish) else nil, try t.g.emit(G.word, .{ .iconst = 0 }), try t.g.emit(G.word, .{ .iconst = 0 }),
        });
    }

    /// In development, the epoll watchdog names a task that holds an I/O
    /// thread by its function and spawn site: `struct kova_io_site`.
    fn taskSite(t: *Translate, worker: u32, loc: C.Loc) Error!G.Value {
        if (!t.p.trace) return t.g.emit(.ptr, .pnull);
        const zeros: [16]u8 = @splat(0);
        return t.g.emit(.ptr, .{ .static_addr = .{ .bytes = try t.g.a.dupe(u8, &zeros), .alignment = 8, .texts = try t.g.a.dupe(G.Static.Text, &.{
            .{ .offset = 0, .bytes = try t.p.traceName(t.p.module.functionAt(worker).*) },
            .{ .offset = 8, .bytes = try std.fmt.allocPrint(t.g.a, "{s}:{d}:{d}", .{ loc.file, loc.line, loc.col }) },
        }) } });
    }

    fn savedWord(t: *Translate, record: G.Value, offset: u64) Error!G.Value {
        return t.read(.ptr, try V.itemAddress(&t.g, record, offset));
    }

    fn taskAddress(t: *Translate, index: usize, role: Task.Callback) Error!G.Value {
        return t.g.emit(.ptr, .{ .outline_addr = t.p.taskOutline(index, role) });
    }

    /// Find the last declaration and its field stores. The occurrence
    /// facts below decide which operands and exits can use its destination.
    fn tryReturnTail(statements: []const C.Stmt) ?usize {
        if (statements.len < 2 or statements[statements.len - 1] != .ret) return null;
        var local: ?u32 = null;
        var i = statements.len - 1;
        while (i > 0) {
            i -= 1;
            switch (statements[i]) {
                .local => |decl| return if ((local orelse decl.local) == decl.local and decl.value != null) i else null,
                .assign => |a| {
                    if ((local orelse a.local) != a.local or a.bind != null or a.func != null or a.path.len != 1 or a.path[0] != .field) return null;
                    local = a.local;
                },
                else => return null,
            }
        }
        return null;
    }

    /// Only detached scalars and the inline bases of their field reads can
    /// occur here: no call operands, early exits or exposed addresses.
    fn tailScalar(table: *const F.Body, rhs: F.OccId) bool {
        if (V.scalar(table.value(rhs).?.type.source) == null) return false;
        const end = table.occurrence(rhs).?.end;
        for (@backingInt(rhs)..end) |at| {
            const id: F.OccId = @fromBackingInt(@intCast(at));
            const row = table.occurrence(id) orelse continue;
            if (row.meta.role != .expression or table.actionsAt(.{ .site = id, .role = .failed_try }) != null) return false;
            if (table.boundaryAt(id, 0)) |use| if (use.role == .foreign_argument) return false;
            const fact = table.value(id).?;
            switch (fact.type.mode) {
                .value, .copy => if (V.scalar(fact.type.source) != null) continue,
                .read_view => {}, // Admitted only as the base of a field read below.
                else => return false,
            }
            const place = fact.place orelse return false;
            const parent = table.value(row.parent) orelse return false;
            const projection = table.place(parent.place orelse return false);
            if (projection != .projected or projection.projected.step != .field or
                projection.projected.base != .place or projection.projected.base.place != place) return false;
        }
        return true;
    }

    fn tryBindingTarget(t: *const Translate, id: F.OccId, local: u32, updates: usize, home: G.Value, dest: F.ValueTypeId) ?ReturnTarget {
        const types = t.declaredTypes();
        const leaf = F.layout(types, dest).result.ok;
        if (leaf.mode != .value or !V.plainObject(types, leaf) or V.layout(types, leaf).?.bytes().size < V.inline_bytes) return null;
        const row = t.cursor.boundary(id, 0);
        if (row.select != null or t.cells[local] != unallocated_cell or !std.meta.eql(t.stored[local], leaf)) return null;
        var ahead = t.cursor;
        const initializer = ahead.take(.expression);
        if (!std.meta.eql(ahead.value(initializer).type, leaf) or !t.forwardsExpression(initializer) or
            ahead.body.actionsAt(.{ .site = initializer, .role = .failed_try }) == null) return null;
        const table = ahead.body;
        ahead.finish(id);
        for (0..updates) |_| {
            const update = ahead.take(.statement);
            if (!tailScalar(table, ahead.boundary(update, 0).input)) return null;
            ahead.finish(update);
        }
        const returned = ahead.take(.statement);
        const result = table.boundaryAt(returned, 0) orelse return null;
        const inject = table.boundaryAt(result.input, 0) orelse return null;
        if (inject.adjustment != .inject_success or !std.meta.eql(ahead.value(inject.input).type, leaf)) return null;
        // The return may read a different value. It must not evaluate
        // anything that could expose the local before replacing its bytes.
        if (table.occurrence(inject.input).?.end != @backingInt(inject.input) + 1 or t.hasReturnWork(returned, .returned)) return null;
        return .{ .home = home, .type = dest };
    }

    fn stmts(t: *Translate, statements: []const C.Stmt) Error!void {
        const dest = t.closure_result orelse t.entry().result;
        const home = if (t.p.optimise.tagged_return_home and dest.mode == .value and dest.source.isUnion()) t.privateResultOutput() else null;
        const tail = if (home != null) tryReturnTail(statements) else null;
        var placed: ?G.Value = null;
        for (statements, 0..) |s, i| {
            const id = t.cursor.take(.statement);
            // A drop at the statement's end, or as it reassigns or leaves, names its
            // line; where the statement has none, the latest call's.
            t.g.drop_site = if (s.location()) |at| site(at.*) else null;
            if (t.g.current != null) {
                const target = if (tail == i) t.tryBindingTarget(id, s.local.local, statements.len - i - 2, home.?, dest) else null;
                if (target) |out| {
                    try t.tryBinding(id, s.local, .{ .target = out, .placed = &placed });
                } else if (placed != null and i + 1 == statements.len) {
                    try t.returnStmt(id, s.ret.value, placed);
                } else try t.statement(id, s);
                if (t.g.current != null) try t.actions(id, .expression_end) else t.noFallthrough(id, .expression_end);
            } else if (audit.enabled) t.consumption.deadSubtree(t.cursor.body.*, id);
            t.cursor.finish(id);
        }
    }

    fn tryBinding(t: *Translate, id: F.OccId, local: C.LocalInit, binding: TryBinding) Error!void {
        const input = try t.exprWithOutput(local.value.?, null, null, null, &.{ .try_binding = binding });
        if (binding.placed.*) |payload| {
            try t.chosen.append(t.g.a, local.local);
            t.cells[local.local] = payload;
        } else try t.declare(t.cursor.boundary(id, 0), input);
        try t.actions(id, .install);
    }

    fn statement(t: *Translate, id: F.OccId, s: C.Stmt) Error!void {
        switch (s) {
            .local => |x| {
                const v = if (x.value) |initializer| try t.expr(initializer) else null;
                if (t.g.current == null) return;
                if (v) |input| {
                    try t.declare(t.cursor.boundary(id, 0), input);
                } else try t.beginStorage(id, .install);
                // An uninitialized owner declares a dead cell on every entry.
                try t.actions(id, .install);
            },
            .assign => |x| try t.assign(id, x),
            .copy_run => |x| try t.copyRun(x),
            .ret => |r| try t.returnStmt(id, r.value, null),
            .yield => |y| try t.yieldValue(id, y),
            .lock => |input| try t.lock(id, input),
            .group => |input| try t.group(id, input),
            .spawn => |input| try t.spawn(id, input),
            .iterate => |iter| try t.iterate(id, iter),
            .call => |c| _ = try t.call(c),
            .eval => |x| _ = try t.expr(x),
            .debug_print => |line| {
                const value = try t.expr(line);
                try Text.call(&t.g, .debug_text, &.{V.address(value)});
            },
            .block => |b| try t.scope(b.stmts, b.end),
            .@"if" => |x| try t.branches(x),
            .match => |x| try t.match(id, x),
            .loop => |x| try t.repeat(id, x),
            .range => |x| try t.range(id, x),
            .each => |x| try t.each(id, x),
            .ptr_free => |x| {
                const value = try t.expr(x);
                try t.g.effect(.{ .runtime_call = .{ .callee = .free, .args = try t.g.a.dupe(G.Value, &.{value.repr.lane}) } });
            },
            .ptr_copy => |x| try t.copyRaw(x),
            .adopt_run => try t.adoptRun(id),
            .ptr_write => |x| {
                const pointer = try t.expr(x.ptr);
                const value = try t.expr(x.value);
                if (t.g.current == null) return;
                try t.accessLine(x.ptr.location());
                try V.install(&t.g, t.p.module.typeDecls(), V.pointee(t.p.module.typeDecls(), pointer.type).?, pointer.repr.lane, value);
                try t.actions(id, .install);
            },
            .@"break" => {
                try t.actions(id, .break_);
                if (t.loop) |*loop| {
                    loop.breaks = true;
                    t.g.end(.{ .jump = .{ .to = loop.leave } });
                } else try t.endStatus(1);
            },
            .@"continue" => {
                try t.actions(id, .continue_);
                if (t.loop) |loop| t.g.end(.{ .jump = .{ .to = loop.head } }) else try t.endStatus(0);
            },
            .panic => |x| {
                const reason: @FieldType(G.Panic, "reason") = if (x.message) |message| blk: {
                    const value = try t.expr(message);
                    break :blk .{ .dynamic = try t.read(.ptr, V.address(value)) };
                } else .{ .message = x.reason };
                if (audit.enabled) {
                    const point: F.Point = .{ .site = id, .role = .fatal };
                    var rows = t.cursor.body.actionsAt(point) orelse t.actionError(point, "fatal point is absent", null);
                    if (rows.next(t.declaredTypes())) |row| t.actionError(point, "fatal edge must not unwind", row[0].position);
                }
                t.g.end(.{ .panic = .{ .site = site(x.loc), .reason = reason } });
            },
        }
    }

    fn assign(t: *Translate, id: F.OccId, x: C.Assign) Error!void {
        const table = t.cursor.body;
        const types = t.p.module.typeDecls();
        const dest = t.cursor.boundary(id, 0);
        const rhs = if (x.rhsFirst()) try t.expr(x.value) else null;
        const dest_id = t.cursor.take(.destination);
        const destination = t.cursor;
        t.cursor.finish(dest_id);
        if (dest.destination == .binding) {
            const v = rhs.?;
            try t.actions(id, .before_replace);
            try t.define(@backingInt(dest.destination.binding), dest, v);
            try t.actions(id, .install);
            return;
        }
        const target = t.cursor.value(dest.destination.place).place orelse t.cursor.fail(dest.destination.place, "assignment destination has no place", .{});
        const ty = storageType(table.destinationType(dest));
        const indices: Indices = .{ .rest = x.path, .mode = if (x.rhsFirst()) .evaluate else .saved };
        const old = if (!x.rhsFirst()) blk: {
            try t.evaluateAssignmentIndices(destination, x.path);
            const loc = try t.assignmentLocation(destination, target, x, indices);
            break :blk try V.snapshot(&t.g, types, .{ .type = ty }, try loc.address(&t.g));
        } else null;
        var v = rhs orelse try t.expr(x.value);
        // The RHS may replace the backing or change its length. Read the
        // destination anew, with the already evaluated index operands.
        const location = try t.assignmentLocation(destination, target, x, indices);
        if (x.op) |op| {
            const prior = old orelse try V.snapshot(&t.g, types, .{ .type = ty }, try location.address(&t.g));
            const loc = site(x.loc);
            v = if (x.func) |f|
                try t.compoundCall(f, .{ prior, v }, loc)
            else if (ty.source.isLanes())
                V.fromFacts(.{ .type = ty }, try Intrinsic.vectorBinary(&t.g, types, ty, plan.vectorOperator(op, ty.source).?, prior, v, loc))
            else
                V.fromFacts(.{ .type = ty }, .{ .lane = try t.binaryLanes(op, .{ prior.repr.lane, v.repr.lane }, loc) });
        }
        t.replacement = .{ .site = id, .place = target, .location = location };
        try t.actions(id, .before_replace);
        t.replacement = null;
        if (table.replacementAt(id)) |row| if (row.rebuild_indirect) {
            const live = t.part_flags[@backingInt(row.root)][row.exact.?];
            // Keep an existing box in place. A take has cleared the flag and
            // freed the allocation, so never follow that slot on the dead edge.
            const allocate = try t.g.block();
            const ready = try t.g.block();
            t.g.end(.{ .branch = .{ .cond = try t.read(.bool_, live), .yes = ready, .no = allocate } });
            t.g.begin(allocate);
            const box = try V.resize(&t.g, try t.g.emit(.ptr, .pnull), try t.g.emit(G.word, .{ .iconst = 1 }), V.layout(types, ty).?.bytes(), try t.siteValue(x.loc));
            try t.write(location.cell, box);
            t.g.end(.{ .jump = .{ .to = ready } });
            t.g.begin(ready);
        };
        widened: {
            const f = location.field orelse break :widened;
            const stored = V.fieldStore(types, f.record, f.index) orelse break :widened;
            const lane = V.entryLane(types, ty) orelse break :widened;
            try t.write(location.cell, try V.widen(&t.g, try V.laneOf(&t.g, types, ty, v), lane, stored));
            try t.actions(id, .install);
            return;
        }
        try V.install(&t.g, types, ty, try location.address(&t.g), v);
        try t.actions(id, .install);
    }

    fn compoundCall(t: *Translate, function: u32, inputs: [2]V.Value, at: G.Site) !V.Value {
        const callee = t.p.index.get(function).?;
        const spec = t.p.entries.items[@backingInt(callee)];
        const facts = requiredFacts(t.p.module.functionAt(function).body.facts);
        const types = t.p.module.typeDecls();
        const args = try t.g.a.alloc(G.Value, spec.shape.?.params.len);
        const home = if (spec.result_home) try V.freshHome(&t.g, types, spec.result, .binding) else null;
        if (home) |reserved| args[0] = reserved.address;
        const start: usize = @intFromBool(home != null);
        for (inputs, args[start..], 0..) |input, *arg, i| {
            arg.* = try V.callOperand(&t.g, types, facts.binding(facts.formal(@intCast(i))).type, input);
        }
        const call_op: G.Op = .{ .call = .{ .callee = callee, .args = args, .site = at } };
        if (home) |reserved| {
            try t.g.effect(call_op);
            return .{ .type = spec.result, .repr = .{ .object = reserved } };
        }
        return .{ .type = spec.result, .repr = .{ .lane = try t.g.emit(spec.shape.?.result.?, call_op) } };
    }

    fn evaluateAssignmentIndices(t: *Translate, destination: Cursor, path: []const C.Step) Error!void {
        const next = t.cursor;
        t.cursor = destination;
        defer t.cursor = next;
        for (path) |step| if (step == .index) {
            _ = try t.expr(step.index.index);
        };
    }

    fn assignmentLocation(t: *Translate, destination: Cursor, target: F.PlaceId, x: C.Assign, operands: Indices) Error!Location {
        const next = t.cursor;
        t.cursor = destination;
        defer t.cursor = next;
        if (x.bind) |bind| try t.returnedPlace(x.local, try t.expr(bind));
        var indices = operands;
        return t.resolvePlace(target, &indices);
    }

    const ReturnTarget = struct {
        home: G.Value,
        type: F.ValueTypeId,
        /// Set when the success local and its enclosing result are already installed.
        placed: ?G.Value = null,
    };

    const TryBinding = struct { target: ReturnTarget, placed: *?G.Value };

    const ExprOutput = union(enum) {
        return_result: ReturnTarget,
        /// `type`, where given, is what the home holds exactly: a direct
        /// call of that result type writes it there as its own result home.
        arm: struct { home: G.Value, forward: ?ReturnTarget, type: ?F.ValueTypeId = null, placed: ?G.Value = null },
        forward_call: ReturnTarget,
        try_binding: TryBinding,
        /// The literal prong can also pass its bytes to an equality consumer.
        short_string: *?[]const u8,

        fn armHome(out: ?*const ExprOutput) ?G.Value {
            return if (out) |dest| if (dest.* == .arm) dest.arm.home else null else null;
        }

        fn placedArm(out: ?*const ExprOutput) ?G.Value {
            return if (out) |dest| if (dest.* == .arm) dest.arm.placed else null else null;
        }

        /// The fresh home a direct call's result can be written in.
        fn callHome(out: ?*const ExprOutput) ?ReturnTarget {
            const dest = out orelse return null;
            return switch (dest.*) {
                .forward_call => |target| target,
                .arm => |arm| if (arm.type) |ty| .{ .home = arm.home, .type = ty } else null,
                .return_result, .try_binding, .short_string => null,
            };
        }
    };

    fn returnStmt(t: *Translate, id: F.OccId, operand: ?*const C.Expr, placed: ?G.Value) Error!void {
        const dest = t.closure_result orelse t.entry().result;
        const ret = if (operand) |x| value: {
            t.checkOutputOperand(id);
            const types = t.declaredTypes();
            const tagged = (t.p.optimise.tagged_return_home and dest.source.isUnion() and dest.mode == .value) or
                (t.p.optimise.optional_result_home and V.wideRecordOptional(types, dest));
            const record = t.recordHome(dest);
            const target: ?ReturnTarget = if (tagged or record) target: {
                const home = t.privateResultOutput() orelse break :target null;
                break :target if (t.hasReturnWork(id, .returned)) null else .{ .home = home, .type = dest, .placed = placed };
            } else null;
            // A record is built in the result home as a fresh arm is.
            const output: ?ExprOutput = if (target) |out| if (record) .{ .arm = .{ .home = out.home, .forward = null, .type = dest } } else .{ .return_result = out } else null;
            const value = try t.exprWithOutput(x, dest, null, null, if (output) |*out| out else null);
            if (target) |out| if (value.repr == .object and value.repr.object.address == out.home) {
                try t.actions(id, .returned);
                t.g.end(.{ .ret = null });
                return;
            };
            break :value value;
        } else null;
        // Every return puts its value in the result before its drops: one read where it lies,
        // as a primitive a call marked `in` gives of a local (`first(xs)`, `m.at(k)`), would
        // otherwise read the place the drops free.
        const lane = if (ret) |v| try t.deliverReturn(v) else null;
        try t.actions(id, .returned);
        try t.finishReturn(dest, lane);
    }

    /// Unlike a continuation's shared result slot, the private ABI's hidden
    /// destination is fresh and disjoint from all inputs (including backing).
    fn privateResultOutput(t: *const Translate) ?G.Value {
        if (!t.bounds or t.p.trace or t.in_pass != null or t.producer != null or t.reader_buffer != null) return null;
        return t.output;
    }

    fn hasReturnWork(t: *const Translate, id: F.OccId, role: F.Point.Role) bool {
        if (t.text_loop != null) return true;
        var rows = t.cursor.body.actionsAt(.{ .site = id, .role = role }) orelse return false;
        while (rows.next(t.declaredTypes())) |row| switch (row[1].kind) {
            // Type/move bookkeeping, and sanitizer-only lifetimes.
            .end_borrow, .transfer, .end_storage => {},
            else => return true,
        };
        return false;
    }

    fn forwardsExpression(t: *const Translate, id: F.OccId) bool {
        return !t.hasReturnWork(id, .acquisition) and !t.hasReturnWork(id, .expression_end);
    }

    fn forwardCallOutput(t: *const Translate, id: F.OccId, fact: F.Value, c: C.Call, dest: ReturnTarget) ?G.Value {
        if (c.through != null or !std.meta.eql(fact.type, dest.type)) return null;
        const spec = t.p.entries.items[@backingInt(t.p.index.get(c.func).?)];
        // Written entries construct an exact result: inactive bytes and the
        // active arm's skipped tag padding start at zero, for either outcome.
        if (!spec.result_home or !std.meta.eql(spec.result, dest.type) or spec.intrinsic != null or spec.os != null or spec.dispatch_slot != null) return null;
        return if (t.forwardsExpression(id)) dest.home else null;
    }

    fn constructResultReturn(t: *Translate, id: F.OccId, fact: F.Value, operand: ?*const C.Expr, failed: bool, dest: ReturnTarget) Error!?@FieldType(V.Value, "repr") {
        if (!std.meta.eql(fact.type, dest.type) or !t.forwardsExpression(id)) return null;
        const types = t.declaredTypes();
        const shape = F.layout(types, dest.type).result;
        const leaf = if (failed) shape.err else shape.ok;
        var pending: ?V.Value = null;
        if (operand) |x| {
            var cursor = t.cursor;
            const leaf_id = cursor.take(.expression);
            if (!std.meta.eql(cursor.value(leaf_id).type, leaf) or !t.forwardsExpression(leaf_id)) return null;
            const home = try V.resultAddress(&t.g, types, dest.type, dest.home, failed);
            const placed = if (failed) null else dest.placed;
            const value = try t.exprWithOutput(x, null, null, null, &.{ .arm = .{ .home = home, .forward = if (failed) null else dest, .placed = placed } });
            if (std.meta.eql(value.type, dest.type)) return value.repr; // Forwarded a whole result.
            if (value.repr == .object and value.repr.object.address == placed) return .{ .object = .{ .address = dest.home } };
            if (value.repr != .object or value.repr.object.address != home) pending = value;
        }
        try V.finishResult(&t.g, types, dest.type, dest.home, pending, failed, .preserve);
        return .{ .object = .{ .address = dest.home } };
    }

    /// A returned present optional of a direct call's result is built in the
    /// result home: the callee writes the payload there, then the tag.
    fn someResultReturn(t: *Translate, id: F.OccId, fact: F.Value, operand: *const C.Expr, dest: ReturnTarget) Error!?@FieldType(V.Value, "repr") {
        if (!std.meta.eql(fact.type, dest.type) or !t.forwardsExpression(id)) return null;
        const types = t.declaredTypes();
        const payload = F.layout(types, dest.type).optional.payload;
        var cursor = t.cursor;
        const leaf_id = cursor.take(.expression);
        if (!std.meta.eql(cursor.value(leaf_id).type, payload) or !t.forwardsExpression(leaf_id)) return null;
        const value = try t.exprWithOutput(operand, payload, null, null, &.{ .forward_call = .{ .home = dest.home, .type = payload } });
        // Any other payload is wrapped where it is and returned as before.
        if (value.repr != .object or value.repr.object.address != dest.home) return (try V.optionalSome(&t.g, types, dest.type, value)).repr;
        return (try V.optionalSomeAt(&t.g, types, dest.type, dest.home, value)).repr;
    }

    fn endReturn(t: *Translate, v: ?V.Value) !void {
        const dest = t.closure_result orelse t.entry().result;
        const lane = if (v) |value| try t.deliverReturn(value) else null;
        try t.finishReturn(dest, lane);
    }

    /// Installs the returned value in the result home, or reads the lane
    /// returned by value (null where the result goes in the home).
    fn deliverReturn(t: *Translate, v: V.Value) !?G.Value {
        const dest = t.closure_result orelse t.entry().result;
        if (v.repr == .backing) t.g.expose(v.repr.backing);
        if (t.output) |home| {
            try V.install(&t.g, t.p.module.typeDecls(), dest, home, v);
            return null;
        }
        if (t.in_pass != null or t.producer != null) return null;
        return V.transfer(&t.g, t.p.module.typeDecls(), dest, v);
    }

    fn finishReturn(t: *Translate, dest: F.ValueTypeId, lane: ?G.Value) !void {
        if (t.output) |home| if (t.reader_buffer) |buf| try t.checkReaderResult(dest, home, buf);
        var text = t.text_loop;
        while (text) |loop| : (text = loop.outer) try t.dropLoopText(loop.buffers);
        if (t.in_pass != null) {
            try t.endStatus(2);
        } else if (t.producer != null) {
            try t.endStatus(0);
        } else t.g.end(.{ .ret = lane });
    }

    fn checkReaderResult(t: *Translate, dest: F.ValueTypeId, home: G.Value, buf: D.Run) !void {
        const types = t.p.module.typeDecls();
        const ok = F.layout(types, dest).result.ok;
        const payload = F.layout(types, ok).optional.payload;
        const done = try t.g.block();
        const success = try t.g.block();
        const present = try t.g.block();
        const result: V.Value = .{ .type = ok, .repr = .{ .object = .{ .address = home } } };
        t.g.end(.{ .branch = .{ .cond = try t.read(.bool_, try V.sumTag(&t.g, types, dest, home)), .yes = done, .no = success } });
        t.g.begin(success);
        t.g.end(.{ .branch = .{ .cond = try V.present(&t.g, types, result), .yes = present, .no = done } });
        t.g.begin(present);
        const piece = try D.layout(types, payload).?.project(&t.g, home);
        const zero = try t.g.emit(G.word, .{ .iconst = 0 });
        try t.readerRequires(try t.g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ piece.count, zero } } }), "gave an empty piece");
        const start = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ piece.items, buf.items } } });
        const fits = try t.g.emit(.bool_, .{ .compare = .{ .op = .le, .operands = .{ piece.count, buf.count } } });
        try t.readerRequires(start, "gave a piece that is not a prefix of buf");
        try t.readerRequires(fits, "gave a piece that is not a prefix of buf");
        t.g.end(.{ .jump = .{ .to = done } });
        t.g.begin(done);
    }

    fn readerRequires(t: *Translate, condition: G.Value, message: []const u8) !void {
        const reader = t.p.module.functionAt(t.function).reader_read.?;
        const pass = try t.g.block();
        const fail = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = condition, .yes = pass, .no = fail } });
        t.g.begin(fail);
        const reason = try std.fmt.allocPrint(t.g.a, "{s}: std::Reader.read {s}", .{ reader.name, message });
        t.g.end(.{ .panic = .{ .site = site(reader.loc), .reason = .{ .message = reason } } });
        t.g.begin(pass);
    }

    fn yieldValue(t: *Translate, id: F.OccId, y: C.Yield) Error!void {
        const producer = t.producer.?;
        const arg = if (t.recordHome(producer.item)) arg: {
            // A wide record is built in the item's home, which no pass writes.
            t.checkOutputOperand(id);
            const types = t.p.module.typeDecls();
            const home = try V.reserveTyped(&t.g, V.layout(types, producer.item).?, producer.item);
            const v = try t.exprWithOutput(y.value, producer.item, null, null, &.{ .arm = .{ .home = home, .forward = null, .type = producer.item } });
            if (v.repr != .object or v.repr.object.address != home) try V.install(&t.g, types, producer.item, home, v);
            break :arg home;
        } else (try V.transfer(&t.g, t.p.module.typeDecls(), producer.item, try t.outputOperand(id, producer.item, y.value))).?;
        const args = try t.g.a.dupe(G.Value, &.{ producer.context, arg });
        const shape: G.Shape = .{ .params = try t.g.a.dupe(G.Ty, &.{ .ptr, t.g.ty(arg) }), .result = G.status };
        try t.actions(id, .yielded);
        // The pass is the loop's body: it inherits the site the loop's caller gave, and only
        // this frame's line in the trace names the `yield`.
        var at = site(y.loc);
        at.relayed = true;
        const outcome = try t.g.emit(G.status, .{ .call_indirect = .{ .code = producer.code, .shape = shape, .args = args, .site = at } });
        const keep_going = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ outcome, try t.status(0) } } });
        const more = try t.g.block();
        const finish = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = keep_going, .yes = more, .no = finish } });
        t.g.begin(finish);
        try t.actions(id, .stopped);
        if (t.in_pass != null) {
            // Return from the enclosing producer, relaying its caller's
            // status separately from the inner iterator's own status.
            try t.write(producer.stop, outcome);
            try t.endStatus(2);
        } else t.g.end(.{ .ret = outcome });
        t.g.begin(more);
        try t.actions(id, .resumed);
    }

    fn captureFlag(t: *const Translate, binding: F.BindingId) ?usize {
        const index = @backingInt(binding);
        return if (t.flags[index] != null) index else null;
    }

    fn iterate(t: *Translate, id: F.OccId, x: C.Iterate) Error!void {
        const pass_id = t.p.pass_index.get(.{ .function = t.function, .lexical = t.lexical_entry, .site = id }).?;
        const pass = t.p.passes.items[@backingInt(pass_id)];
        const call_id = t.cursor.take(.call);
        const callee = t.p.index.get(x.call.func).?;
        const args = try t.g.a.alloc(G.Value, t.p.entries.items[@backingInt(callee)].shape.?.params.len);
        var n: usize = 0;
        const mark = t.write_backs.items.len;
        for (x.call.args, 0..) |arg, i| {
            n += try t.callOperand(callee, call_id, @intCast(i), arg, args[n..], false);
        }
        t.cursor.finish(call_id);
        const types = t.p.module.typeDecls();
        const logical_result = t.closure_result orelse t.entry().result;
        const result_layout = V.layout(types, logical_result).?;
        // Nested continuations share the final destination. It is separate
        // from every checked local or yield's transport home.
        const home = if (t.in_pass != null) t.output else if (result_layout != .unit) try V.reserveTyped(&t.g, result_layout, logical_result) else null;
        const list = t.cursor.body.capturesAt(id);
        var words: u32 = @intFromBool(home != null);
        if (t.producer != null) words += 3;
        if (pass.facts.index != null) words += 1;
        if (list) |caps| {
            var it = caps;
            while (it.next()) |capture| {
                words += 1;
                if (t.homes[@backingInt(capture.source.binding)] != null) words += 1;
                if (t.captureFlag(capture.source.binding) != null) words += 1;
                words += @intCast(t.part_flags[@backingInt(capture.source.binding)].len);
            }
        }
        var env: PassContext = .{ .base = try t.storage(@max(1, words) * 8, 8) };
        if (home) |result| try env.store(t, result);
        if (t.producer) |producer| {
            try env.store(t, producer.code);
            try env.store(t, producer.context);
            try env.store(t, producer.stop);
        }
        if (pass.facts.index != null) try env.store(t, try t.g.emit(G.word, .{ .iconst = 0 }));
        if (list) |caps| {
            var it = caps;
            while (it.next()) |capture| {
                const binding = capture.source.binding;
                const i = @backingInt(binding);
                const cell = switch (capture.action) {
                    .snapshot => snap: {
                        const copy = try V.reserveTyped(&t.g, V.layout(types, capture.type).?, capture.type);
                        const value = try t.localValue(.{ .type = capture.type }, binding);
                        try V.install(&t.g, types, capture.type, copy, value);
                        break :snap copy;
                    },
                    .share_cell, .forward => t.cells[i],
                    .take, .narrow => unreachable,
                };
                t.g.expose(cell);
                try env.store(t, cell);
                if (t.homes[i]) |owner| {
                    t.g.expose(owner);
                    try env.store(t, owner);
                }
                if (t.captureFlag(binding)) |flag| try env.store(t, t.flags[flag].?);
                // A shared cell's tracked parts keep the caller's flags.
                for (t.part_flags[i]) |flag| try env.store(t, flag);
            }
        }
        args[n] = try t.g.emit(.ptr, .{ .outline_addr = pass_id });
        args[n + 1] = env.base;
        try t.activateWriteBacks(mark);
        const out = try t.g.emit(G.status, .{ .call = .{ .callee = callee, .args = args, .site = if (x.call.location()) |loc| site(loc) else null } });
        try t.writeBack(mark);
        try t.actions(call_id, .call_return);
        const returned = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ out, try t.status(2) } } });
        const return_block = try t.g.block();
        const done = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = returned, .yes = return_block, .no = done } });
        t.g.begin(return_block);
        try t.actions(id, .iterator_returned);
        if (t.in_pass != null) {
            try t.endStatus(2);
        } else if (t.producer) |producer| {
            // A bare return exhausts this producer (zero); a stopped yield
            // instead relays the status from the producer's caller.
            t.g.end(.{ .ret = try t.read(G.status, producer.stop) });
        } else {
            const result = if (home) |addr| try V.snapshot(&t.g, types, .{ .type = logical_result }, addr) else null;
            try t.endReturn(result);
        }
        t.g.begin(done);
        try t.actions(id, .loop_exhausted);
        t.cursor.finish(pass.facts.scope);
    }

    fn scope(t: *Translate, ss: []const C.Stmt, end: ?C.Loc) Error!void {
        const block = t.cursor.take(.block);
        try t.scopeBody(block, ss, null, end);
    }

    /// The block's drops name its `}`, else the line of the statement it is in,
    /// which the statement's own drops after it name again.
    fn scopeBody(t: *Translate, block: F.OccId, ss: []const C.Stmt, loop_site: ?F.OccId, end: ?C.Loc) Error!void {
        const opened = t.g.drop_site;
        try t.stmts(ss);
        if (end) |at| t.g.drop_site = site(at) else t.g.drop_site = opened;
        try t.scopeExit(block, loop_site);
        t.g.drop_site = opened;
        t.cursor.finish(block);
    }

    fn scopeExit(t: *Translate, block: F.OccId, loop_site: ?F.OccId) Error!void {
        if (t.g.current == null) {
            t.noFallthrough(block, .scope_end);
            if (loop_site) |id| t.noFallthrough(id, .loop_backedge);
            return;
        }
        try t.actions(block, .scope_end);
        if (audit.enabled) if (loop_site) |id| {
            // These two facts rows name the same edge. Do not drop twice:
            // credit the backedge only for the identical scope-end sequence.
            const table = t.cursor.body.*;
            const point: F.Point = .{ .site = id, .role = .loop_backedge };
            const i = table.cleanupIndex(point) orelse t.actionError(point, "exit point is absent", null);
            const scope_point: F.Point = .{ .site = block, .role = .scope_end };
            const scope_actions = table.actionsAt(scope_point) orelse t.actionError(scope_point, "exit point is absent", null);
            if (!audit.sameActions(t.p.module.typeDecls(), scope_actions, table.actionsOf(table.template.points[i]))) {
                t.actionError(point, "backedge actions differ from the pass's scope end", null);
            }
            if (table.cleanupIndex(scope_point)) |j| {
                if (t.consumption.emitted.isSet(j)) t.completePoint(point, i);
            }
        };
    }

    fn branches(t: *Translate, x: C.If) Error!void {
        var conditions = t.cursor;
        for (x.conds) |_| {
            const skipped = t.cursor.take(.expression);
            t.cursor.finish(skipped);
        }
        var arms = t.cursor;
        const done = try t.g.block();
        var reaches_done = false;
        for (x.conds, 0..) |cond, i| {
            t.cursor = conditions;
            const test_value = try t.operandLane(cond);
            conditions = t.cursor;
            const yes = try t.g.block();
            const no = try t.g.block();
            t.g.end(.{ .branch = .{ .cond = test_value, .yes = yes, .no = no } });
            t.g.begin(yes);
            t.cursor = arms;
            try t.scope(x.blocks[i].stmts, x.blocks[i].end);
            arms = t.cursor;
            if (t.g.current != null) {
                t.g.end(.{ .jump = .{ .to = done } });
                reaches_done = true;
            }
            t.g.begin(no);
        }
        t.cursor = arms;
        if (x.blocks.len > x.conds.len) try t.scope(x.blocks[x.conds.len].stmts, x.blocks[x.conds.len].end);
        if (t.g.current != null) {
            t.g.end(.{ .jump = .{ .to = done } });
            reaches_done = true;
        }
        if (reaches_done) t.g.begin(done);
    }

    fn openLoopText(t: *Translate, id: F.OccId) Error!TextLoop {
        const none: TextLoop = .{ .buffers = &.{}, .outer = t.text_loop };
        // Suspendable producers and outlined passes have their own exit protocol.
        if (t.producer != null or t.in_pass != null) return none;
        const sites = t.p.loop_text.get(t.bodySite(id)) orelse return none;
        const buffers = try t.g.a.alloc(G.Value, sites.items.len);
        for (sites.items, buffers) |expr_id, *buffer| {
            buffer.* = try Text.buffer(&t.g);
            try t.text_buffers.putNoClobber(t.g.a, expr_id, buffer.*);
        }
        return .{ .buffers = buffers, .outer = t.text_loop };
    }

    fn dropLoopText(t: *Translate, buffers: []const G.Value) Error!void {
        var i = buffers.len;
        while (i != 0) {
            i -= 1;
            try @import("drop.zig").string(&t.g, buffers[i]);
        }
    }

    fn repeat(t: *Translate, id: F.OccId, x: C.Loop) Error!void {
        const text = try t.openLoopText(id);
        if (text.buffers.len != 0) t.text_loop = &text;
        defer t.text_loop = text.outer;
        const head = try t.g.block();
        const done = try t.g.block();
        t.g.end(.{ .jump = .{ .to = head } });
        t.g.begin(head);
        if (x.cond) |cond| {
            const test_value = try t.operandLane(cond);
            const pass = try t.g.block();
            t.g.end(.{ .branch = .{ .cond = test_value, .yes = pass, .no = done } });
            t.g.begin(pass);
        }
        const outer = t.loop;
        t.loop = .{ .head = head, .leave = done };
        try t.scopeBody(t.cursor.take(.block), x.body, id, x.body_end);
        if (t.g.current != null) t.g.end(.{ .jump = .{ .to = head } });
        if (x.cond != null or t.loop.?.breaks) {
            t.g.begin(done);
            try t.actions(id, .loop_exhausted);
            try t.dropLoopText(text.buffers);
        } else t.noFallthrough(id, .loop_exhausted);
        t.loop = outer;
    }

    fn range(t: *Translate, id: F.OccId, x: C.Range) Error!void {
        const first = try t.operandLane(x.start);
        const last = try t.operandLane(x.end);
        const text = try t.openLoopText(id);
        if (text.buffers.len != 0) t.text_loop = &text;
        defer t.text_loop = text.outer;
        const lane = t.g.ty(first);
        const head = try t.g.blockWith(&.{lane});
        const pass = try t.g.block();
        const step = try t.g.block();
        const done = try t.g.block();
        try t.g.jumpWith(head, &.{if (x.reversed) last else first});
        t.g.begin(head);
        const cursor = t.g.param(head, 0);
        const limit = if (x.reversed) first else last;
        const bounds = if (x.reversed) G.Pair{ limit, cursor } else G.Pair{ cursor, limit };
        const more = try t.g.emit(.bool_, .{ .compare = .{ .op = if (x.inclusive) .le else .lt, .operands = bounds } });
        t.g.end(.{ .branch = .{ .cond = more, .yes = pass, .no = done } });
        t.g.begin(pass);
        // A reversed exclusive range carries the end just past the next item.
        // Trim it only on the nonempty path, where subtraction is in bounds.
        const one = try t.g.emit(lane, .{ .iconst = 1 });
        const reverse_exclusive = x.reversed and !x.inclusive;
        const idx = if (reverse_exclusive) try t.g.emit(lane, .{ .arithmetic = .{ .op = .sub, .operands = .{ cursor, one } } }) else cursor;
        const outer = t.loop;
        t.loop = .{ .head = step, .leave = done };
        const scope_id = t.cursor.take(.block);
        try t.beginStorage(scope_id, .install);
        if (x.counter) |i| try t.write(t.cells[i], idx);
        try t.scopeBody(scope_id, x.body, id, x.body_end);
        if (t.g.current != null) t.g.end(.{ .jump = .{ .to = step } });
        // A continue can be the only predecessor of the increment.
        const has_step = for (t.g.blocks.items) |block| {
            if (block.term) |term| if (term == .jump and term.jump.to == step) break true;
        } else false;
        if (has_step) {
            t.g.begin(step);
            if (x.inclusive) {
                // Do not step past the final endpoint, even on continue.
                const at_end = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ idx, limit } } });
                const advance = try t.g.block();
                t.g.end(.{ .branch = .{ .cond = at_end, .yes = done, .no = advance } });
                t.g.begin(advance);
            }
            const next = if (reverse_exclusive) idx else try t.g.emit(lane, .{ .arithmetic = .{ .op = if (x.reversed) .sub else .add, .operands = .{ idx, one } } });
            try t.g.jumpWith(head, &.{next});
        }
        t.g.begin(done);
        t.loop = outer;
        try t.actions(id, .loop_exhausted);
        try t.dropLoopText(text.buffers);
    }

    fn each(t: *Translate, id: F.OccId, x: C.Each) Error!void {
        const types = t.p.module.typeDecls();
        // An inline array's items are read where they lie, not in a copy.
        const list: F.OccId = @fromBackingInt(t.cursor.next);
        const inline_items = D.layout(types, t.cursor.value(list).type).?.backing == .inline_array;
        const run = try t.runOf(try t.exprTo(x.list, if (inline_items) V.inlineArrayPlaceType(types, t.cursor.body, list) else null));
        // The checked occurrence order places the body before the chunk
        // expression; evaluation visits that expression before the first pass.
        const scope_id = t.cursor.take(.block);
        const body_cursor = t.cursor;
        t.cursor.finish(scope_id);
        const zero = try t.g.emit(G.word, .{ .iconst = 0 });
        const width = if (x.chunk) |chunk| try t.operandLane(chunk) else null;
        const after = t.cursor;
        if (width) |n| {
            const nonzero = try t.g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ n, zero } } });
            const ready = try t.g.block();
            const bad = try t.g.block();
            t.g.end(.{ .branch = .{ .cond = nonzero, .yes = ready, .no = bad } });
            t.g.begin(bad);
            t.g.end(.{ .panic = .{ .site = site(x.loc.?), .reason = .{ .message = "chunks(0): a run holds at least one item" } } });
            t.g.begin(ready);
        }
        const text = try t.openLoopText(id);
        if (text.buffers.len != 0) t.text_loop = &text;
        defer t.text_loop = text.outer;
        const head = try t.g.blockWith(&.{G.word});
        const pass = try t.g.block();
        const step = try t.g.block();
        const done = try t.g.block();
        try t.g.jumpWith(head, &.{if (x.reversed) run.count else zero});
        t.g.begin(head);
        const cursor = t.g.param(head, 0);
        const bounds: G.Pair = if (x.reversed) .{ zero, cursor } else .{ cursor, run.count };
        const more = try t.g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = bounds } });
        t.g.end(.{ .branch = .{ .cond = more, .yes = pass, .no = done } });
        t.g.begin(pass);
        // The reverse cursor is one past the next item. It is nonzero here.
        const idx = if (x.reversed) try t.g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ cursor, try t.g.emit(G.word, .{ .iconst = 1 }) } } }) else cursor;
        const amount = if (width) |n| try t.chunkLength(run.count, idx, n) else try t.g.emit(G.word, .{ .iconst = 1 });
        t.cursor = body_cursor;
        const item_ptr = if (x.item != null) try run.item(&t.g, idx) else null;
        const in_place = if (x.item) |item| blk: {
            const ty = t.stored[item];
            // The checker holds the run and its backing unchanged through the
            // body. An inline array binding can use the item's storage without
            // changing its representation or the semantics of by-value reads.
            break :blk V.layout(types, ty).? == .array and V.sameRepr(types, ty, run.layout.item);
        } else false;
        if (in_place) t.cells[x.item.?] = item_ptr.?;
        try t.beginStorage(scope_id, .install);
        if (x.index) |index| try t.write(t.cells[index], idx);
        if (!in_place) if (x.item) |item| {
            const ptr = item_ptr.?;
            const ty = t.stored[item];
            if (width == null and t.g.snapshot_copies and V.plainSnapshot(types, ty) and
                ty.source == run.layout.item.source and V.sameRepr(types, ty, run.layout.item))
            {
                // The binding's independent snapshot is the only copy at
                // install. A later pass can forward a single, safe read.
                try V.copySnapshot(&t.g, t.cells[item], ptr, V.layout(types, ty).?.bytes());
            } else {
                const value: V.Value = if (width != null) blk: {
                    const chunk: D.Run = .{ .items = ptr, .count = amount, .layout = run.layout };
                    break :blk .{ .type = ty, .repr = .{ .object = try chunk.view(&t.g, types, ty) } };
                } else try V.readStored(&t.g, types, .{ .type = ty }, run.layout.item, ptr);
                try V.install(&t.g, types, ty, t.cells[item], value);
            }
        };
        const outer = t.loop;
        t.loop = .{ .head = step, .leave = done };
        try t.scopeBody(scope_id, x.body, id, x.body_end);
        if (t.g.current != null) t.g.end(.{ .jump = .{ .to = step } });
        const has_step = for (t.g.blocks.items) |block| {
            if (block.term) |term| if (term == .jump and term.jump.to == step) break true;
        } else false;
        if (has_step) {
            t.g.begin(step);
            const next = if (x.reversed) idx else try t.g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ idx, amount } } });
            try t.g.jumpWith(head, &.{next});
        }
        t.g.begin(done);
        t.loop = outer;
        t.cursor = after;
        try t.actions(id, .loop_exhausted);
        try t.dropLoopText(text.buffers);
    }

    fn chunkLength(t: *Translate, count: G.Value, index: G.Value, width: G.Value) Error!G.Value {
        // Clamp against the remaining items, not index + width, which can wrap.
        const remaining = try t.g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ count, index } } });
        const tail = try t.g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ remaining, width } } });
        const short = try t.g.block();
        const full = try t.g.block();
        const join = try t.g.blockWith(&.{G.word});
        t.g.end(.{ .branch = .{ .cond = tail, .yes = short, .no = full } });
        t.g.begin(short);
        try t.g.jumpWith(join, &.{remaining});
        t.g.begin(full);
        try t.g.jumpWith(join, &.{width});
        t.g.begin(join);
        return t.g.param(join, 0);
    }

    fn checkedItem(t: *Translate, base: G.Value, object: F.ValueTypeId, index: G.Value, loc: C.Loc) Error!G.Value {
        const l = D.layout(t.p.module.typeDecls(), object) orelse @panic("internal compiler error: core item has no run layout");
        const stride_ = l.stride orelse @panic("internal compiler error: core item has no stride");
        const count = try l.count(&t.g, base);
        const check = try t.g.check(.{ .index = .{ index, count } }, site(loc));
        const run: D.Run = .{ .items = try l.items(&t.g, base), .count = count, .layout = l };
        const pointer = try run.item(&t.g, index);
        // The bounds receipt names its check; an unchecked item has neither.
        const guard = check orelse return pointer;
        try t.g.item_bounds.append(t.g.a, .{
            .pointer = pointer,
            .guard = guard,
            .stride = stride_,
            .backing = switch (l.backing) {
                .inline_array => |len| .{ .array = len },
                .descriptor => |d| .{ .descriptor = .{ .base = base, .items = d.items, .count = d.count } },
            },
        });
        return pointer;
    }

    fn offsetItem(t: *Translate, base: G.Value, index: G.Value, size_bytes: u32) Error!G.Value {
        const size = try t.g.emit(G.word, .{ .iconst = size_bytes });
        const offset = try t.g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, size } } });
        return t.g.emit(.ptr, .{ .ptr_add = .{ base, offset } });
    }

    fn stride(t: *Translate, pointer: F.ValueTypeId) !G.Value {
        const item = V.pointee(t.p.module.typeDecls(), pointer).?;
        return t.g.emit(G.word, .{ .iconst = V.layout(t.p.module.typeDecls(), item).?.bytes().size });
    }

    fn copyRaw(t: *Translate, x: @FieldType(C.Stmt, "ptr_copy")) Error!void {
        const target = try t.expr(x.to);
        const source = try t.expr(x.from);
        const count = try t.operandLane(x.count);
        const bytes = try t.g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ count, try t.stride(target.type) } } });
        try t.bulkRun(.memmove, target.repr.lane, source.repr.lane, bytes);
    }

    /// `ptr::copy(dst, src)`: the slice's bytes copied to or from the pointer, overlap
    /// allowed. An empty slice copies nothing, from any pointer; a null pointer with a
    /// nonempty one panics.
    fn copyItems(t: *Translate, x: @FieldType(C.Expr.Kind, "ptr_copy_items")) Error!void {
        var run: ?D.Run = null;
        var pointer: G.Value = undefined;
        for (x.args) |a| switch (a) {
            .items => |e| run = try t.runOf(try t.expr(e)),
            .pointer => |e| pointer = try V.cPointerLane(&t.g, try t.expr(e)),
            else => unreachable,
        };
        if (t.g.current == null) return;
        const items = run.?;
        const out = x.args[0] == .items;
        const size = try t.g.emit(G.word, .{ .iconst = items.layout.stride.? });
        const bytes = try t.g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ items.count, size } } });
        const zero = try t.g.emit(G.word, .{ .iconst = 0 });
        const empty = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ bytes, zero } } });
        const work = try t.g.block();
        const done = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = empty, .yes = done, .no = work } });
        t.g.begin(work);
        const nil = try t.g.emit(.ptr, .pnull);
        const missing = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ pointer, nil } } });
        const fail = try t.g.block();
        const copy = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = missing, .yes = fail, .no = copy } });
        t.g.begin(fail);
        t.g.end(.{ .panic = .{ .site = site(x.loc), .reason = .{ .message = if (out) "ptr::copy cannot fill a nonempty slice from null" else "ptr::copy cannot copy a nonempty slice to null" } } });
        t.g.begin(copy);
        try t.accessLine(&x.loc);
        const args = try t.g.a.dupe(G.Value, if (out) &.{ items.items, pointer, bytes } else &.{ pointer, items.items, bytes });
        try t.g.effect(.{ .runtime_call = .{ .callee = .memmove, .args = args } });
        t.g.end(.{ .jump = .{ .to = done } });
        t.g.begin(done);
    }

    fn tryFillBytes(t: *Translate, x: @FieldType(C.Expr.Kind, "ptr_try_fill_bytes")) Error!G.Value {
        const dest = try t.operandLane(x.ptr);
        const count = try t.operandLane(x.count);
        const seed = try t.expr(x.seed);
        const types = t.p.module.typeDecls();
        // Only built-in bool and numbers have a scalar stride and require no clone.
        // A one-lane representation alone proves nothing about tags, niches or ownership.
        const lane = V.scalar(seed.type.source) orelse return t.g.emit(.bool_, .{ .iconst = 0 });
        const raw = (try V.atTurn(&t.g, types, seed, false)).repr.lane;
        const width = lane.bytes();
        const bits = if (lane.isFloat()) try t.g.emit(lane.floatBits(), .{ .bitcast = raw }) else raw;
        const byte = try t.g.emit(G.status, .{ .convert = bits });
        const arg = try t.g.emit(V.signed32, .{ .convert = byte });
        if (width == 1) {
            // bool is already canonical, and u8/i8 use every bit of the byte.
            try t.bulkRun(.memset, dest, arg, count);
            return t.g.emit(.bool_, .{ .iconst = 1 });
        }

        // Broadcast the low byte within the exact lane, then compare bit patterns.
        // In particular, -0.0 must not take the +0.0 (all zero bits) fill.
        const bit_ty = t.g.ty(bits);
        const broadcast: u64 = 0x0101010101010101;
        const scale = try t.g.emit(bit_ty, .{ .iconst = broadcast >> @intCast(64 - width * 8) });
        const low = try t.g.emit(bit_ty, .{ .convert = byte });
        const repeated = try t.g.emit(bit_ty, .{ .arithmetic = .{ .op = .mul, .operands = .{ low, scale } } });
        const uniform = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ bits, repeated } } });
        const fill = try t.g.block();
        const done = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = uniform, .yes = fill, .no = done } });
        t.g.begin(fill);
        const stride_bytes = try t.g.emit(G.word, .{ .iconst = width });
        const bytes = try t.binaryLanes(.mul, .{ count, stride_bytes }, site(x.loc));
        try t.bulkRun(.memset, dest, arg, bytes);
        t.g.end(.{ .jump = .{ .to = done } });
        t.g.begin(done);
        return uniform;
    }

    fn checkRunTake(t: *Translate, id: F.OccId, origin: ?*const C.Loc) Error!void {
        const facts = t.cursor.body;
        const effect = for (facts.template.run_effects) |effect| {
            if (effect.point.site == id and effect.effect == .take_prefix) break effect;
        } else return;
        const types = t.p.module.typeDecls();
        const run = D.layout(types, facts.binding(effect.run).type).?;
        const count = try run.count(&t.g, t.cells[@backingInt(effect.run)]);
        const index = try t.read(G.word, t.cells[@backingInt(effect.effect.take_prefix.index)]);
        const progress = try t.read(G.word, t.run_progress.get(effect.run).?);
        const at: G.Site = if (origin) |loc| site(loc.*) else .{ .file = "", .line = 0, .col = 0, .inherited = true };
        _ = try t.g.check(.{ .index = .{ index, count } }, at);
        const same = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ index, progress } } });
        const take = try t.g.block();
        const invalid = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = same, .yes = take, .no = invalid } });
        t.g.begin(invalid);
        t.g.end(.{ .panic = .{ .site = at, .reason = .{ .message = "invalid item run prefix" } } });
        t.g.begin(take);
    }

    fn copyRun(t: *Translate, copy: C.CopyRun) Error!void {
        const source = try t.runOf(try t.expr(copy.src));
        const dest = t.cursor.take(.destination);
        const facts = t.cursor.value(dest);
        var indices: Indices = .{ .rest = copy.path, .mode = .evaluate };
        const place = try (try t.resolvePlace(facts.place.?, &indices)).address(&t.g);
        t.cursor.finish(dest);
        const bounds: D.Range = .{
            .start = if (copy.start) |start| try t.operandLane(start) else null,
            .end = if (copy.end) |end| try t.operandLane(end) else null,
            .inclusive = copy.inclusive,
        };
        // Bounds can change the destination descriptor: project the saved
        // place after evaluating both of them, without looking it up again.
        const layout = D.layout(t.p.module.typeDecls(), facts.type).?;
        if (layout.backing == .inline_array) t.g.expose(place);
        const target = try (try layout.project(&t.g, place)).checkedRange(&t.g, bounds, site(copy.loc));
        try target.copyFrom(&t.g, source, copy.fix, try t.siteValue(copy.at));
    }

    fn adoptRun(t: *Translate, id: F.OccId) Error!void {
        const facts = t.cursor.body;
        const effect = for (facts.template.run_effects) |effect| {
            if (effect.point.site == id and effect.effect == .adopt) break effect;
        } else unreachable;
        const types = t.p.module.typeDecls();
        const dest = effect.effect.adopt;
        const dest_type = facts.binding(dest).type;
        const list = V.list(types, dest_type).?;
        const run = V.list(types, facts.binding(effect.run).type).?;
        const dst = try t.read(.ptr, t.cells[@backingInt(dest)]);
        const src = t.cells[@backingInt(effect.run)];
        const old_count = try V.itemAddress(&t.g, dst, list.count.offset);
        const count = try t.read(G.word, old_count);
        const add_count = try t.read(G.word, try V.itemAddress(&t.g, src, run.count.offset));
        const item_bytes = V.layout(types, list.item).?.bytes().size;
        const start = try t.read(.ptr, try V.itemAddress(&t.g, dst, list.items.offset));
        const input = try t.read(.ptr, try V.itemAddress(&t.g, src, run.items.offset));
        const bytes = try t.byteCount(add_count, item_bytes);
        try t.bulkRun(.memmove, try t.offsetItem(start, count, item_bytes), input, bytes);
        try t.write(old_count, try t.g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ count, add_count } } }));
        // The List now owns the installed items; the checked actions clear the
        // run's duty without touching the borrowed backing allocation.
        try t.actionsAt(effect.point);
    }

    fn byteCount(t: *Translate, count: G.Value, size: u32) Error!G.Value {
        const stride_bytes = try t.g.emit(G.word, .{ .iconst = size });
        return t.g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ count, stride_bytes } } });
    }

    /// Each item of an owning type is a clone of the one evaluated seed,
    /// which keeps its own cleanup; each clone is dropped on its own.
    fn fillArray(t: *Translate, home: G.Value, array: V.Array, element: F.ValueTypeId, seed: V.KeyInput, loc: C.Loc) Error!void {
        const clone_site = if (element.needsDrop(t.p.module.typeDecls()) and array.count != 0) try t.siteValue(loc) else null;
        if (array.count <= 8) {
            for (0..array.count) |i| try t.fillItem(try V.itemAddress(&t.g, home, i * array.item.size), element, seed, clone_site, loc);
            return;
        }
        if (array.item.size == 1 and seed.value.repr == .lane) {
            const byte = try t.g.emit(G.status, .{ .convert = seed.value.repr.lane });
            return t.g.effect(.{ .mem_fill = .{ .dest = home, .byte = byte, .bytes = array.count } });
        }
        const zero = try t.g.emit(G.word, .{ .iconst = 0 });
        const one = try t.g.emit(G.word, .{ .iconst = 1 });
        const count = try t.g.emit(G.word, .{ .iconst = array.count });
        const fill_block = try t.g.blockWith(&.{G.word});
        const again = try t.g.block();
        const done = try t.g.block();
        try t.g.jumpWith(fill_block, &.{zero});
        t.g.begin(fill_block);
        const index = t.g.param(fill_block, 0);
        try t.fillItem(try t.offsetItem(home, index, array.item.size), element, seed, clone_site, loc);
        const next = try t.g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ index, one } } });
        const more = try t.g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ next, count } } });
        t.g.end(.{ .branch = .{ .cond = more, .yes = again, .no = done } });
        t.g.begin(again);
        try t.g.jumpWith(fill_block, &.{next});
        t.g.begin(done);
    }

    fn fillItem(t: *Translate, dest: G.Value, element: F.ValueTypeId, seed: V.KeyInput, clone_site: ?G.Value, loc: C.Loc) Error!void {
        const types = t.p.module.typeDecls();
        const at = clone_site orelse return V.install(&t.g, types, element, dest, seed.value);
        if (element.source.base() == .string) return t.fillString(dest, element, seed.value, at);
        const recipe = t.p.cloneOp(element.source);
        if (recipe == .generated) try V.zeroBytes(&t.g, dest, V.layout(types, element).?.bytes());
        try recipe.apply(&t.g, types, t.p.cloneBase(), element, dest, seed, site(loc), at);
    }

    fn fillString(t: *Translate, dest: G.Value, element: F.ValueTypeId, seed: V.Value, at: G.Value) Error!void {
        const types = t.p.module.typeDecls();
        const shape = F.layout(types, element);
        if (shape == .string) {
            const args = try t.g.a.dupe(G.Value, &.{ dest, V.address(seed), at });
            return t.g.effect(.{ .runtime_call = .{ .callee = .clone_string, .args = args } });
        }
        const opt = shape.optional;
        try V.zeroBytes(&t.g, dest, V.layout(types, element).?.bytes());
        if (seed.repr == .absent) return;
        const copy = try t.g.block();
        const done = try t.g.block();
        const present = try V.present(&t.g, types, seed);
        t.g.end(.{ .branch = .{ .cond = present, .yes = copy, .no = done } });
        t.g.begin(copy);
        const input = F.layout(types, seed.type).optional.payload;
        try t.fillString(dest, opt.payload, try V.project(&t.g, types, seed, .{ .type = input }, false), at);
        if (opt.niche == .none) {
            const tag = try V.itemAddress(&t.g, dest, V.layout(types, opt.payload).?.bytes().size);
            try t.write(tag, try t.g.emit(.bool_, .{ .iconst = 1 }));
        }
        t.g.end(.{ .jump = .{ .to = done } });
        t.g.begin(done);
    }

    fn bulkRun(t: *Translate, callee: G.Runtime, dst: G.Value, src_or_byte: G.Value, bytes: G.Value) Error!void {
        const zero = try t.g.emit(G.word, .{ .iconst = 0 });
        const empty = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ bytes, zero } } });
        const work = try t.g.block();
        const done = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = empty, .yes = done, .no = work } });
        t.g.begin(work);
        const args = try t.g.a.dupe(G.Value, &.{ dst, src_or_byte, bytes });
        try t.g.effect(.{ .runtime_call = .{ .callee = callee, .args = args } });
        t.g.end(.{ .jump = .{ .to = done } });
        t.g.begin(done);
    }

    /// The whole bytes of a String no operand or callee can change or free
    /// before the call returns need no snapshot: a literal's are static, and
    /// a fresh temporary of a direct call's operands (`direct`) is dropped
    /// after it returns. The callee of an `own []T` neither writes the items
    /// nor frees their storage.
    fn borrowsText(t: *const Translate, input: F.OccId, direct: bool) bool {
        if (!t.p.text_sites.contains(t.bodySite(input))) return false;
        const text: F.OccId = @fromBackingInt(@backingInt(input) + 1);
        if (t.p.text_sites.contains(t.bodySite(text))) return true;
        return direct and t.cursor.body.temporaryHome(text) != null;
    }

    /// A snapshot of plain items can use the operand's backing if the call
    /// finishes reading it before anything can change it. No later argument
    /// runs, the checker excludes overlap with the writable receiver, and
    /// List just reserves and copies. Set and heap may call user hash,
    /// equality or order code between reads, so only admit built-in keys.
    fn borrowsRun(t: *const Translate, row: F.Boundary, direct: ?*const C.Function) bool {
        if (t.borrowsText(row.input, direct != null)) return true;
        const f = direct orelse return false;
        if (!f.in_std or row.ordinal + 1 != f.params) return false;
        const append = std.mem.eql(u8, f.name, "append");
        const from = std.mem.eql(u8, f.name, "from");
        if (std.mem.eql(u8, f.file, "std/list.kova")) return append or from;
        if ((append and std.mem.eql(u8, f.file, "std/heap.kova")) or
            (from and std.mem.eql(u8, f.file, "std/set.kova")))
        {
            const item = V.list(t.p.module.typeDecls(), t.cursor.value(row.input).type).?.item.source;
            return item.isNumber() or item == .bool;
        }
        return false;
    }

    fn bodySite(t: *const Translate, id: F.OccId) plan.BodySite {
        return .{ .function = t.function, .lexical = t.lexical_entry, .site = id };
    }

    fn snapshotRun(t: *Translate, value: V.Value, dest: F.ValueTypeId, place: F.PlaceId) Error!G.Value {
        const types = t.p.module.typeDecls();
        const shape = V.list(types, value.type).?;
        const home = V.address(value);
        const count = try t.read(G.word, try V.itemAddress(&t.g, home, shape.count.offset));
        const from = try t.read(.ptr, try V.itemAddress(&t.g, home, shape.items.offset));
        const to = if (t.borrowed_runs.contains(place)) from else to: {
            const item = V.layout(types, shape.item).?.bytes();
            const nil = try t.g.emit(.ptr, .pnull);
            const to = try V.resize(&t.g, nil, count, item, nil);
            try t.bulkRun(.memmove, to, from, try t.byteCount(count, item.size));
            try t.allocations.put(t.g.a, place, to);
            break :to to;
        };
        const descriptor = try V.reserve(&t.g, V.layout(types, dest).?);
        try t.write(try V.itemAddress(&t.g, descriptor, shape.items.offset), to);
        try t.write(try V.itemAddress(&t.g, descriptor, shape.count.offset), count);
        return descriptor;
    }

    fn callOperand(t: *Translate, callee: G.Entry, id: F.OccId, ordinal: u32, arg: *const C.Expr, lanes: []G.Value, direct: bool) Error!usize {
        const spec = t.p.entries.items[@backingInt(callee)];
        const f = t.p.module.functionAt(spec.function);
        const dest = plan.formalType(f.*, ordinal) orelse @panic("core: admitted call has no formal type");
        return t.callArgument(id, ordinal, arg, dest, lanes, if (direct) f else null);
    }

    /// `direct` names a synchronous callee whose operand temporaries are
    /// dropped after it returns; a task's or an iterator's live on.
    fn callArgument(t: *Translate, id: F.OccId, ordinal: u32, arg: *const C.Expr, dest: F.ValueTypeId, lanes: []G.Value, direct: ?*const C.Function) Error!usize {
        const table = t.cursor.body;
        const row = t.cursor.boundary(id, ordinal);
        const copied = V.copiedArgumentType(t.p.module.typeDecls(), row, dest);
        const requested = if (copied != null) null else V.borrowedArgumentType(t.p.module.typeDecls(), table, row, dest);
        const input = try t.exprTo(arg, requested);
        if (dest.mode == .callback) {
            lanes[0..2].* = if (input.repr == .callable) input.repr.callable else .{
                try t.g.emit(.ptr, .{ .closure_addr = t.p.dynamic_callbacks.get(dest.source).? }), input.repr.lane,
            };
            return 2;
        }
        if (row.items) |items| if (items == .snapshot and t.borrowsRun(row, direct))
            try t.borrowed_runs.put(t.g.a, items.snapshot, {});
        // The copies made for an argument borrowed only by the call itself.
        if (t.bounds and direct != null and callScoped(row)) {
            const first = t.g.slots.items.len;
            t.g.bounding = true;
            lanes[0] = if (copied) |stored| try t.copiedArgument(stored, dest, input) else try t.argument(row, dest, input);
            try t.bound(id, first);
        } else lanes[0] = if (copied) |stored| try t.copiedArgument(stored, dest, input) else try t.argument(row, dest, input);
        if (row.write_back) lanes[0] = try t.writeBackCopy(lanes[0], dest);
        return 1;
    }

    /// The place sits off its alignment (a packed C field): the callee
    /// borrows an aligned copy of `ty`'s pointee, filled at activation after
    /// every operand and written back when the call returns.
    fn writeBackCopy(t: *Translate, place: G.Value, ty: F.ValueTypeId) Error!G.Value {
        const types = t.p.module.typeDecls();
        const extent = V.layout(types, V.layout(types, ty).?.address).?.bytes();
        const copy = try t.storage(extent.size, extent.alignment);
        t.g.expose(copy);
        try t.write_backs.append(t.g.a, .{ .place = place, .copy = copy, .extent = extent });
        return copy;
    }

    /// A primitive read through a place, copied now into a home of its own
    /// (`V.copiedArgumentType`), which the view formal `dest` reads.
    fn copiedArgument(t: *Translate, stored: F.ValueTypeId, dest: F.ValueTypeId, value: V.Value) !G.Value {
        const types = t.p.module.typeDecls();
        if (value.repr == .backing) t.g.expose(value.repr.backing);
        const home = (try V.transfer(&t.g, types, stored, value)).?;
        t.g.expose(home);
        if (V.layout(types, dest).? == .address) return home;
        return (try V.transfer(&t.g, types, dest, .{ .type = stored, .repr = .{ .object = .{ .address = home } } })).?;
    }

    fn argument(t: *Translate, row: F.Boundary, dest: F.ValueTypeId, value: V.Value) !G.Value {
        if (row.items) |items| if (items == .snapshot) return t.snapshotRun(value, dest, items.snapshot);
        const types = t.p.module.typeDecls();
        if (V.interfacePair(types, dest)) {
            // Both forms transport a pointer to the pair. The writable view
            // grants access to the receiver, not permission to replace the pair.
            return V.address(value);
        }
        const formal = V.layout(types, dest).?;
        // An addressed formal takes the address of a value of its own type: an
        // operand's place or backing, or a copy `V.install` checks. A leaf
        // place's injections are the pre-scan's (`V.backingOperandCovered`).
        if (formal == .address and dest.mode != .read_place_leaf and value.type.source != dest.source)
            @panic("core: a value's type differs from its destination's");
        if (formal == .address and value.repr != .backing) {
            const place = value.place orelse V.argumentOwnerHome(types, t.cursor.body, row, dest);
            const backing = if (place) |p| try t.placeAddress(p) else try V.materializeArgument(&t.g, types, t.cursor.body, row, dest, value);
            t.g.expose(backing);
            return backing;
        }
        // Without an owner home, an object for a nullable `in` formal needs
        // an authorized copy. Otherwise callOperand reads the presence and
        // payload address in place, leaving the owner's cleanup with the caller.
        if (formal == .nullable_address and dest.mode == .read_place_leaf and value.repr == .object and
            V.argumentOwnerHome(types, t.cursor.body, row, dest) == null)
        {
            const backing = try V.materializeArgument(&t.g, types, t.cursor.body, row, dest, value);
            t.g.expose(backing);
            return backing;
        }
        if (value.repr == .backing) t.g.expose(value.repr.backing);
        return V.callOperand(&t.g, types, dest, value);
    }

    fn acquireListBackings(t: *Translate, id: F.OccId, operands: usize) Error!void {
        const table = t.cursor.body;
        const types = t.p.module.typeDecls();
        for (0..operands) |i| {
            const items = t.cursor.boundary(id, @intCast(i)).items orelse continue;
            if (items != .list) continue;
            const source = V.listBackingOwner(table, id, items.list).?;
            const owner = t.temporaries[@backingInt(source)].?;
            const list = V.list(types, owner.type).?;
            const base = V.address(owner);
            // The run starts at the live items; only the original allocation
            // belongs to the caller on either return edge.
            const start = try t.read(.ptr, try V.itemAddress(&t.g, base, list.items.offset));
            const gap = try t.read(G.word, try V.itemAddress(&t.g, base, list.gap.offset));
            const zero = try t.g.emit(G.word, .{ .iconst = 0 });
            const back = try t.g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{ zero, gap } } });
            const allocation = try t.offsetItem(start, back, V.layout(types, list.item).?.bytes().size);
            try t.allocations.put(t.g.a, items.list.backing, allocation);
        }
    }

    /// Fill the aligned copies of this call's write-back operands, after
    /// every operand and before the call borrows them.
    fn activateWriteBacks(t: *Translate, mark: usize) !void {
        for (t.write_backs.items[mark..]) |wb| try V.copyBytes(&t.g, wb.copy, wb.place, wb.extent);
    }

    fn writeBack(t: *Translate, mark: usize) !void {
        for (t.write_backs.items[mark..]) |wb| try V.copyBytes(&t.g, wb.place, wb.copy, wb.extent);
        t.write_backs.shrinkRetainingCapacity(mark);
    }

    fn call(t: *Translate, c: C.Call) Error!V.Value {
        return t.callInto(c, null);
    }

    fn callInto(t: *Translate, c: C.Call, output: ?G.Value) Error!V.Value {
        const id = t.cursor.take(.call);
        if (c.through) |callee| {
            std.debug.assert(output == null);
            return t.indirect(id, c, callee);
        }
        const callee = t.p.index.get(c.func).?;
        const spec = t.p.entries.items[@backingInt(callee)];
        const layout = V.layout(t.p.module.typeDecls(), spec.result).?;
        const extra: usize = @intFromBool(spec.result_home);
        const args = try t.g.a.alloc(G.Value, spec.shape.?.params.len);
        const result_home: ?V.Home = if (output) |out| .{ .address = out } else if (spec.result_home) home: {
            const slot = t.g.slots.items.len;
            var fresh = try t.resultHome(id, spec.result);
            if (t.canAdoptCallResult(spec.result)) {
                std.debug.assert(t.g.slots.items.len == slot + 1);
                fresh.reuse = .{ .call_result = @fromBackingInt(@intCast(slot)) };
            }
            break :home fresh;
        } else null;
        if (result_home) |home| args[0] = home.address;
        var n = extra;
        const mark = t.write_backs.items.len;
        if (c.reversed) {
            // Boundary rows follow evaluation order, but the ABI takes formal order.
            const f = t.p.module.functionAt(spec.function);
            const first = try t.callArgument(id, 0, c.args[0], plan.formalType(f.*, 1).?, args[n..], f);
            n += first;
            n += try t.callArgument(id, 1, c.args[1], plan.formalType(f.*, 0).?, args[n..], f);
            std.mem.rotate(G.Value, args[extra..], first);
        } else for (c.args, 0..) |arg, i| {
            n += try t.callOperand(callee, id, @intCast(i), arg, args[n..], true);
        }
        std.debug.assert(n == args.len);
        try t.activateWriteBacks(mark);
        try t.acquireListBackings(id, c.args.len);
        try t.actions(id, .call_invoke);
        t.cursor.finish(id);
        // A direct square root is scalar arithmetic, not an ABI boundary.
        const sqrt = if (spec.intrinsic) |recipe| recipe == .math and recipe.math.op == .sqrt else false;
        const op: G.Op = if (sqrt)
            .{ .float_sqrt = args[0] }
        else
            .{ .call = .{ .callee = callee, .args = args, .site = if (c.location()) |loc| site(loc) else null } };
        if (spec.shape.?.result) |r| {
            const v = try t.g.emit(r, op);
            try t.writeBack(mark);
            try t.actions(id, .call_return);
            return .{ .type = spec.result, .repr = if (layout == .address or layout == .nullable_address) .{ .backing = v } else .{ .lane = v } };
        }
        try t.g.effect(op);
        try t.writeBack(mark);
        try t.actions(id, .call_return);
        const value: V.Value = .{ .type = spec.result, .repr = if (result_home) |home| .{ .object = home } else .unit };
        t.temporaries[@backingInt(id)] = value;
        try t.actions(id, .acquisition);
        return value;
    }

    fn indirect(t: *Translate, id: F.OccId, c: C.Call, callee: *const C.Expr) Error!V.Value {
        const operands = t.cursor;
        for (c.args) |_| {
            const skip = t.cursor.take(.expression);
            t.cursor.finish(skip);
        }
        const f = try t.expr(callee);
        const proto = t.p.callable_prototypes.get(f.type.source).?.?;
        const scoped = f.type.mode == .callback;
        const shape = if (scoped) proto.scoped else proto.bare;
        const args = try t.g.a.alloc(G.Value, shape.params.len);
        const result_home = if (proto.result_home) try t.resultHome(id, proto.result) else null;
        if (result_home) |home| args[0] = home.address;
        var n = proto.contextAt();
        if (scoped) {
            args[n] = f.repr.callable[1];
            n += 1;
        }
        t.cursor = operands;
        const mark = t.write_backs.items.len;
        for (c.args, proto.formals, 0..) |arg, formal, i| {
            n += try t.callArgument(id, @intCast(i), arg, formal, args[n..], null);
        }
        std.debug.assert(n == args.len);
        try t.activateWriteBacks(mark);
        try t.acquireListBackings(id, c.args.len);
        try t.actions(id, .call_invoke);
        t.cursor.finish(id);
        const code = if (scoped) f.repr.callable[0] else f.repr.lane;
        const op: G.Op = .{ .call_indirect = .{ .code = code, .shape = shape, .args = args, .site = if (c.location()) |loc| site(loc) else null } };
        if (shape.result) |r| {
            const lane = try t.g.emit(r, op);
            try t.writeBack(mark);
            try t.actions(id, .call_return);
            return .{ .type = proto.result, .repr = .{ .lane = lane } };
        }
        try t.g.effect(op);
        try t.writeBack(mark);
        try t.actions(id, .call_return);
        const value: V.Value = .{ .type = proto.result, .repr = if (result_home) |home| .{ .object = home } else .unit };
        t.temporaries[@backingInt(id)] = value;
        try t.actions(id, .acquisition);
        return value;
    }

    fn codeValue(t: *Translate, target: plan.Address, function: ?u32, scoped: bool) Error!@FieldType(V.Value, "repr") {
        const code = try t.g.emit(.ptr, switch (target) {
            .direct => .{ .entry_addr = t.p.index.get(function.?).? },
            .adapter => |a| .{ .closure_addr = a },
        });
        return if (scoped) .{ .callable = .{ code, try t.g.emit(.ptr, .pnull) } } else .{ .lane = code };
    }

    fn makeClosure(t: *Translate, index: u32) ![2]G.Value {
        const id = t.p.closure_index.get(.{ .function = t.function, .parent = t.lexical_entry, .index = index }).?;
        const spec = t.p.closures.items[@backingInt(id)].binding.lexical;
        const types = t.p.module.typeDecls();
        const context = if (spec.captures.len != 0) try t.storage(@intCast(spec.captures.len * 8), 8) else try t.g.emit(.ptr, .pnull);
        t.g.expose(context);
        for (spec.captures, 0..) |capture, i| {
            const source = @backingInt(capture.source.binding);
            const cell = t.cells[source];
            const stored = t.stored[source];
            const target = requiredFacts(spec.anon.body.facts).binding(capture.role.lexical).type;
            const value = if (V.layout(types, target).? == .address)
                if (V.layout(types, stored).? == .address) try t.read(.ptr, cell) else cell
            else if (capture.action == .forward and V.sameRepr(types, target, stored)) cell else snap: {
                var converted = capture;
                converted.action = .snapshot;
                converted.type = target;
                break :snap try V.capture(&t.g, types, converted, stored, cell);
            };
            t.g.expose(value);
            try t.write(try V.itemAddress(&t.g, context, i * 8), value);
        }
        return .{ try t.g.emit(.ptr, .{ .closure_addr = id }), context };
    }

    fn aggregate(t: *Translate, fact: F.Value, arm: ?u32, fields: []*C.Expr, at: ?*const C.Loc, cause: ?*ErrorCause, output: ?G.Value) Error!@FieldType(V.Value, "repr") {
        // The facts keep earlier operands owned while later ones evaluate.
        // Allocate boxes and install the fields only after every operand has
        // succeeded. A failed try never has to unwind a half-built object.
        const inputs = try t.g.a.alloc(V.Value, fields.len);
        const types = t.p.module.typeDecls();
        // Plain data read through a place is copied at its turn; the last
        // operand has no later one to change it.
        const cause_field = if (cause != null) field: {
            const decl = declAt(types, fact.type.source.namedIndex().?).*;
            const members = if (arm) |a| decl.variants.?[a].fields else decl.fields;
            for (members, 0..) |member, i| if (std.mem.eql(u8, member.name, "cause")) break :field i;
            break :field null;
        } else null;
        const result = V.layout(types, fact.type).?;
        // A borrowed literal constructs a fresh backing object. The checked
        // operand holds keep its referenced fields alive, not this storage.
        const ty = if (result == .address) result.address else fact.type;
        const layout = V.layout(types, ty).?;
        // A wide field that owns nothing is evaluated in its place in the
        // home, reserved first: no operand can reach a fresh home, and
        // what is written there is the field's value at its turn.
        const placing = arm == null and result != .address and t.placesField(fact.type);
        const early: ?V.Home = if (output) |out| .{ .address = out } else if (placing) try V.freshHome(&t.g, types, ty, .binding) else null;
        const placed = try t.g.a.alloc(bool, if (placing) fields.len else 0);
        @memset(placed, false);
        var places: V.MemberCursor = .{};
        for (fields, inputs, 0..) |child, *v, i| {
            const via = if (cause_field == i) cause else null;
            if (via) |target| target.wrapped = true;
            const field_home: ?ExprOutput = if (placing) field: {
                const m = places.next(types, declAt(types, ty.source.namedIndex().?).fields[i]);
                const field_type: F.ValueTypeId = .{ .source = m.source };
                if (!placedField(types, field_type, m.indirect)) break :field null;
                break :field .{ .arm = .{ .home = try V.itemAddress(&t.g, early.?.address, m.offset), .forward = null, .type = field_type } };
            } else null;
            const value = try t.exprWithOutput(child, null, via, null, if (field_home) |*out| out else null);
            if (field_home) |out| if (value.repr == .object and value.repr.object.address == out.arm.home) {
                placed[i] = true;
            };
            v.* = if (i + 1 < fields.len) try V.copyAtTurn(&t.g, types, value) else value;
        }
        const home: V.Home = early orelse try V.freshHome(&t.g, types, ty, .binding);
        // A release record writes each byte only once. A sum still clears
        // the shared arm storage; its inactive bytes have no member to write.
        const bytes = layout.bytes();
        const split = early != null or (t.p.release and t.p.optimise.passes.contains(.memory) and t.g.sanitize == .none and arm == null and F.layout(types, fact.type) == .object);
        // A copy view's members are views: each is written as one, as a
        // copy of the whole view would write it.
        const view_members = split and F.layout(types, fact.type) == .copy_view;
        // A release build writes a record's scalar fields widened over the
        // padding after them (`V.fieldStore`).
        const widens = arm == null and !t.g.compact_copies and V.fieldWise(declAt(types, ty.source.namedIndex().?).*);
        const fields_decl = if (split or arm != null or widens) members: {
            const decl = declAt(types, ty.source.namedIndex().?).*;
            break :members if (arm) |a| decl.variants.?[a].fields else decl.fields;
        } else null;
        if (!split) try V.zeroBytes(&t.g, home.address, bytes);
        const end = if (arm != null) V.sumTagOffset(bytes) else bytes.size;
        var members: V.MemberCursor = .{};
        var cleared: u32 = 0;
        for (inputs, 0..) |v, i| {
            const member = if (fields_decl) |decl| m: {
                const m = members.next(types, decl[i]);
                if (split) try V.zeroPadding(&t.g, home.address, cleared, m.offset, bytes.alignment);
                cleared = members.end;
                // A copy may read a word whole: a variant's arm storage
                // always, a record's snapshots and item copies. Put a
                // scalar member and the gap after it into one store when
                // the alignment permits it, so a word is one store, not
                // two (`V.fieldStore`); a variant's unsigned members only.
                if (!m.indirect and (arm != null or widens)) {
                    const field_type: F.ValueTypeId = .{ .source = m.source };
                    if (V.entryLane(types, field_type)) |lane| if (arm == null or lane == .bool_ or (lane == .int and !lane.int.signed)) {
                        const next = if (i + 1 < decl.len) next: {
                            var after = members;
                            break :next after.next(types, decl[i + 1]).offset;
                        } else end;
                        const value = try V.laneOf(&t.g, types, field_type, v);
                        if (split) {
                            try V.writeZeroPaddedLane(&t.g, home.address, m.offset, next, bytes.alignment, value, lane);
                        } else _ = try V.writeWidenedLane(&t.g, home.address, m.offset, next, bytes.alignment, value, lane);
                        cleared = next;
                        continue;
                    };
                }
                break :m m;
            } else V.field(types, fact.type, @intCast(i));
            if (placing and placed[i]) continue;
            if (view_members and !member.indirect) {
                try V.installWithPadding(&t.g, types, member.stored(types, fact.type), try V.itemAddress(&t.g, home.address, member.offset), v, .clear);
                continue;
            }
            try member.init(&t.g, types, home.address, v, if (member.indirect) try t.allocationSite(at) else null, if (split) .clear else .preserve);
        }
        if (split) try V.zeroPadding(&t.g, home.address, cleared, end, bytes.alignment);
        if (arm) |a| {
            const tag = try t.g.emit(V.enum_tag, .{ .iconst = a });
            if (split) try V.writeZeroPaddedLane(&t.g, home.address, end, bytes.size, bytes.alignment, tag, V.enum_tag) else try t.write(try V.sumTag(&t.g, types, fact.type, home.address), tag);
        }
        return if (result == .address) .{ .backing = home.address } else .{ .object = home };
    }

    /// The arm a record literal is built in. One the memory pass builds at
    /// its copy, whose zero fields it writes together, is left to it where
    /// the arm is a record's own home.
    fn literalHome(t: *const Translate, ty: F.ValueTypeId, output: ?*const ExprOutput) ?G.Value {
        const home = ExprOutput.armHome(output) orelse return null;
        const types = t.p.module.typeDecls();
        if (output.?.arm.type != null and t.p.optimise.passes.contains(.memory) and
            V.layout(types, ty).?.bytes().size <= @import("opt/memory.zig").max_zeros) return null;
        return if (F.layout(types, ty) == .object or t.recordHome(ty)) home else null;
    }

    /// Whether a literal of this record has a field `aggregate` builds in place.
    fn placesField(t: *const Translate, ty: F.ValueTypeId) bool {
        const types = t.p.module.typeDecls();
        if (!t.p.optimise.record_result_home) return false;
        const shape = F.layout(types, ty);
        if (shape != .object and shape != .copy_view) return false;
        const decl = declAt(types, ty.source.namedIndex().?).*;
        if (decl.variants != null) return false;
        for (decl.fields) |f| if (placedField(types, .{ .source = f.type }, f.indirect)) return true;
        return false;
    }

    /// A field of plain data that needs a whole byte copy.
    fn placedField(types: V.Types, ty: F.ValueTypeId, boxed: bool) bool {
        return !boxed and F.layout(types, ty) == .object and V.wideRecord(types, ty);
    }

    fn arrayLiteral(t: *Translate, ty: F.ValueTypeId, items: []const *C.Expr, borrowed: bool) Error!@FieldType(V.Value, "repr") {
        const types = t.p.module.typeDecls();
        const shape = V.layout(types, ty).?;
        const stored = if (shape == .address) V.layout(types, shape.address).? else shape;
        const home: V.Home = if (shape == .address) .{ .address = try V.reserveTyped(&t.g, stored, shape.address) } else try V.freshHome(&t.g, types, ty, .binding);
        const item = D.layout(types, ty).?.item;
        const element = if (borrowed) V.borrowedItem(types, item) else item;
        for (items, 0..) |expr_, i| {
            const value = try t.expr(expr_);
            try V.install(&t.g, types, element, try V.itemAddress(&t.g, home.address, i * stored.array.item.size), value);
        }
        return if (shape == .address) .{ .backing = home.address } else .{ .object = home };
    }

    /// A constant's items are static: a view of them, or of a row in them,
    /// addresses read-only storage with the program's extent, never a frame.
    /// Its folded items are not evaluated again.
    fn constantArray(t: *Translate, ty: F.ValueTypeId, items: []const *C.Expr) Error!@FieldType(V.Value, "repr") {
        const shape = V.layout(t.p.module.typeDecls(), ty).?;
        const address = try t.g.emit(.ptr, .{ .static_addr = t.p.constant(ty, items) });
        return if (shape == .address) .{ .backing = address } else .{ .object = .{ .address = address } };
    }

    fn checkOutputOperand(t: *Translate, site_id: F.OccId) void {
        const row = t.cursor.boundary(site_id, 0);
        if (@backingInt(row.input) != t.cursor.next) t.cursor.fail(site_id, "output operand is not the next occurrence ({d})", .{t.cursor.next});
    }

    fn outputOperand(t: *Translate, site_id: F.OccId, dest: F.ValueTypeId, x: *const C.Expr) Error!V.Value {
        t.checkOutputOperand(site_id);
        return t.exprTo(x, dest);
    }

    fn expr(t: *Translate, x: *const C.Expr) Error!V.Value {
        return t.exprTo(x, null);
    }

    fn exprTo(t: *Translate, x: *const C.Expr, requested: ?F.ValueTypeId) Error!V.Value {
        return t.exprWithCause(x, requested, null, null);
    }

    /// Only the returned error, a transparent conversion, or a wrapper's
    /// cause initializer supplies provenance. Other child evaluations (for
    /// example the wrapper's message) are not sources for this error.
    /// `local_place` is an optional read preference, not a required output
    /// type: only a direct local read can honor it.
    fn exprWithCause(t: *Translate, x: *const C.Expr, requested: ?F.ValueTypeId, cause: ?*ErrorCause, local_place: ?F.ValueTypeId) Error!V.Value {
        return t.exprWithOutput(x, requested, cause, local_place, null);
    }

    /// A fresh result arm can replace an expression's detached object home.
    /// Only the result injection and exact try may pass the destination on;
    /// constructor fields and call operands evaluate without it. A short
    /// literal can report its bytes without changing its evaluation.
    fn exprWithOutput(t: *Translate, x: *const C.Expr, requested: ?F.ValueTypeId, cause: ?*ErrorCause, local_place: ?F.ValueTypeId, output: ?*const ExprOutput) Error!V.Value {
        const stack = @import("../host/fresh_stack.zig");
        if (stack.low()) return stack.call(exprWithOutput, .{ t, x, requested, cause, local_place, output });
        const id = t.cursor.take(.expression);
        defer t.cursor.finish(id);
        var fact = t.cursor.value(id);
        const types = t.p.module.typeDecls();
        const dest = if (requested) |ty| V.outputType(types, fact.type, ty) else null;
        if (dest) |ty| fact.type = ty;
        const layout = V.layout(types, fact.type);
        const repr: @FieldType(V.Value, "repr") = switch (x.kind) {
            .int => |n| .{ .lane = try t.g.emit(layout.?.lane, .{ .iconst = @truncate(@as(u128, @bitCast(n))) }) },
            .float => |n| .{ .lane = try t.floatConstant(layout.?.lane, n) },
            .bits_convert => |operand| .{ .lane = try t.g.emit(layout.?.lane, .{ .bitcast = try t.operandLane(operand) }) },
            .neg => |neg| blk: {
                const input = try V.atTurn(&t.g, types, try t.expr(neg.operand), false);
                break :blk if (input.type.source.isLanes())
                    try Intrinsic.vectorUnary(&t.g, types, fact.type, input, .negate)
                else
                    .{ .lane = try t.negate(input.repr.lane, site(neg.loc)) };
            },
            .bool => |b| .{ .lane = try t.g.emit(.bool_, .{ .iconst = @intFromBool(b) }) },
            .local => blk: {
                if (local_place) |ty| fact.type = ty;
                const place = fact.place orelse t.cursor.fail(id, "local value has no place", .{});
                const binding = switch (t.cursor.body.place(place)) {
                    .binding, .selection => |b| b,
                    else => t.cursor.fail(id, "local value does not denote a binding", .{}),
                };
                const i = @backingInt(binding);
                if (ExprOutput.placedArm(output) == t.cells[i] and std.meta.eql(fact.type, t.stored[i])) break :blk .{ .object = .{ .address = t.cells[i] } };
                // A whole read into a fresh home is the snapshot itself.
                if (ExprOutput.armHome(output)) |home| if (t.recordHome(fact.type) and V.sameRepr(types, fact.type, t.stored[i])) {
                    try V.copyBytes(&t.g, home, t.cells[i], V.layout(types, fact.type).?.bytes());
                    break :blk .{ .object = .{ .address = home } };
                };
                break :blk (try t.localValue(fact, binding)).repr;
            },
            .moved => |i| blk: {
                const repr_: @FieldType(V.Value, "repr") = if (ExprOutput.placedArm(output) == t.cells[i] and std.meta.eql(fact.type, t.stored[i]))
                    .{ .object = .{ .address = t.cells[i] } }
                else
                    (try t.localValue(fact, @fromBackingInt(i))).repr;
                try t.actions(id, .take);
                break :blk repr_;
            },
            .taken => |take| blk: {
                if (take.projection != null) {
                    // The checked child describes the narrowed field. Taking
                    // uses the same path once, from the tracked owner home.
                    const projection = t.cursor.take(.expression);
                    t.cursor.finish(projection);
                }
                break :blk try t.takePart(id, fact, cause);
            },
            .taken_from => |take| blk: {
                _ = try t.expr(take.object);
                break :blk try t.takePart(id, fact, cause);
            },
            .ref => |ref| blk: {
                var indices: Indices = .{ .rest = ref.path };
                const pointer = try (try t.resolvePlace(fact.place.?, &indices)).address(&t.g);
                t.g.expose(pointer);
                break :blk .{ .backing = pointer };
            },
            .place_bound => |binding| blk: {
                const addr = try t.expr(binding.call);
                try t.returnedPlace(binding.local, addr);
                break :blk (try t.expr(binding.then)).repr;
            },
            .ptr_of => |operand| blk: {
                var ahead = t.cursor;
                const at = ahead.take(.expression);
                const value = try t.expr(operand);
                // A borrowed place gives its address; a byte of a `String`, read in place,
                // has its place's: where its checked index found it.
                const addr = switch (value.repr) {
                    .backing => |backing| backing,
                    else => try t.placeAddress(t.cursor.value(at).place.?),
                };
                t.unbindOpen();
                t.g.expose(addr);
                break :blk .{ .lane = addr };
            },
            .ptr_at => |ptr| blk: {
                const pointer = try t.expr(ptr.ptr);
                const idx = try t.operandLane(ptr.index);
                const item = V.pointee(t.p.module.typeDecls(), pointer.type).?;
                const stride_bytes = V.layout(t.p.module.typeDecls(), item).?.bytes().size;
                const addr = try t.offsetItem(pointer.repr.lane, idx, stride_bytes);
                t.located[@backingInt(id)] = addr;
                break :blk (try V.readStored(&t.g, t.p.module.typeDecls(), fact, item, addr)).repr;
            },
            .ptr_read => |ptr| blk: {
                const pointer = try t.expr(ptr);
                t.located[@backingInt(id)] = pointer.repr.lane;
                const item = V.pointee(types, pointer.type).?;
                try t.checkRunTake(id, x.origin);
                try t.accessLine(x.location());
                const value = if (layout.? == .lane and layout.?.lane == .bool_)
                    V.fromFacts(fact, .{ .lane = try V.readCBool(&t.g, pointer.repr.lane) })
                else
                    try V.readStored(&t.g, types, fact, item, pointer.repr.lane);
                try t.actions(id, .take);
                break :blk value.repr;
            },
            .ptr_null => .{ .lane = try t.g.emit(.ptr, .pnull) },
            .as_void => |operand| blk: {
                const input = try t.expr(operand);
                if (V.cPointer(types, input.type) == V.cPointer(types, fact.type)) break :blk input.repr;
                break :blk try V.fromCPointer(&t.g, types, fact.type, try V.cPointerLane(&t.g, input));
            },
            .ptr_read_string => |operand| blk: {
                const pointer = try V.cPointerLane(&t.g, try t.expr(operand));
                const home = try V.reserve(&t.g, layout.?);
                try t.g.effect(.{ .runtime_call = .{ .callee = .read_c_string, .args = try t.g.a.dupe(G.Value, &.{ home, pointer }) } });
                break :blk .{ .object = .{ .address = home } };
            },
            .ptr_copy_items => |op| blk: {
                try t.copyItems(op);
                break :blk .unit;
            },
            .ptr_read_bytes => |op| blk: {
                const pointer = try V.cPointerLane(&t.g, try t.expr(op.ptr));
                const count = try t.operandLane(op.count);
                const home = try V.reserve(&t.g, layout.?);
                const args = try t.g.a.dupe(G.Value, &.{ home, pointer, count, try t.siteValue(op.loc) });
                try t.g.effect(.{ .runtime_call = .{ .callee = .read_c_bytes, .args = args } });
                break :blk .{ .object = .{ .address = home } };
            },
            .ptr_add => |info| blk: {
                const pointer = try t.expr(info.ptr);
                const index = try t.operandLane(info.index);
                const bytes = try t.g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ index, try t.stride(pointer.type) } } });
                break :blk .{ .lane = try t.g.emit(.ptr, .{ .ptr_add = .{ pointer.repr.lane, bytes } }) };
            },
            .ptr_resize => |r| blk: {
                const ptr = try t.expr(r.ptr);
                const count = try t.operandLane(r.count);
                const at = if (r.loc.in_std) @as(G.Value, @fromBackingInt(@intCast(t.g.shape.params.len))) else try t.g.emit(.ptr, .{ .data_addr = try std.fmt.allocPrint(t.g.a, "{s}:{d}:{d}", .{ r.loc.file, r.loc.line, r.loc.col }) });
                const item = V.layout(t.p.module.typeDecls(), V.pointee(t.p.module.typeDecls(), ptr.type).?).?.bytes();
                break :blk .{ .lane = try V.resize(&t.g, ptr.repr.lane, count, item, at) };
            },
            .ptr_drops => |ty| .{ .lane = try t.g.emit(.bool_, .{ .iconst = @intFromBool((F.ValueTypeId{ .source = ty }).needsDrop(t.p.module.typeDecls())) }) },
            .ptr_try_fill_bytes => |op| .{ .lane = try t.tryFillBytes(op) },
            .clone => |c| blk: {
                const source = try t.keyInput(c.operand);
                const recipe = t.p.cloneOp(fact.type.source);
                const l = layout.?;
                if (l == .unit) break :blk .unit;
                if (l == .lane and source.value.repr == .lane) break :blk source.value.repr;
                const home = try V.reserveTyped(&t.g, l, fact.type);
                if (recipe == .generated) try V.zeroBytes(&t.g, home, l.bytes());
                try recipe.apply(&t.g, types, t.p.cloneBase(), fact.type, home, source, site(c.loc), try t.siteValue(c.loc));
                break :blk if (l == .lane) .{ .lane = try V.read(&t.g, l.lane, home) } else .{ .object = .{ .address = home } };
            },
            .convert => |c| .{ .lane = try t.numericConvert(try t.operandLane(c.operand), layout.?.lane, site(c.loc)) },
            .hash => |h| blk: {
                const input = try t.keyInput(h.operand);
                const op = t.p.keyOp(.hash, input.value.type.source);
                break :blk .{ .lane = try op.apply(&t.g, types, t.p.keyBase(), input, null, site(h.loc)) };
            },
            .wrap_convert => |operand| .{ .lane = try t.g.emit(layout.?.lane, .{ .convert = try t.operandLane(operand) }) },
            .bit_not => |operand| blk: {
                const input = try V.atTurn(&t.g, types, try t.expr(operand), false);
                break :blk if (input.type.source.isLanes())
                    try Intrinsic.vectorUnary(&t.g, types, fact.type, input, .bit_not)
                else
                    .{ .lane = try Intrinsic.bitNot(&t.g, input.repr.lane) };
            },
            .default => |d| try t.defaultValue(id, d),
            .not => |operand| blk: {
                const v = try t.operandLane(operand);
                const zero = try t.g.emit(.bool_, .{ .iconst = 0 });
                break :blk .{ .lane = try t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ v, zero } } }) };
            },
            .binary => |b| blk: {
                const loc = site(b.loc);
                // SIMD computations are normalized to a typed home, never fed
                // through the scalar equality/ordering dispatcher.
                if (fact.type.source.isLanes()) {
                    const lhs = try V.atTurn(&t.g, types, try t.expr(b.lhs), true);
                    const rhs = try t.expr(b.rhs);
                    break :blk try Intrinsic.vectorBinary(&t.g, types, fact.type, plan.vectorOperator(b.op, lhs.type.source).?, lhs, rhs, loc);
                }
                break :blk .{ .lane = try t.binaryExpr(id, b.op, b.lhs, b.rhs, loc) };
            },
            .select => |s| blk: {
                const mask = try V.atTurn(&t.g, types, try t.expr(s.mask), true);
                const yes = try V.atTurn(&t.g, types, try t.expr(s.a), true);
                const no = try t.expr(s.b);
                break :blk try Intrinsic.vectorSelect(&t.g, types, fact.type, mask, yes, no);
            },
            .call => |c| blk: {
                const out = if (ExprOutput.callHome(output)) |target| t.forwardCallOutput(id, fact, c, target) else null;
                break :blk (try t.callInto(c, out)).repr;
            },
            .array_filled => |filled| blk: {
                const seed = try t.keyInput(filled.value);
                const array = layout.?.array;
                const home = try V.freshHome(&t.g, types, fact.type, .binding);
                try t.fillArray(home.address, array, D.layout(types, fact.type).?.item, seed, filled.loc);
                break :blk .{ .object = home };
            },
            .array_lit => |items| if (x.constant_array) try t.constantArray(fact.type, items) else try t.arrayLiteral(fact.type, items, false),
            .borrowed_items => |items| try t.arrayLiteral(fact.type, items, true),
            .list_index => |xidx| blk: {
                const object = try t.exprTo(xidx.object, t.projectionBase(id, dest, layout.?, .item));
                const index = try t.operandLane(xidx.at.index);
                const addr = try t.checkedItem(V.address(object), object.type, index, xidx.at.loc);
                t.located[@backingInt(id)] = addr;
                const run = D.layout(t.p.module.typeDecls(), object.type) orelse @panic("internal compiler error: core item has no run layout");
                // A checked item read is a whole snapshot too, whose copy the
                // memory pass or path leaves forward or move to the paths that
                // read it.
                const item = if (t.p.optimise.passes.contains(.@"path-leaves") or t.p.optimise.passes.contains(.memory)) &V.readBinding else &V.readStored;
                break :blk (try item(&t.g, t.p.module.typeDecls(), fact, run.item, addr)).repr;
            },
            .c_zero => blk: {
                const home = try V.freshHome(&t.g, types, fact.type, .binding);
                try V.zeroBytes(&t.g, home.address, layout.?.bytes());
                break :blk .{ .object = home };
            },
            .c_function => |symbol| blk: {
                const address = switch (t.p.c_addresses.get(symbol).?) {
                    .entry => |adapter| try t.g.emit(.ptr, .{ .sym_addr = adapter }),
                    .symbol => |imp| try t.g.emit(.ptr, .{ .import_addr = imp }),
                };
                break :blk try V.fromCPointer(&t.g, t.p.module.typeDecls(), fact.type, address);
            },
            .c_call => |c| blk: {
                const callee = t.p.import_keys.get(c.name).?;
                break :blk try t.foreignCall(id, x, fact, t.p.imports.items[@backingInt(callee)].shape, c.args, .{ .import = callee });
            },
            .c_pointer_call => |c| blk: {
                const code = try t.operandLane(c.through);
                const proto = (try plan.pointerPrototype(t.g.a, t.p, t.cursor.body, id, c)).?;
                break :blk try t.foreignCall(id, x, fact, proto, c.args, .{ .code = code });
            },
            .string => |bytes| blk: {
                if (output) |out| if (out.* == .short_string and bytes.len <= D.LiteralRun.inline_limit) {
                    out.short_string.* = bytes;
                };
                break :blk .{ .object = try t.stringLiteral(bytes) };
            },
            .variant => |variant| try t.aggregate(fact, variant.index, variant.fields, x.origin, cause, if (F.layout(types, fact.type) == .object) ExprOutput.armHome(output) else null),
            .ok => |value| blk: {
                if (output) |dest_| if (dest_.* == .return_result) {
                    if (try t.constructResultReturn(id, fact, value, false, dest_.return_result)) |built| break :blk built;
                };
                const payload = if (requested != null) F.layout(types, fact.type).result.ok else null;
                break :blk (try t.sum(fact.type, if (value) |arg| try t.exprTo(arg, payload) else null, false, null)).repr;
            },
            .fail => |value| blk: {
                if (output) |dest_| if (dest_.* == .return_result) {
                    if (try t.constructResultReturn(id, fact, value, true, dest_.return_result)) |built| break :blk built;
                };
                var source: ErrorCause = .{};
                const error_value = try t.exprWithCause(value, null, if (t.p.trace) &source else null, null);
                const trace = if (!t.p.trace) null else if (source.tag != null and !source.wrapped) source.tag else try t.errorTraceStep(source.tag, if (value.location()) |loc| loc.* else null, if (source.tag != null) .wrapped else .returned);
                break :blk (try t.sum(fact.type, error_value, true, trace)).repr;
            },
            .@"try" => |op| blk: {
                const binding = if (output) |out| if (out.* == .try_binding) out.try_binding else null else null;
                const forward = if (binding) |b| b.target else if (output) |out| if (out.* == .arm) out.arm.forward else null else null;
                // The successful expression normally produces a leaf. An
                // exact forwarded call instead supplies its enclosing result.
                switch (try t.tryResult(id, fact, op, forward, if (binding) |b| b.placed else null)) {
                    .payload => |payload| break :blk payload,
                    .forwarded => |result| return result,
                }
            },
            .struct_lit => |record| try t.aggregate(fact, null, record.fields, x.origin, cause, t.literalHome(fact.type, output)),
            .field => |f| blk: {
                const object = try t.exprTo(f.object, t.projectionBase(id, dest, layout.?, .field));
                const member = if (f.arm) |arm| V.variantField(t.p.module.typeDecls(), object.type, arm.index, f.index) else V.field(t.p.module.typeDecls(), object.type, f.index);
                const base = V.address(object);
                const addr = if (layout.? == .address)
                    try (try t.memberLocation(base, member, f.index, if (f.arm) |arm| arm.index else null)).address(&t.g)
                else
                    try member.address(&t.g, base);
                const stored = member.stored(types, object.type);
                if (member.foreign and layout.? == .lane and layout.?.lane == .bool_)
                    break :blk .{ .lane = try V.readCBool(&t.g, addr) };
                // A whole field of a binding is a snapshot as the binding's own read is.
                if (ExprOutput.armHome(output) == null and !member.indirect and !member.foreign and V.bindingFieldRead(t.cursor.body, id))
                    break :blk (try V.readBinding(&t.g, types, fact, stored, addr)).repr;
                break :blk (try V.readStoredInto(&t.g, types, fact, stored, addr, ExprOutput.armHome(output))).repr;
            },
            .null => .absent,
            .wrap => |operand| blk: {
                const payload = F.layout(types, fact.type).optional.payload;
                if (output) |dest_| if (dest_.* == .return_result) {
                    if (try t.someResultReturn(id, fact, operand, dest_.return_result)) |built| break :blk built;
                };
                // A wide one is built in place: a fresh payload is made in its home.
                if (t.p.optimise.optional_result_home and V.wideRecordOptional(types, fact.type)) {
                    const home = try V.freshHome(&t.g, types, fact.type, .binding);
                    const value = try t.exprWithOutput(operand, if (requested != null) payload else null, cause, null, &.{ .arm = .{ .home = home.address, .forward = null } });
                    var some = try V.optionalSomeAt(&t.g, types, fact.type, home.address, value);
                    some.repr.object.reuse = home.reuse;
                    break :blk some.repr;
                }
                const value = try t.exprWithCause(operand, if (requested != null) payload else null, cause, null);
                break :blk (try V.optionalSome(&t.g, types, fact.type, value)).repr;
            },
            .payload => |operand| blk: {
                // A place read of the payload keeps the base's storage: the
                // optional's tags stay around the payload's address. A
                // place-less base is projected in the home it is evaluated into.
                const base_id: F.OccId = @fromBackingInt(t.cursor.next);
                const base = t.cursor.value(base_id);
                const arm = ExprOutput.armHome(output);
                const in_place = if (t.p.optimise.narrow_result_place) V.narrowedResultPlace(types, t.cursor.body, id) else null;
                const place = in_place orelse if (dest != null and base.place != null)
                    base.type.withMode(F.ValueTypeId.readOriginMode(base.type.source))
                else
                    null;
                const arm_place = if (arm != null and place == null) V.plainOptionalPlace(types, t.cursor.body, base_id) else null;
                break :blk (try V.projectInto(&t.g, types, try t.exprWithCause(operand, place, cause, arm_place), fact, false, arm)).repr;
            },
            .error_of => |operand| if (layout.? == .nullable_address)
                try t.errorView(id, operand, cause)
            else
                try t.errorOf(id, fact, try t.expr(operand), cause),
            .interp => |text| try t.interpolate(id, text),
            .format => |f| blk: {
                const operand: F.OccId = @fromBackingInt(t.cursor.next);
                const value = try t.expr(f.value);
                const out = try t.expr(f.out);
                try t.formatValue(out.repr.backing, value, t.cursor.body.temporaryHome(operand) != null, .{}, null, &f.loc);
                break :blk .unit;
            },
            .parse => |operand| blk: {
                const text = try t.expr(operand);
                break :blk .{ .object = try Text.parseFloat(&t.g, t.p.module.typeDecls(), fact.type, text) };
            },
            .checked_convert => |operand| blk: {
                const value = try t.operandLane(operand);
                const to = V.scalar(fact.type.source.item()).?;
                const from = t.g.ty(value);
                const checked = to.needsConversionCheck(from);
                break :blk .{ .object = try V.optionalLane(&t.g, t.p.module.typeDecls(), fact.type, if (checked) .{ .check = .{ .conversion = .{ .value = value, .to = to } } } else .{ .condition = try t.g.emit(.bool_, .{ .iconst = 1 }) }, if (std.meta.eql(from, to)) .{ .value = value } else .{ .convert = value }) };
            },
            .list_str => |operand| blk: {
                // The checked owning operand has already emitted its take
                // actions. The runtime takes over the allocation, not the home.
                const bytes = try t.expr(operand);
                break :blk .{ .object = try D.stringFromList(&t.g, t.p.module.typeDecls(), fact.type, V.address(bytes)) };
            },
            .str_len => |operand| blk: {
                // The count is consumed now, before another operand or cleanup.
                const input: F.OccId = @fromBackingInt(t.cursor.next);
                const place = V.scalarBaseType(types, t.cursor.body, input, .field, t.p.optimise.narrow_result_place);
                const text = try t.exprTo(operand, place);
                const descriptor = D.layout(types, text.type).?;
                break :blk .{ .lane = try descriptor.count(&t.g, V.address(text)) };
            },
            inline .str_slice, .list_slice => |sl| .{ .object = try t.sliceRange(fact.type, sl.object, sl.start, sl.end, sl.inclusive, sl.loc) },
            .anon => |index| .{ .callable = try t.makeClosure(index) },
            .func => |fn_| blk: {
                const scoped = fact.type.mode == .callback;
                const target = t.p.named_addresses.get(.{ .function = fn_.func, .source = fact.type.source, .scoped = scoped }).?.?;
                break :blk try t.codeValue(target, fn_.func, scoped);
            },
            .array_slice => |operand| blk: {
                const input: F.OccId = @fromBackingInt(t.cursor.next);
                const backing = V.inlineArrayPlaceType(types, t.cursor.body, input);
                const run = try t.runOf(try t.exprTo(operand, backing));
                break :blk .{ .object = try run.view(&t.g, types, fact.type) };
            },
            .as_slice, .str_bytes, .bytes_str => |operand| blk: {
                const source = try t.expr(operand);
                const run = try t.runOf(source);
                break :blk .{ .object = try run.view(&t.g, t.p.module.typeDecls(), fact.type) };
            },
            .borrowed_slice => |operand| (try t.expr(operand)).repr,
            .own_items => |operand| blk: {
                const input = try t.expr(operand);
                const run = try D.layout(t.p.module.typeDecls(), input.type).?.project(&t.g, V.address(input));
                break :blk .{ .object = try run.view(&t.g, t.p.module.typeDecls(), fact.type) };
            },
            .dyn => |d| blk: {
                const witness = t.p.witness_index.get(d.table).?;
                const operand: F.OccId = @fromBackingInt(t.cursor.next);
                const requested_place = if (d.borrowed) null else V.witnessPlace(types, t.cursor.body, operand);
                const value = try t.exprTo(d.operand, requested_place);
                // The table reads the receiver's stored bytes: a nullable
                // view points at its payload, so it is materialized.
                const stored_at = value.repr == .backing and V.layout(types, value.type).? == .address;
                const data = if (stored_at or t.cursor.body.temporaryHome(operand) != null)
                    V.address(value)
                else
                    try W.materialize(&t.g, types, value);
                t.g.expose(data);
                break :blk .{ .object = try W.pack(&t.g, data, try t.g.emit(.ptr, .{ .witness_addr = witness })) };
            },
            .upcast => |u| blk: {
                const value = try t.expr(u.operand);
                const slot = plan.witnessBase(types, value.type, fact.type).?;
                break :blk .{ .object = try W.upcast(&t.g, value, slot) };
            },
            .group_error => t.group_error.?.repr,
            .task_result => blk: {
                // The success value of a propagated result is its first arm.
                const result = t.publishing.?.result;
                break :blk (try V.readStored(&t.g, types, fact, fact.type.withMode(.value), result)).repr;
            },
            .task_slot => |n| blk: {
                const publishing = t.publishing.?;
                const lane = V.layout(types, fact.type).?.laneFor().?;
                break :blk .{ .lane = try t.read(lane, try V.itemAddress(&t.g, publishing.context, publishing.slots[n])) };
            },
            .param_float,
            .type_const,
            .@"if",
            => unreachable,
        };
        return t.finishExpression(id, fact, repr);
    }

    fn finishExpression(t: *Translate, id: F.OccId, fact: F.Value, repr: @FieldType(V.Value, "repr")) Error!V.Value {
        const value = V.fromFacts(fact, repr);
        t.temporaries[@backingInt(id)] = value;
        try t.actions(id, .acquisition);
        try t.actions(id, .expression_end);
        return value;
    }

    fn projectionBase(t: *const Translate, projection: F.OccId, dest: ?F.ValueTypeId, result: V.Layout, kind: V.InlineProjection) ?F.ValueTypeId {
        const id: F.OccId = @fromBackingInt(t.cursor.next);
        // A raw source is usable only along a checked immediate projection.
        // In particular, an index may need the array snapshot before it runs.
        if (t.cursor.body.rawSource(id) != null and t.cursor.body.rawSource(projection) == null) return null;
        if (kind == .item) {
            const types = t.p.module.typeDecls();
            if (D.layout(types, t.cursor.value(id).type)) |run| {
                // A descriptor snapshot keeps the original items pointer.
                if (run.backing == .descriptor) return null;
            }
        }
        // A lane or a copied home of a member reads its own bytes in place:
        // copying the whole base first would copy every other member too.
        return t.projectionInput(dest) orelse if (result == .lane or result.isHome())
            V.scalarBaseType(t.p.module.typeDecls(), t.cursor.body, id, kind, t.p.optimise.narrow_result_place)
        else
            null;
    }

    fn projectionInput(t: *const Translate, dest: ?F.ValueTypeId) ?F.ValueTypeId {
        if (dest == null) return null;
        const id: F.OccId = @fromBackingInt(t.cursor.next);
        const input = t.cursor.value(id);
        if (V.layout(t.p.module.typeDecls(), input.type).? == .address) return null;
        // A place-less operand is projected in the home it is evaluated into.
        // A raw projection can instead read just the selected bytes.
        if (input.place == null and t.cursor.body.rawSource(id) == null) return null;
        return input.type.withMode(.read_place);
    }

    fn takePart(t: *Translate, site_id: F.OccId, fact: F.Value, cause: ?*ErrorCause) Error!@FieldType(V.Value, "repr") {
        const table = t.cursor.body;
        const types = t.p.module.typeDecls();
        const part = V.takenPart(table, types, site_id).?;
        const ty, const base = switch (table.place(part.root)) {
            .binding => |binding| .{ table.ownerHome(binding).?.type, t.homeCell(@backingInt(binding)) },
            .synthetic => |home| blk: {
                const input = t.temporaries[@backingInt(home.value)].?;
                break :blk .{ input.type, V.address(input) };
            },
            else => unreachable,
        };
        const path = table.partPath(part);
        if (cause) |target| {
            if (path.len == 0 and ty.source.isUnion() and fact.type.source == ty.source.unionError())
                target.tag = try t.errorTraceTag(ty, base);
        }
        const loc = try t.partLocation(ty, base, path);
        const addr = try loc.address(&t.g);
        const value = try V.snapshot(&t.g, types, fact, addr);
        t.taken_box = if (loc.indirect) addr else null;
        try t.actions(site_id, .take);
        t.taken_box = null;
        return value.repr;
    }

    /// The prototype's declared lanes in order, then promoted extras. A
    /// counted operand is its first item's address and its count.
    fn foreignArguments(t: *Translate, site_id: F.OccId, proto: G.Shape, operands: []const C.CArg) Error![]const G.Value {
        var args: std.ArrayList(G.Value) = .empty;
        const declared = proto.params;
        for (operands, 0..) |a, i| {
            const row = t.cursor.boundary(site_id, @intCast(i));
            const input = switch (a) {
                .value, .pointer, .read, .borrowed, .context, .items, .string => |expr_| try t.expr(expr_),
                .counted => |c| try t.expr(c.value),
                .null => null,
            };
            if (a == .counted) {
                const run = try t.runOf(input.?);
                try args.appendSlice(t.g.a, &.{ run.items, run.count });
                continue;
            }
            const at = args.items.len;
            if (proto.recordAt(at)) |record| {
                try args.append(t.g.a, try t.recordOperand(record, input.?));
                continue;
            }
            var lane = try t.foreignArgument(row, input);
            if (at >= declared.len) {
                lane = try V.promote(&t.g, lane);
            } else if (!std.meta.eql(t.g.ty(lane), declared[at])) {
                lane = try t.g.emit(declared[at], .{ .convert = lane });
            }
            try args.append(t.g.a, lane);
        }
        return args.items;
    }

    /// A call of C, `callee` or through `code`. A record result has a fresh
    /// caller home of whole words, passed before the declared operands, which
    /// the call fills as the target's convention says.
    fn foreignCall(t: *Translate, id: F.OccId, x: *const C.Expr, fact: F.Value, proto: G.Shape, operands: []const C.CArg, target: union(enum) { import: G.Import, code: G.Value }) Error!@FieldType(V.Value, "repr") {
        const home = if (proto.recordResult() != null) try V.freshWordHome(&t.g, t.p.module.typeDecls(), fact.type, .binding) else null;
        const mark = t.write_backs.items.len;
        const declared = try t.foreignArguments(id, proto, operands);
        try t.activateWriteBacks(mark);
        const args = if (home) |h| try std.mem.concat(t.g.a, G.Value, &.{ &.{h.address}, declared }) else declared;
        t.unbindOpen();
        const at = if (x.location()) |loc| site(loc.*) else null;
        const op: G.Op = switch (target) {
            .import => |callee| .{ .foreign_call = .{ .callee = callee, .shape = proto, .args = args, .site = at } },
            .code => |code| .{ .call_indirect = .{ .code = code, .shape = proto, .args = args, .site = at } },
        };
        if (home) |h| {
            _ = try t.foreignOp(.ptr, op);
            try t.writeBack(mark);
            return .{ .object = h };
        }
        const result = try t.foreignResult(fact.type, proto, op);
        try t.writeBack(mark);
        return result;
    }

    /// A C record by value, or a read view of one: a per-call copy of its
    /// value in a home of whole words, from which the call reads what the
    /// convention passes. The copy is the call's own, so it may also be the
    /// memory a convention passes by its address.
    fn recordOperand(t: *Translate, record: abi.Value, input: V.Value) Error!G.Value {
        const types = t.p.module.typeDecls();
        const ty: F.ValueTypeId = .{ .source = input.type.source };
        const home = try V.slot(&t.g, .{ .size = std.mem.alignForward(u32, record.size, 8), .alignment = @max(16, record.alignment) });
        try V.install(&t.g, types, ty, home, input);
        t.g.expose(home);
        return home;
    }

    /// A C call from a `#c(blocks)` or `#c(thread_bound)` body gives up the
    /// CPU task's slot until C returns; it stays on this thread, and a
    /// synchronous callback's C entry retakes the slot while Kova runs.
    fn foreignOp(t: *Translate, lane: ?G.Ty, op: G.Op) Error!?G.Value {
        const mark = t.p.module.functionAt(t.function).c_call_mark;
        const pauses = mark == .blocks or mark == .thread_bound;
        if (pauses) try t.g.effect(.{ .runtime_call = .{ .callee = .cpu_pause, .args = &.{} } });
        const value = if (lane) |l| try t.g.emit(l, op) else null;
        if (lane == null) try t.g.effect(op);
        if (pauses) try t.g.effect(.{ .runtime_call = .{ .callee = .cpu_resume, .args = &.{} } });
        return value;
    }

    fn foreignResult(t: *Translate, ty: F.ValueTypeId, proto: G.Shape, op: G.Op) Error!@FieldType(V.Value, "repr") {
        const lane = proto.result orelse {
            _ = try t.foreignOp(null, op);
            return .unit;
        };
        const value = (try t.foreignOp(lane, op)).?;
        if (ty.source == .void) return .unit;
        const types = t.p.module.typeDecls();
        if (lane == .ptr and V.cPointer(types, ty) != null) return V.fromCPointer(&t.g, types, ty, value);
        // C's integer of the same width can have its own signedness.
        const own = V.abiScalar(types, ty).?;
        return .{ .lane = if (std.meta.eql(own, lane)) value else try t.g.emit(own, .{ .convert = value }) };
    }

    fn foreignArgument(t: *Translate, row: F.Boundary, input: ?V.Value) Error!G.Value {
        const types = t.p.module.typeDecls();
        return switch (row.foreign.?) {
            .value, .pointer, .null_pointer => V.foreignArgument(&t.g, row, input),
            .snapshot_address => blk: {
                const value = input.?;
                // A read view (a read-only record formal) is copied as its
                // value: its backing can be a field C put off its alignment.
                const ty: F.ValueTypeId = if (V.layout(types, value.type).? == .address) .{ .source = value.type.source } else value.type;
                const home = try V.reserveTyped(&t.g, V.layout(types, ty).?, ty);
                try V.install(&t.g, types, ty, home, value);
                t.g.expose(home);
                break :blk home;
            },
            .place_address => if (row.write_back) try t.writeBackCopy(input.?.repr.backing, input.?.type) else input.?.repr.backing,
            .callback_context => if (input.?.repr == .backing) input.?.repr.backing else try t.placeAddress(input.?.place.?),
            .string => V.read(&t.g, .ptr, V.address(input.?)),
            .items => blk: {
                const value = input.?;
                const run = try t.runOf(value);
                // Empty Lists can have a null items pointer. C receives an aligned,
                // non-null address even at count zero, never a dereferenceable item.
                const nil = try t.g.emit(.ptr, .pnull);
                const present = try t.g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ run.items, nil } } });
                const item = V.layout(types, run.layout.item).?.bytes();
                const empty = try V.slot(&t.g, .{ .size = 0, .alignment = item.alignment });
                break :blk try t.g.emit(.ptr, .{ .select = .{ .cond = present, .yes = run.items, .no = empty } });
            },
            .counted, .counted_address => unreachable,
        };
    }

    fn runOf(t: *Translate, value: V.Value) Error!D.Run {
        const l = D.layout(t.p.module.typeDecls(), value.type).?;
        // For an inline place use the checked source, not the snapshot of its
        // value. An unnamed array evaluation's home is its temporary backing.
        const base = if (l.backing == .inline_array and value.repr != .backing and value.place != null)
            try t.placeAddress(value.place.?)
        else
            V.address(value);
        if (l.backing == .inline_array) t.g.expose(base);
        return l.project(&t.g, base);
    }

    fn sliceRange(t: *Translate, dest: F.ValueTypeId, object: *const C.Expr, start: ?*const C.Expr, end: ?*const C.Expr, inclusive: bool, loc: C.Loc) Error!V.Home {
        const source = try t.expr(object);
        const bounds: D.Range = .{
            .start = if (start) |expr_| try t.operandLane(expr_) else null,
            .end = if (end) |expr_| try t.operandLane(expr_) else null,
            .inclusive = inclusive,
        };
        const run = try (try t.runOf(source)).checkedRange(&t.g, bounds, site(loc));
        return run.view(&t.g, t.p.module.typeDecls(), dest);
    }

    fn interpolate(t: *Translate, id: F.OccId, text: @FieldType(C.Expr.Kind, "interp")) Error!@FieldType(V.Value, "repr") {
        const buffer = if (text.out) |out| V.address(try t.expr(out)) else fresh: {
            // The facts acquire a new buffer before any piece: a failed piece releases it.
            if (t.text_buffers.get(id)) |buffer| {
                try Text.call(&t.g, .string_keep_first, &.{ buffer, try t.g.emit(G.word, .{ .iconst = 0 }), try t.g.emit(.ptr, .pnull) });
                break :fresh buffer;
            }
            const buffer = try Text.buffer(&t.g);
            for (t.cursor.body.template.storage) |row| {
                if (row.begin.site == id and row.acquisition == .text_builder) {
                    try t.allocations.put(t.g.a, row.place, buffer);
                    break;
                }
            }
            break :fresh buffer;
        };
        const pieces = text.pieces;
        const values = try t.g.a.alloc(struct { typed: V.Value, semantic_home: bool, width: ?G.Value, places: ?G.Value }, pieces.len);
        var last: usize = 0;
        for (pieces, 0..) |piece, i| if (piece == .value) {
            last = i;
        };
        for (pieces, values, 0..) |piece, *value, i| if (piece == .value) {
            const operand: F.OccId = @fromBackingInt(t.cursor.next);
            // A later piece may change its place; a width or places is a name.
            const later = i < last;
            value.* = .{
                .typed = try t.pieceAtTurn(try t.expr(piece.value.expr), Text.Style.of(piece.value.spec), piece.value.places != null, later),
                .semantic_home = t.cursor.body.temporaryHome(operand) != null,
                .width = if (piece.value.width) |width| try t.operandLane(width) else null,
                .places = if (piece.value.places) |places| try t.operandLane(places) else null,
            };
        };
        for (pieces, values) |piece, *value| switch (piece) {
            .bytes => |bytes| try Text.append(&t.g, buffer, bytes),
            .value => |p| {
                const style = Text.Style.of(p.spec);
                const decoration = try Text.Scope.begin(&t.g, buffer, style, value.width);
                const at = if (p.loc) |*loc| loc else null;
                try t.formatValue(buffer, value.typed, value.semantic_home, style, value.places, at);
                const ascii = Text.recipe(t.p.module.typeDecls(), value.typed.type, style, value.places != null).?.ascii();
                try decoration.end(&t.g, buffer, style, value.width, ascii);
            },
        };
        if (text.out != null) return .unit;
        try t.actions(id, .expression_finish);
        return .{ .object = .{ .address = buffer } };
    }

    /// A primitive piece is copied at its turn when a `later` operand follows
    /// (`V.atTurn`); any other piece is read where it lies, which the checker
    /// keeps unchanged until the text is built (`Text.pieceAtTurn`).
    fn pieceAtTurn(t: *Translate, value: V.Value, style: Text.Style, places: bool, later: bool) Error!V.Value {
        const types = t.p.module.typeDecls();
        return if (Text.pieceAtTurn(types, value.type, style, places)) V.atTurn(&t.g, types, value, later) else value;
    }

    fn formatValue(t: *Translate, buffer: G.Value, value: V.Value, semantic_home: bool, spec: Text.Style, places: ?G.Value, at: ?*const C.Loc) Error!void {
        const types = t.p.module.typeDecls();
        const recipe = Text.recipe(types, value.type, spec, places != null).?;
        if (recipe == .aggregate_literal or recipe == .optional) return t.p.display().render(&t.g, buffer, value, spec.literal, if (at) |loc| site(loc.*) else null);
        if (recipe != .custom) return Text.format(&t.g, types, buffer, value, recipe, .{ .static = spec.places, .dynamic = places, .site = if (places != null and recipe != .columns) try t.allocationSite(at) else null });
        const function = recipe.custom;
        const facts = requiredFacts(t.p.module.functionAt(function).body.facts);
        const formal = facts.binding(facts.formal(0)).type;
        const self = try V.readArgument(&t.g, types, formal, value, semantic_home);
        t.g.expose(buffer);
        const args = try t.g.a.dupe(G.Value, &.{ self, buffer });
        try t.g.effect(.{ .call = .{ .callee = t.p.index.get(function).?, .args = args, .site = if (at) |loc| site(loc.*) else null } });
    }

    /// A primitive operand's lane; one read through a place, such as a call's
    /// returned `mut usize`, is read now (`V.atTurn`).
    fn operandLane(t: *Translate, operand: *const C.Expr) Error!G.Value {
        return (try V.atTurn(&t.g, t.p.module.typeDecls(), try t.expr(operand), false)).repr.lane;
    }

    fn keyInput(t: *Translate, operand: *const C.Expr) Error!V.KeyInput {
        const id: F.OccId = @fromBackingInt(t.cursor.next);
        return .{ .value = try t.expr(operand), .semantic_home = t.cursor.body.temporaryHome(id) != null };
    }

    /// An operator's operand as `V.atTurn` reads it; read through a place, it
    /// is an object in a home that outlasts the operator, as an owned
    /// temporary's is (`plan.Scan.operandAtTurn`).
    fn operandAtTurn(t: *Translate, operand: *const C.Expr, copy: bool, tag_input: ?F.OccId, capture: ?*const ExprOutput) Error!V.KeyInput {
        const id: F.OccId = @fromBackingInt(t.cursor.next);
        const types = t.p.module.typeDecls();
        const place = if (tag_input == id) V.wideTagPlace(types, t.cursor.body, id) else null;
        const value = try t.exprWithOutput(operand, place, null, place, capture);
        const taken = try V.atTurn(&t.g, types, value, copy and (place == null or !std.meta.eql(place.?, value.type)));
        return .{ .value = taken, .semantic_home = t.cursor.body.temporaryHome(id) != null or (value.repr == .backing and taken.repr == .object) };
    }

    fn equalValues(t: *Translate, op: V.KeyOp, lhs: V.KeyInput, rhs: V.KeyInput, equal: bool, loc: ?G.Site) !G.Value {
        // Keep scalar float inequality as one unordered predicate, so a branch
        // can consume its flags rather than a negated materialized equality.
        if (!equal and op == .lane and op.lane.isFloat() and lhs.value.repr == .lane and rhs.value.repr == .lane)
            return t.g.emit(.bool_, .{ .compare = .{ .op = .ne, .operands = .{ lhs.value.repr.lane, rhs.value.repr.lane } } });
        const same = try op.apply(&t.g, t.p.module.typeDecls(), t.p.keyBase(), lhs, rhs, loc);
        if (equal) return same;
        return t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ same, try t.g.emit(.bool_, .{ .iconst = 0 }) } } });
    }

    fn stringLiteral(t: *Translate, bytes: []const u8) !V.Home {
        return D.stringLiteral(&t.g, bytes);
    }

    /// A borrowed `.error`: the address of the error arm in the result's
    /// storage when it failed, else null.
    fn errorView(t: *Translate, id: F.OccId, operand: *const C.Expr, cause: ?*ErrorCause) Error!@FieldType(V.Value, "repr") {
        const types = t.p.module.typeDecls();
        const input: F.OccId = @fromBackingInt(t.cursor.next);
        const base = plan.errorViewBase(t.cursor.body, input).?;
        const read_type = t.cursor.value(input).type;
        const local: ?usize = if (base == .local) @backingInt(base.local) else null;
        // A local's cell holds the result's error arm even where a view
        // success makes it no place of the whole result (`holdsPlace`).
        const whole = if (local) |i| V.holdsPlace(types, t.stored[i]) else false;
        const value = try t.exprTo(operand, if (whole) read_type.withMode(.read_place) else null);
        const stored = if (local) |i| t.stored[i] else value.type;
        const result = if (local != null and !whole) t.cells[local.?] else V.address(value);
        if (cause) |target| target.tag = try t.errorTraceTag(stored, result);
        t.g.expose(result);
        const failed = try t.g.block();
        const succeeded = try t.g.block();
        const done = try t.g.blockWith(&.{.ptr});
        t.g.end(.{ .branch = .{ .cond = try t.read(.bool_, try V.sumTag(&t.g, types, stored, result)), .yes = failed, .no = succeeded } });
        t.g.begin(failed);
        // The error arm starts the result's shared payload area.
        try t.actions(id, .present);
        try t.g.jumpWith(done, &.{result});
        // Each edge runs only its own point's actions.
        t.g.begin(succeeded);
        try t.actions(id, .absent);
        try t.g.jumpWith(done, &.{try t.g.emit(.ptr, .pnull)});
        t.g.begin(done);
        return .{ .backing = t.g.param(done, 0) };
    }

    fn errorOf(t: *Translate, id: F.OccId, fact: F.Value, operand: V.Value, cause: ?*ErrorCause) Error!@FieldType(V.Value, "repr") {
        const types = t.p.module.typeDecls();
        const home = try V.reserveTyped(&t.g, V.layout(types, fact.type).?, fact.type);
        if (cause) |target| target.tag = try t.errorTraceTag(operand.type, V.address(operand));
        const tag = try t.read(.bool_, try V.sumTag(&t.g, types, operand.type, V.address(operand)));
        const failed = try t.g.block();
        const succeeded = try t.g.block();
        const done = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = tag, .yes = failed, .no = succeeded } });
        t.g.begin(failed);
        const payload = F.layout(types, fact.type).optional.payload;
        const err = try V.project(&t.g, types, operand, .{ .type = payload }, true);
        try V.install(&t.g, types, fact.type, home, try V.optionalSome(&t.g, types, fact.type, err));
        try t.actions(id, .present);
        t.g.end(.{ .jump = .{ .to = done } });
        t.g.begin(succeeded);
        try t.actions(id, .absent);
        try V.install(&t.g, types, fact.type, home, V.fromFacts(fact, .absent));
        t.g.end(.{ .jump = .{ .to = done } });
        t.g.begin(done);
        return (try V.snapshot(&t.g, types, fact, home)).repr;
    }

    fn defaultValue(t: *Translate, id: F.OccId, d: @FieldType(C.Expr.Kind, "default")) Error!@FieldType(V.Value, "repr") {
        const types = t.p.module.typeDecls();
        const result = t.cursor.value(id);
        const result_layout = V.layout(types, result.type).?;
        const optional = try V.atTurn(&t.g, types, try t.expr(d.optional), false);
        const present = try V.present(&t.g, types, optional);
        const keep = try t.g.block();
        const fallback = try t.g.block();
        // A scalar result is the join's parameter; a literal absence passes
        // no value from the present edge, so its result keeps a home.
        if (result_layout == .lane and optional.repr != .absent) {
            const done = try t.g.blockWith(&.{result_layout.lane});
            t.g.end(.{ .branch = .{ .cond = present, .yes = keep, .no = fallback } });
            t.g.begin(keep);
            const payload = F.layout(types, optional.type).optional.payload;
            const value = try V.laneOf(&t.g, types, result.type, try V.project(&t.g, types, optional, .{ .type = payload }, false));
            try t.actions(id, .present);
            try t.g.jumpWith(done, &.{value});
            t.g.begin(fallback);
            try t.actions(id, .absent);
            const alt = try V.laneOf(&t.g, types, result.type, try t.expr(d.alt));
            try t.g.jumpWith(done, &.{alt});
            t.g.begin(done);
            return .{ .lane = t.g.param(done, 0) };
        }
        const home = try V.reserveTyped(&t.g, result_layout, result.type);
        const done = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = present, .yes = keep, .no = fallback } });
        t.g.begin(keep);
        // A literal absence can leave the present edge unreachable at run time.
        if (optional.repr != .absent) {
            const payload = F.layout(types, optional.type).optional.payload;
            const value = try V.project(&t.g, types, optional, .{ .type = payload }, false);
            try V.install(&t.g, types, result.type, home, value);
        }
        try t.actions(id, .present);
        t.g.end(.{ .jump = .{ .to = done } });
        t.g.begin(fallback);
        try t.actions(id, .absent);
        const alt = try t.expr(d.alt);
        if (V.layout(types, result.type).? != .unit) try V.install(&t.g, types, result.type, home, alt);
        t.g.end(.{ .jump = .{ .to = done } });
        t.g.begin(done);
        return (try V.snapshot(&t.g, types, result, home)).repr;
    }

    fn match(t: *Translate, id: F.OccId, x: C.Match) Error!void {
        const types = t.p.module.typeDecls();
        // A subject read through a place is matched where it lies.
        var subject = try V.atTurn(&t.g, types, try t.expr(x.subject), false);
        const absent = if (x.null_block != null) try t.g.block() else null;
        if (absent) |no| {
            const present = try V.present(&t.g, types, subject);
            const yes = try t.g.block();
            t.g.end(.{ .branch = .{ .cond = present, .yes = yes, .no = no } });
            t.g.begin(yes);
            subject = try V.project(&t.g, types, subject, .{ .type = F.layout(types, subject.type).optional.payload }, false);
        }
        var join: ?G.Block = null;
        if (subject.type.source == .string) {
            try t.matchStrings(subject, x, &join);
        } else {
            try t.matchScalars(subject, x, &join);
        }
        try t.matchArm(x.blocks[x.blocks.len - 1], &join);
        // The facts walker indexes the absent arm after the present arms.
        if (absent) |no| {
            t.g.begin(no);
            try t.matchArm(x.null_block.?, &join);
        }
        if (join) |done| {
            t.g.begin(done);
            try t.actions(id, .scope_end);
        } else t.noFallthrough(id, .scope_end);
    }

    /// The index of `x`'s last block, which runs when no other does: its
    /// arm's values need no test.
    fn defaultArm(x: C.Match) u32 {
        return @intCast(x.blocks.len - 1);
    }

    fn matchSwitch(t: *Translate, tag: G.Value, x: C.Match, join: *?G.Block) Error!void {
        const int = t.g.ty(tag).int;
        const default_arm = defaultArm(x);
        var count: usize = 0;
        for (x.arms) |arm| count += @intFromBool(arm != default_arm);
        const blocks = try t.g.a.alloc(G.Block, default_arm);
        const keys = try t.g.a.alloc(u64, count);
        const targets = try t.g.a.alloc(G.Block, count + 1);
        for (blocks) |*to| to.* = try t.g.block();
        var k: usize = 0;
        for (x.values, x.arms) |v, arm| {
            if (arm == default_arm) continue;
            keys[k] = @as(u64, @truncate(@as(u128, @bitCast(v.min)))) & int.mask();
            targets[k] = blocks[arm];
            k += 1;
        }
        const other = try t.g.block();
        targets[count] = other;
        t.g.end(.{ .switch_ = .{ .value = tag, .keys = keys, .targets = targets } });
        // Emit the arms in facts order before sorting the dispatch keys.
        for (blocks, x.blocks[0..default_arm]) |to, arm| {
            t.g.begin(to);
            try t.matchArm(arm, join);
        }
        G.Switch.sort(keys, targets, int);
        t.g.begin(other);
    }

    fn matchScalars(t: *Translate, subject: V.Value, x: C.Match, join: *?G.Block) Error!void {
        const types = t.p.module.typeDecls();
        const scalar = if (subject.repr == .lane)
            subject.repr.lane
        else if (subject.type.source.isInt())
            try t.read(V.scalar(subject.type.source).?, V.address(subject))
        else
            try t.read(V.enum_tag, try V.sumTag(&t.g, types, subject.type, V.address(subject)));
        const lane = t.g.ty(scalar);
        const default_arm = defaultArm(x);
        // A chain tests keys in source order, one compare each, and keeps
        // each test's facts visible to the scalar passes; the one rule for
        // tests of one key (`G.Switch.plan`) says when a switch does better.
        if (t.p.optimise.literal_switches and lane == .int) plan: {
            const keys = try t.g.a.alloc(u64, x.values.len);
            const targets = try t.g.a.alloc(G.Block, x.values.len);
            for (x.values, x.arms, keys, targets) |v, arm, *key, *to| {
                if (v.min != v.max) break :plan;
                key.* = @as(u64, @truncate(@as(u128, @bitCast(v.min)))) & lane.int.mask();
                to.* = @fromBackingInt(arm);
            }
            if (G.Switch.plan(lane.int, keys, targets, @fromBackingInt(default_arm)) == .chain) break :plan;
            return t.matchSwitch(scalar, x, join);
        }
        var k: usize = 0;
        while (k < x.values.len) {
            const arm = x.arms[k];
            if (arm == default_arm) {
                k += 1;
                continue;
            }
            // An arm's keys are tested in turn before its one body.
            const yes = try t.g.block();
            var no: G.Block = undefined;
            while (k < x.values.len and x.arms[k] == arm) : (k += 1) {
                const values = x.values[k];
                no = try t.g.block();
                const first = try t.g.emit(lane, .{ .iconst = @truncate(@as(u128, @bitCast(values.min))) });
                const fits = if (values.min == values.max) try V.equalLanes(&t.g, scalar, first) else blk: {
                    const at_least = try t.g.emit(.bool_, .{ .compare = .{ .op = .le, .operands = .{ first, scalar } } });
                    const upper = try t.g.block();
                    t.g.end(.{ .branch = .{ .cond = at_least, .yes = upper, .no = no } });
                    t.g.begin(upper);
                    const last = try t.g.emit(lane, .{ .iconst = @truncate(@as(u128, @bitCast(values.max))) });
                    break :blk try t.g.emit(.bool_, .{ .compare = .{ .op = .le, .operands = .{ scalar, last } } });
                };
                t.g.end(.{ .branch = .{ .cond = fits, .yes = yes, .no = no } });
                if (k + 1 < x.values.len and x.arms[k + 1] == arm) t.g.begin(no);
            }
            t.g.begin(yes);
            try t.matchArm(x.blocks[arm], join);
            t.g.begin(no);
        }
    }

    fn matchStrings(t: *Translate, subject: V.Value, x: C.Match, join: *?G.Block) Error!void {
        if (x.values.len == 0) return;
        const g = &t.g;
        const a = g.a;
        const default_arm = defaultArm(x);
        const bodies = try a.alloc(G.Block, default_arm);
        for (bodies) |*b| b.* = try g.block();
        const fallback = try g.block();
        // Per value: its arm's body, or the fallback for the last block's.
        const entries = try a.alloc(G.Block, x.values.len);
        var groups: std.AutoArrayHashMapUnmanaged(usize, std.ArrayList(usize)) = .empty;
        for (x.values, entries, x.arms, 0..) |value, *arm_block, arm, i| {
            arm_block.* = if (arm == default_arm) fallback else bodies[arm];
            const bucket = try groups.getOrPut(a, x.strings[@intCast(value.min)].len);
            if (!bucket.found_existing) bucket.value_ptr.* = .empty;
            try bucket.value_ptr.append(a, i);
        }

        const layout = D.layout(t.p.module.typeDecls(), subject.type).?;
        const home = V.address(subject);
        const count = try layout.count(g, home);
        for (groups.keys(), groups.values(), 0..) |length, members, i| {
            const same_length = if (length == 0) entries[members.items[0]] else try g.block();
            const next_length = if (i + 1 == groups.count()) fallback else try g.block();
            const len = try g.emit(G.word, .{ .iconst = length });
            g.end(.{ .branch = .{ .cond = try V.equalLanes(g, count, len), .yes = same_length, .no = next_length } });
            if (length != 0) {
                g.begin(same_length);
                const run = try D.LiteralRun.begin(g, try layout.items(g, home), length);
                for (members.items, 0..) |member, j| {
                    const next = if (j + 1 == members.items.len) fallback else try g.block();
                    try run.branch(g, x.strings[@intCast(x.values[member].min)], entries[member], next);
                    if (next != fallback) g.begin(next);
                }
            }
            if (next_length != fallback) g.begin(next_length);
        }

        // Tests can be reordered because checked patterns are disjoint. Keep
        // arm emission in occurrence order to consume the same checked facts.
        for (bodies, x.blocks[0..default_arm]) |arm_entry, arm| {
            g.begin(arm_entry);
            try t.matchArm(arm, join);
        }
        g.begin(fallback);
    }

    fn matchArm(t: *Translate, arm: C.Block, join: *?G.Block) Error!void {
        // A cell an arm chose doesn't dominate the next arm.
        const chosen = t.chosen.items.len;
        try t.scope(arm.stmts, arm.end);
        for (t.chosen.items[chosen..]) |i| t.cells[i] = unallocated_cell;
        t.chosen.shrinkRetainingCapacity(chosen);
        if (t.g.current != null) {
            if (join.* == null) join.* = try t.g.block();
            t.g.end(.{ .jump = .{ .to = join.*.? } });
        }
    }

    fn sum(t: *Translate, ty: F.ValueTypeId, value: ?V.Value, failed: bool, trace: ?G.Value) Error!V.Value {
        const types = t.p.module.typeDecls();
        const l = V.layout(types, ty).?;
        const home = try V.reserveTyped(&t.g, l, ty);
        const shape = F.layout(types, ty).result;
        const leaf = if (failed) shape.err else shape.ok;
        // A staged result is copied out in the same words as a direct return.
        // A field-by-field view conversion relies on a pre-cleared home.
        if (t.bounds and !t.p.trace and t.p.optimise.tagged_return_home and l.bytes().size <= V.inline_bytes and F.layout(types, leaf) != .copy_view) {
            try V.finishResult(&t.g, types, ty, home, value, failed, .clear);
        } else {
            try V.zeroBytes(&t.g, home, l.bytes());
            if (value) |v| try V.install(&t.g, types, leaf, home, v);
            if (failed) try t.write(try V.sumTag(&t.g, types, ty, home), trace orelse try t.g.emit(.bool_, .{ .iconst = 1 }));
        }
        return .{ .type = ty, .repr = .{ .object = .{ .address = home } } };
    }

    const TryValue = union(enum) { payload: @FieldType(V.Value, "repr"), forwarded: V.Value };

    fn tryResult(t: *Translate, id: F.OccId, result: F.Value, op: @FieldType(C.Expr.Kind, "try"), output: ?ReturnTarget, placed: ?*?G.Value) Error!TryValue {
        if (t.selected_error != null) return .{ .payload = try t.selectedFailure(id, op) };
        const types = t.declaredTypes();
        const forward = if (output) |dest| op.ret == dest.type.source and !t.hasReturnWork(id, .failed_try) and
            std.meta.eql(result.type, F.layout(types, dest.type).result.ok) else false;
        const v = try t.exprWithOutput(op.operand, null, null, null, if (forward) &.{ .forward_call = output.? } else null);
        const forwarded = forward and v.repr == .object and v.repr.object.address == output.?.home;
        if (forwarded and placed == null) {
            // Neither edge has work besides handing on its leaf. Preserve
            // call actions; consume both checked transfers without a branch.
            try t.actions(id, .failed_try);
            try t.actions(id, .acquisition);
            try t.actions(id, .expression_end);
            return .{ .forwarded = v };
        }
        const home = V.address(v);
        const failed = try t.read(.bool_, try V.sumTag(&t.g, types, v.type, home));
        const bad = try t.g.block();
        const good = try t.g.block();
        t.g.end(.{ .branch = .{ .cond = failed, .yes = bad, .no = good } });
        t.g.begin(bad);
        if (forwarded) {
            // The callee has already installed the exact error. Only the
            // success edge lends the payload to the local.
            try t.actions(id, .failed_try);
            try t.finishReturn(v.type, null);
            t.g.begin(good);
            const payload = try V.resultAddress(&t.g, types, v.type, home, false);
            placed.?.* = payload;
            return .{ .payload = .{ .object = .{ .address = payload } } };
        }
        const err = F.layout(types, v.type).result.err;
        const error_value = try V.project(&t.g, types, v, .{ .type = err }, true);
        const trace = if (t.p.trace) try t.errorTraceStep(try t.errorTraceTag(v.type, home), op.loc, if (t.group_error != null) .@"task group" else .@"try") else null;
        if (op.ret) |ret| {
            const dest = t.closure_result orelse t.entry().result;
            std.debug.assert(dest.source == ret);
            const converted = try t.sum(dest, error_value, true, trace);
            try t.actions(id, .failed_try);
            try t.endReturn(converted);
        } else {
            try roots.recordTestError(&t.g, error_value, t.p.display(), site(op.loc), try t.siteValue(op.loc), trace);
            try t.actions(id, .failed_try);
            try t.endReturn(null);
        }
        t.g.begin(good);
        // An exact tagged success arm can carry the fresh call home's
        // independence through `try` to a new binding. It is unavailable
        // on the error edge and needs no conversion on the success edge.
        if (v.repr == .object and v.repr.object.reuse == .call_result and
            std.meta.eql(F.layout(types, v.type).result.ok, result.type) and V.wideTaggedResult(types, result.type))
        {
            return .{ .payload = .{ .object = .{
                .address = try V.resultAddress(&t.g, types, v.type, home, false),
                .reuse = v.repr.object.reuse,
            } } };
        }
        return .{ .payload = (try V.project(&t.g, types, v, result, false)).repr };
    }

    fn binaryExpr(t: *Translate, id: F.OccId, op: C.BinOp, lhs: *C.Expr, rhs: *C.Expr, loc: G.Site) Error!G.Value {
        const types = t.p.module.typeDecls();
        if (op == .@"and" or op == .@"or") {
            const x = try t.operandLane(lhs);
            const more = try t.g.block();
            const short = try t.g.block();
            const done = try t.g.blockWith(&.{.bool_});
            t.g.end(.{ .branch = .{ .cond = x, .yes = if (op == .@"and") more else short, .no = if (op == .@"and") short else more } });
            t.g.begin(short);
            try t.g.jumpWith(done, &.{x});
            t.g.begin(more);
            const y = try t.operandLane(rhs);
            try t.g.jumpWith(done, &.{y});
            t.g.begin(done);
            return t.g.param(done, 0);
        }
        const tag_input = if (t.p.optimise.narrow_result_place and (op == .eq or op == .ne)) input: {
            const row = t.cursor.body.boundaryAt(id, 0) orelse break :input null;
            break :input if (row.role == .null_test) row.input else null;
        } else null;
        // The right operand may change or free the left operand's place
        // (`V.atTurn`). A null test's other operand is only a literal.
        var left_literal: ?[]const u8 = null;
        var right_literal: ?[]const u8 = null;
        const string_eq = t.bounds and (op == .eq or op == .ne) and
            t.cursor.value(@fromBackingInt(t.cursor.next)).type.source == .string;
        const left_input = try t.operandAtTurn(lhs, true, tag_input, if (string_eq) &.{ .short_string = &left_literal } else null);
        const right_input = try t.operandAtTurn(rhs, false, tag_input, if (string_eq) &.{ .short_string = &right_literal } else null);
        const x = left_input.value;
        const y = right_input.value;
        if (x.type.source.isOptional()) {
            const left = try V.present(&t.g, types, x);
            const right = try V.present(&t.g, types, y);
            const cmp: G.Comparison = if (op == .eq) .eq else .ne;
            const presence = try t.g.emit(.bool_, .{ .compare = .{ .op = cmp, .operands = .{ left, right } } });
            if (x.repr == .absent or y.repr == .absent) return presence;
            if (t.cursor.body.boundaryAt(id, 0)) |row| if (row.role == .null_test) return presence;
            const right_present = try t.g.block();
            const compare = try t.g.block();
            // Either side absent: the presence comparison is the result.
            const absent = try t.g.block();
            const done = try t.g.blockWith(&.{.bool_});
            t.g.end(.{ .branch = .{ .cond = left, .yes = right_present, .no = absent } });
            t.g.begin(right_present);
            t.g.end(.{ .branch = .{ .cond = right, .yes = compare, .no = absent } });
            t.g.begin(absent);
            try t.g.jumpWith(done, &.{presence});
            t.g.begin(compare);
            const recipe = t.p.keyOp(.equal, F.layout(types, x.type).optional.payload.source);
            const a = try recipe.activeInput(&t.g, types, left_input);
            const b = try recipe.activeInput(&t.g, types, right_input);
            const equal = try t.equalValues(recipe, a, b, op == .eq, loc);
            try t.g.jumpWith(done, &.{equal});
            t.g.begin(done);
            return t.g.param(done, 0);
        }
        if (op == .eq or op == .ne) {
            // Keep operand evaluation and its checked actions in order. The
            // release pipeline removes the now-unused literal descriptor.
            if (right_literal) |bytes| return t.equalStringLiteral(x, bytes, op == .eq);
            if (left_literal) |bytes| return t.equalStringLiteral(y, bytes, op == .eq);
            return t.equalValues(t.p.keyOp(.equal, x.type.source), left_input, right_input, op == .eq, loc);
        }
        if (t.p.stringOrder(op, x.type)) |cmp| {
            const a = try t.runOf(x);
            const b = try t.runOf(y);
            const args = try t.g.a.dupe(G.Value, &.{ a.items, a.count, b.items, b.count });
            const order = try t.g.emit(V.signed32, .{ .runtime_call = .{ .callee = .compare_string, .args = args } });
            const zero = try t.g.emit(V.signed32, .{ .iconst = 0 });
            return t.g.emit(.bool_, .{ .compare = .{ .op = cmp, .operands = .{ order, zero } } });
        }
        if (t.p.writtenOrder(op, x.type)) |order| return t.writtenOrder(order, left_input, right_input, loc);
        return t.binaryLanes(op, .{ x.repr.lane, y.repr.lane }, loc);
    }

    fn equalStringLiteral(t: *Translate, value: V.Value, bytes: []const u8, equal: bool) Error!G.Value {
        const g = &t.g;
        const layout = D.layout(t.p.module.typeDecls(), value.type).?;
        const home = V.address(value);
        const count = try layout.count(g, home);
        const len = try g.emit(G.word, .{ .iconst = bytes.len });
        if (bytes.len == 0) return g.emit(.bool_, .{ .compare = .{ .op = if (equal) .eq else .ne, .operands = .{ count, len } } });
        const same_len = try V.equalLanes(g, count, len);
        const compare = try g.block();
        const hit = try g.block();
        const miss = try g.block();
        const done = try g.blockWith(&.{.bool_});
        g.end(.{ .branch = .{ .cond = same_len, .yes = compare, .no = miss } });
        g.begin(compare);
        const run = try D.LiteralRun.begin(g, try layout.items(g, home), bytes.len);
        try run.branch(g, bytes, hit, miss);
        g.begin(hit);
        try g.jumpWith(done, &.{try g.emit(.bool_, .{ .iconst = @intFromBool(equal) })});
        g.begin(miss);
        try g.jumpWith(done, &.{try g.emit(.bool_, .{ .iconst = @intFromBool(!equal) })});
        g.begin(done);
        return g.param(done, 0);
    }

    fn writtenOrder(t: *Translate, order: plan.Order, left: V.KeyInput, right: V.KeyInput, loc: G.Site) Error!G.Value {
        const sig = requiredFacts(t.p.module.functionAt(order.function).body.facts);
        const args = try t.g.a.alloc(G.Value, 2);
        // Reverse already evaluated inputs, not their evaluation order.
        for (order.inputs([2]V.KeyInput{ left, right }), args, 0..) |input, *arg, i| {
            const formal = sig.binding(sig.formal(@intCast(i))).type;
            arg.* = try V.readArgument(&t.g, t.p.module.typeDecls(), formal, input.value, input.semantic_home);
        }
        const less = try t.g.emit(.bool_, .{ .call = .{ .callee = t.p.index.get(order.function).?, .args = args, .site = loc } });
        if (!order.negate) return less;
        const zero = try t.g.emit(.bool_, .{ .iconst = 0 });
        return t.g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ less, zero } } });
    }

    fn floatConstant(t: *Translate, ty: G.Ty, number: f64) Error!G.Value {
        const bits: u64 = if (ty == .f32) @as(u32, @bitCast(@as(f32, @floatCast(number)))) else @bitCast(number);
        return t.g.emit(ty, .{ .fconst = bits });
    }

    fn numericConvert(t: *Translate, value: G.Value, to: G.Ty, loc: G.Site) Error!G.Value {
        const from = t.g.ty(value);
        if (std.meta.eql(from, to)) return value;
        const at = if (to.needsConversionCheck(from)) try t.g.check(.{ .conversion = .{ .value = value, .to = to } }, loc) else null;
        return t.g.emit(to, .{ .numeric_convert = .{ .value = value, .checked_at = at } });
    }

    fn negate(t: *Translate, value: G.Value, loc: G.Site) Error!G.Value {
        const ty = t.g.ty(value);
        if (ty.isFloat()) return Intrinsic.flipSign(&t.g, value);
        const zero = try t.g.emit(ty, .{ .iconst = 0 });
        return t.binaryLanes(.sub, .{ zero, value }, loc);
    }

    fn binaryLanes(t: *Translate, op: C.BinOp, operands: G.Pair, loc: G.Site) Error!G.Value {
        const cmp: ?G.Comparison = switch (op) {
            .eq => .eq,
            .ne => .ne,
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            else => null,
        };
        if (cmp) |c| return t.g.emit(.bool_, .{ .compare = .{ .op = c, .operands = operands } });
        const code: G.Arithmetic = switch (op) {
            .add, .add_wrap => .add,
            .sub, .sub_wrap => .sub,
            .mul, .mul_wrap => .mul,
            .bit_and => .bit_and,
            .bit_or => .bit_or,
            .bit_xor => .bit_xor,
            .div => .div,
            .rem => .rem,
            .shl => .shl,
            .shr => .shr,
            else => unreachable,
        };
        const ty = t.g.ty(operands[0]);
        if (ty.isFloat() and op == .rem)
            return t.g.emit(ty, .{ .runtime_call = .{ .callee = if (ty == .f32) .rem_f32 else .rem_f64, .args = try t.g.a.dupe(G.Value, &operands) } });
        const at = if (ty.isFloat()) null else switch (op) {
            .div, .rem => try t.g.check(.{ .nonzero = operands[1] }, loc),
            .shl, .shr => try t.g.check(.{ .unsigned_limit = .{ .value = operands[1], .bound = ty.int.bits - 1 } }, loc),
            .add, .sub, .mul => try t.g.check(.{ .fits = .{ .op = code, .operands = operands } }, loc),
            else => null,
        };
        const overflow = if (op == .div and ty == .int and ty.int.signed)
            try t.g.check(.{ .fits = .{ .op = .div, .operands = operands } }, loc)
        else
            null;
        return t.g.emit(ty, .{ .arithmetic = .{ .op = code, .operands = operands, .checked_at = at, .overflow_at = overflow } });
    }
};
