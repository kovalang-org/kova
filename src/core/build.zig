//! Compile exactly the admitted image, using scratch that is reset per body.
const std = @import("std");
const target = @import("../native/machine.zig");
const image = @import("../image/image.zig");
const plan = @import("plan.zig");
const G = @import("graph.zig");
const Receipt = @import("graph_receipt.zig");
const V = @import("values.zig");
const Drop = @import("drop.zig");
const Clone = @import("clone.zig");
const Display = @import("display.zig");
const Walk = @import("walk.zig");
const F = @import("../checked.zig").facts;
const Mir = @import("../mir/mir.zig");
const FragmentCache = @import("fragment_cache.zig").Cache;
const Constant = @import("constant.zig");
const Scratch = @import("../scratch_arena.zig");
const NativeBody = @import("native_body.zig");
const BackendFixture = @import("backend_fixture.zig");
const translate = @import("translate.zig");
const Task = @import("task_record.zig");
const task_emit = @import("task_emit.zig");
const roots = @import("roots.zig");
const Text = @import("text.zig");
const A = std.mem.Allocator;

const Bindings = @import("bindings.zig");
const Opt = @import("opt/pipeline.zig");
const OptPolicy = @import("opt_policy.zig");
const Transport = @import("transport.zig");
const Inline = @import("opt/inline.zig");
const LeadingGuard = @import("opt/leading_guard.zig");
const CallAccess = @import("opt/access.zig");
const Specialise = @import("opt/specialise.zig");
const Variant = @import("opt/variant.zig");
const Unroll = @import("opt/unroll.zig");
const Ix = @import("index.zig");
const Inbound = @import("c_entry.zig");
const body_scratch_limit = 1024 * 1024;

/// The image's fragments, or the first body whose frame is past the target's
/// displacements: a limit found only once its slots are laid out; or, on a target whose
/// back end is partial, the first body it can't build, with what in it.
pub const Built = union(enum) {
    fragments: []const image.Fragment,
    gap: plan.Gap,
    frame_limit: image.Name,
    unsupported: struct { name: image.Name, what: []const u8 },
};

pub fn fragments(a: A, p: *const plan.Plan, machine: target.Machine, tests: *?@import("fragment_cache.zig").TestBatch, replay: anytype) !Built {
    // A system link is beside the host's C library, or for another Linux the bundle's musl;
    // an image beside GNU's C library is loaded in memory and a musl one written, while one
    // beside macOS's `libSystem` is either.
    std.debug.assert(p.gaps.items.len == 0 and (p.system_link or switch (machine.libc) {
        .gnu => p.hosted(),
        .musl => !p.hosted(),
        .system => true,
    }));
    var sink: Native = .{ .a = a, .planned = .{ .a = a }, .pointer_fixup = machine.pointerFixup(), .target = machine.target, .constants = .{ .a = a, .pointer = machine.pointerFixup() } };
    defer sink.rows.deinit();
    if (@import("../seam_wire.zig").active) |recording| sink.fixture = BackendFixture.start(recording, machine);
    if (p.stdPack()) |pack| sink.std_link = .{ .pack = pack };
    sink.cache = try FragmentCache.open(a, p);
    bodies(a, p, &sink, replay) catch |err| switch (err) {
        error.DeferredGap => return .{ .gap = sink.deferred_gap.? },
        error.FrameLimit => return .{ .frame_limit = sink.frame_limit.? },
        error.Unsupported => return .{ .unsupported = .{ .name = sink.unsupported.?, .what = sink.gap.what } },
        else => |e| return e,
    };
    if (sink.cache) |*cache| {
        if (p.hostedTests() and !cache.state.check.only and !cache.db.verify) {
            tests.* = .{ .cache = cache.*, .pool = sink.constants };
        } else try cache.publish(sink.out.items, &sink.constants, null);
    }
    const start = sink.out.items.len;
    try sink.constants.fragments(&sink.out);
    if (sink.std_link) |*lib| try lib.finish(a, &sink.out, sink.out.items[start..]);
    if (sink.fixture) |fixture| fixture.fragments(sink.out.items, p.sanitizer);
    return .{ .fragments = sink.out.items };
}

/// The verifier and graph construction are shared; a consumer sees each body
/// before its scratch expires. Calls the sink serially. Graphs and witness slots are borrowed only until
/// their sink call returns; the next body may reuse their storage.
pub fn bodies(a: A, p: *const plan.Plan, sink: anytype, replay: anytype) !void {
    try @import("../driver/fragment_hashes.zig").prepareRecipes(p);
    const jobs = p.entries.items;
    const walk_base = p.displayBase() + p.display_entries.items.len;
    const base = walk_base + p.walkCount();
    const specialise = p.release and p.optimise.passes.contains(.specialise);
    const capacity = base + if (specialise) @as(usize, Specialise.Copies.image_cap) else 0;
    const names = try a.alloc(image.Name, capacity);
    const shapes = try a.alloc(G.Shape, capacity);
    const imports = try a.alloc(image.Name, p.imports.items.len);
    const import_shapes = try a.alloc(G.Shape, p.imports.items.len);
    const callbacks = try a.alloc(image.Name, p.callbacks.items.len);
    // A test image's table of roots is a witness after the plan's.
    const witnesses = try a.alloc(image.Name, p.witness_tables.items.len + @intFromBool(p.testImage()));
    const closures = try a.alloc(image.Name, p.closures.items.len);
    const outlines = try a.alloc(image.Name, p.passes.items.len + 4 * p.tasks.items.len);
    for (names[0..jobs.len], shapes[0..jobs.len], jobs) |*n, *s, j| {
        n.* = j.name;
        s.* = j.shape.?;
    }
    if (p.cleanupCount() != 0) {
        names[jobs.len..][0..2].* = .{ Drop.runner_name, Drop.push_name };
        shapes[jobs.len..][0..2].* = .{ Drop.runner_shape, Drop.push_shape };
        for (p.cleanup.steps.items, jobs.len + 2..) |step, i| {
            names[i] = step.name;
            shapes[i] = Drop.step_shape;
        }
    }
    for (names[p.keyBase()..p.cloneBase()], shapes[p.keyBase()..p.cloneBase()], p.key_recipes.items) |*n, *s, recipe| {
        n.* = recipe.name;
        s.* = recipe.body.?.shape();
    }
    for (names[p.cloneBase()..p.displayBase()], shapes[p.cloneBase()..p.displayBase()], p.clone_recipes.items) |*n, *s, recipe| {
        n.* = recipe.name;
        s.* = Clone.shape;
    }
    for (names[p.displayBase()..walk_base], shapes[p.displayBase()..walk_base], p.display_entries.items) |*n, *s, entry| {
        n.* = entry.name;
        s.* = Display.shape;
    }
    for (std.enums.values(Walk.Kind)) |kind| if (p.walks(kind)) {
        const at = @backingInt(p.walkEntry(kind));
        names[at] = Walk.name(kind);
        shapes[at] = try Walk.runnerShape(a, walkShape(kind));
    };
    for (p.visits.items, p.visitBase()..) |visit, i| {
        names[i] = visit.name;
        shapes[i] = Walk.visitShape(visit.operation);
    }
    for (imports, import_shapes, p.imports.items) |*n, *s, imp| {
        n.* = imp.name;
        s.* = imp.shape;
    }
    for (callbacks, p.callbacks.items) |*n, cb| n.* = cb.name;
    for (outlines[0..p.passes.items.len], p.passes.items) |*n, pass| n.* = pass.name;
    for (p.tasks.items, 0..) |record, i| outlines[@backingInt(p.taskOutline(i, .run))..][0..4].* = record.names;
    for (closures, p.closures.items) |*n, closure| n.* = closure.name;
    for (witnesses[0..p.witness_tables.items.len], p.witness_tables.items) |*n, witness| n.* = witness.name;
    if (p.testImage()) witnesses[p.witness_tables.items.len] = plan.tests_table_name;
    var optimiser: Opt.Driver = .{ .config = p.optimise };
    if (p.optimise.dev_operators) optimiser.config.passes = .initMany(&.{ .@"inline", .@"promote-after-inline", .@"simplify-after-promote" });
    var operators: Inline.Operators = .empty;
    var operator_store: Variant.Store = .{};
    defer operator_store.deinit();
    var work: Opt.Work = .{};
    defer work.deinit();
    defer if (p.optimise.report) {
        var buf: [256]u8 = undefined;
        const stderr = std.debug.lockStderr(&buf);
        defer std.debug.unlockStderr();
        optimiser.write(&stderr.file_writer.interface) catch {};
    };
    // Transported entries' bodies and calls take their physical shapes.
    const logical = if (p.optimise.transport) logical: {
        const copy = try a.dupe(G.Shape, shapes[0..base]);
        for (shapes[0..jobs.len]) |*s| if (s.transport) |t| {
            s.* = try t.physical(a, s.*);
        };
        break :logical copy;
    } else &.{};
    var bindings: Bindings.Set = .{ .logical = logical, .private = names[0..base], .imports = imports, .callbacks = callbacks, .witnesses = witnesses, .outlines = outlines, .closures = closures, .shapes = shapes[0..base], .import_shapes = import_shapes, .pic = p.system_link, .hosted = p.hosted() };
    const ctx: Compile = .{ .p = p, .optimiser = if (optimiser.config.on()) &optimiser else null, .work = &work, .bindings = &bindings, .operators = &operators };
    if (Receipt.lane) |l| l.bindings(bindings, p.module.typeDecls());
    const ordered = if (p.release and (specialise or p.optimise.passes.contains(.@"inline"))) try Demand(@TypeOf(sink)).init(a, ctx, sink, names, shapes) else null;
    defer if (ordered) |d| d.deinit();
    var scratch: Scratch = .{};
    var rows: G.Graph.Rows = .{};
    defer rows.deinit();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    if (p.tests) {
        for (p.roots, 0..) |root, i| {
            scratch.reset(body_scratch_limit);
            const entry = p.index.get(root).?;
            const f = p.module.functionAt(root).*;
            const loc = if (f.loc) |at| G.Site{ .file = at.file, .line = at.line, .col = at.col } else G.Site{ .file = f.file, .line = 1, .col = 1 };
            const input = p.test_input[i];
            const params: []const G.Ty = switch (input) {
                .simulated => &.{ .ptr, .ptr },
                .none, .real => &.{},
            };
            var g = try G.Graph.init(tmp, .{ .params = params, .result = null, .foreign = true });
            g.sanitize = p.sanitizer;
            g.checks = p.checks;
            // A development trace ends at the test's own frame.
            if (p.trace) g.trace = .stop;
            const args = switch (input) {
                .none => &.{},
                .real => |ty| try tmp.dupe(G.Value, &.{try roots.realIo(&g, p.module.typeDecls(), ty)}),
                .simulated => |world| try tmp.dupe(G.Value, &.{try world.bind(&g, @fromBackingInt(0), @fromBackingInt(1))}),
            };
            try g.effect(.{ .call = .{ .callee = entry, .args = args, .site = loc } });
            g.end(.{ .ret = null });
            const name = if (p.hostedTests()) plan.testName(p, i) else try @import("../image/symbols.zig").writtenTest(a, i);
            if (Receipt.lane) |l| l.derived(name, jobs[@backingInt(entry)].name, "test-entry");
            try ctx.body(sink, &g, name, if (p.hostedTests()) .test_entry else .link_visible);
        }
        if (p.testImage()) {
            // One image serves every root; its `main` selects one by index.
            const slots = try a.alloc(?image.Name, 2 * p.roots.len);
            for (p.test_input, 0..) |input, i| {
                const name = try @import("../image/symbols.zig").writtenTest(a, i);
                slots[2 * i ..][0..2].* = if (input == .simulated) .{ null, name } else .{ name, null };
            }
            try sink.witness(p, plan.tests_table_name, slots);
            scratch.reset(body_scratch_limit);
            const g = try Compile.testsMain(tmp, @fromBackingInt(@intCast(p.witness_tables.items.len)), p.roots.len, p.startCheckedHeap());
            try ctx.body(sink, &g, plan.startup_name, .link_visible);
        }
    } else if (!p.library and !p.building_pack) {
        const shape = jobs[0].shape.?;
        const seeded = p.pack_seed or if (p.module.hashing) |h| p.index.contains(h.seed) or p.index.contains(h.bytes) else false;
        if (p.hosted_program) {
            // The hosted helper starts the runtime and owns the argv words; the
            // adapter is the image's first fragment, its entry.
            const g = try ctx.startup(tmp, shape, null);
            try ctx.body(sink, &g, plan.entry_name, .link_visible);
        } else {
            // C's `main`, which the C library's start-up calls with the process's
            // arguments and whose `int` it passes to `exit`.
            const g = try ctx.startup(tmp, shape, .{
                .seed_hash = seeded,
                .checked_heap = p.startCheckedHeap(),
                .status_hook = p.system_link or p.startCheckedHeap(),
            });
            try ctx.body(sink, &g, plan.startup_name, .link_visible);
        }
    }
    // Emit operator bodies once. Keep only small, verified leaves for later
    // callers; other development bodies still reuse a single body arena.
    for (p.operators.items) |entry| {
        const job = jobs[@backingInt(entry)];
        scratch.reset(body_scratch_limit);
        const g = try translate.body(tmp, &rows, p, job);
        defer rows.recycle(&g);
        const checker: Compile.Checker = .{ .c = ctx, .name = job.name };
        const ix = try checker.verify(&g, null);
        checker.preOpt(&ix);
        const kept = try operator_store.keepOperator(&ix);
        if (Receipt.lane) |l| l.keptVariant(job.name, "operator", kept, .{ operator_store.units, operator_store.bytes });
        if (kept) |variant| try operators.put(a, entry, variant);
        if (!try reuse(sink, job.name)) try sink.body(&g, job.name, .private, bindings, p);
    }
    for (p.exports.items) |ex| {
        if (try reuse(sink, ex.name)) continue;
        scratch.reset(body_scratch_limit);
        const g = try adapter(tmp, p, ex.function, ex.entry.?.shape, ex.entry.?.recipe);
        try ctx.body(sink, &g, ex.name, .exported);
    }
    for (p.callbacks.items) |cb| {
        if (try reuse(sink, cb.name)) continue;
        scratch.reset(body_scratch_limit);
        const g = switch (cb.target) {
            .kova => |kova| try adapter(tmp, p, kova.function, cb.proto, kova.recipe.?),
            .forward => |imp| try forwarder(tmp, imp, cb.proto),
        };
        try ctx.body(sink, &g, cb.name, .private);
    }
    for (p.closures.items, 0..) |closure, i| {
        if (try reuse(sink, closure.name)) continue;
        const id: G.Closure = @fromBackingInt(@intCast(i));
        if (ordered) |d| {
            _ = try d.build(.{ .closure = id });
        } else {
            scratch.reset(body_scratch_limit);
            const g = try translate.closure(tmp, &rows, p, id, closure);
            defer rows.recycle(&g);
            try ctx.body(sink, &g, closure.name, .private);
        }
    }
    for (p.passes.items, 0..) |pass, i| {
        if (try reuse(sink, pass.name)) continue;
        if (ordered) |d| {
            _ = try d.build(.{ .outline = @fromBackingInt(@intCast(i)) });
        } else {
            scratch.reset(body_scratch_limit);
            const g = try translate.outline(tmp, &rows, p, pass);
            defer rows.recycle(&g);
            try ctx.body(sink, &g, pass.name, .private);
        }
    }
    for (p.tasks.items) |record| for (std.enums.values(Task.Callback)) |role| {
        if (!record.hasCallback(role, p.module.typeDecls())) continue;
        if (try reuse(sink, record.names[@backingInt(role)])) continue;
        scratch.reset(body_scratch_limit);
        const observation = try p.watch(.{ .function = record.parent }, "task");
        defer if (observation) |watcher| watcher.end();
        const g = try task_emit.emit(tmp, p, record, role);
        try ctx.body(sink, &g, record.names[@backingInt(role)], .private);
    };
    // A recursive recipe's entry starts its operation's walk.
    for (p.key_recipes.items, 0..) |recipe, i| {
        if (try reuse(sink, recipe.name)) continue;
        scratch.reset(body_scratch_limit);
        const observation = try @import("../driver/fragment_hashes.zig").watchRecipe(recipe.name);
        defer if (observation) |watcher| watcher.end();
        const body = recipe.body.?;
        var g = if (p.key_book.recursive(@intCast(i)))
            try Walk.stub(tmp, body.shape(), p.walkEntry(body.operation.walk()), p.key_book.entry(p.visitBase(), @intCast(i)), p.sanitizer)
        else
            try body.emit(tmp, p.module.typeDecls(), p.keyBase(), p.trace);
        g.sanitize = p.sanitizer;
        g.checks = p.checks;
        try ctx.body(sink, &g, recipe.name, .private);
    }
    for (p.clone_recipes.items, 0..) |recipe, i| {
        if (try reuse(sink, recipe.name)) continue;
        scratch.reset(body_scratch_limit);
        const observation = try @import("../driver/fragment_hashes.zig").watchRecipe(recipe.name);
        defer if (observation) |watcher| watcher.end();
        var g = if (p.clone_book.recursive(@intCast(i)))
            try Walk.stub(tmp, Clone.shape, p.walkEntry(.clone), p.clone_book.entry(p.visitBase(), @intCast(i)), p.sanitizer)
        else
            try recipe.body.?.emit(tmp, p.module.typeDecls(), p.cloneBase(), p.trace);
        g.sanitize = p.sanitizer;
        g.checks = p.checks;
        try ctx.body(sink, &g, recipe.name, .private);
    }
    for (p.display_entries.items, 0..) |entry, i| {
        if (try reuse(sink, entry.name)) continue;
        scratch.reset(body_scratch_limit);
        const observation = try @import("../driver/fragment_hashes.zig").watchRecipe(entry.name);
        defer if (observation) |watcher| watcher.end();
        const g = if (p.display_book.recursive(@intCast(i)))
            try Walk.stub(tmp, Display.shape, p.walkEntry(.display), p.display_book.entry(p.visitBase(), @intCast(i)), p.sanitizer)
        else
            try p.display().emit(tmp, entry.key, entry.step.?, p.sanitizer);
        try ctx.body(sink, &g, entry.name, .private);
    }
    for (std.enums.values(Walk.Kind)) |kind| if (p.walks(kind)) {
        scratch.reset(body_scratch_limit);
        if (try reuse(sink, Walk.name(kind))) continue;
        const g = try Walk.runnerGraph(tmp, kind, walkShape(kind), p.sanitizer);
        try ctx.body(sink, &g, Walk.name(kind), .private);
    };
    for (p.visits.items) |visit| {
        if (try reuse(sink, visit.name)) continue;
        scratch.reset(body_scratch_limit);
        const observation = try @import("../driver/fragment_hashes.zig").watchRecipe(visit.name);
        defer if (observation) |watcher| watcher.end();
        var g = try G.Graph.init(tmp, Walk.visitShape(visit.operation));
        g.sanitize = p.sanitizer;
        g.checks = p.checks;
        var v = try Walk.Visit.begin(&g, p.visitBase(), p.walkBook(visit.operation), visit.id, p.trace);
        switch (visit.operation) {
            .display => {
                const entry = p.display_entries.items[visit.id];
                try p.display().emitVisit(&v, entry.key, entry.step.?);
            },
            .equal, .hash => try p.key_recipes.items[visit.id].body.?.visit(&v, p.module.typeDecls(), p.keyBase(), p.trace),
            .clone => try p.clone_recipes.items[visit.id].body.?.visit(&v, p.module.typeDecls(), p.cloneBase(), p.trace),
        }
        try v.end();
        try ctx.body(sink, &g, visit.name, .private);
    }
    for (p.witness_tables.items) |witness| {
        // A packed table pulls in every method adapter by relocation.
        if (@TypeOf(sink) == *Native) if (sink.std_link) |*lib| if (try lib.request(a, witness.name)) continue;
        scratch.reset(body_scratch_limit);
        const observation = try @import("../driver/fragment_hashes.zig").watchRecipe(witness.name);
        defer if (observation) |watcher| watcher.end();
        const slots = try tmp.alloc(?image.Name, witness.methods.len + witness.bases.len + witness.display.len);
        for (slots[0..witness.methods.len], witness.methods) |*n, method| n.* = if (method) |m| m.name else null;
        for (slots[witness.methods.len..][0..witness.bases.len], witness.bases) |*n, witness_base| n.* = witnesses[@backingInt(p.witness_index.get(witness_base).?)];
        for (slots[witness.methods.len + witness.bases.len ..], witness.display) |*n, i| n.* = names[p.displayBase() + i];
        if (Receipt.lane) |l| l.witness(witness.name, slots);
        if (!try reuse(sink, witness.name)) try sink.witness(p, witness.name, slots);
        for (witness.methods) |method| if (method) |m| {
            if (try reuse(sink, m.name)) continue;
            scratch.reset(body_scratch_limit);
            const g = try @import("witness.zig").method(tmp, p.module.typeDecls(), m, p.sanitizer);
            try ctx.body(sink, &g, m.name, .private);
        };
    }
    var workspace = replay;
    defer if (@TypeOf(sink) == *Native) workspace.deinit();
    // Release builds a body's callees before it, so a deep call chain
    // doesn't reach the build stack's cap and keep its calls there.
    const order: []const u32 = if (ordered != null) try calleesFirst(a, p) else &.{};
    for (0..jobs.len) |k| {
        const i = if (ordered != null) order[k] else k;
        const job = jobs[i];
        if (job.dev_operator) continue;
        if (try reuse(sink, job.name)) continue;
        if (ordered) |d| {
            _ = try d.build(.{ .entry = @fromBackingInt(@intCast(i)) });
        } else {
            scratch.reset(body_scratch_limit);
            const g = if (job.summary) |summary| deferred: {
                if (@TypeOf(sink) != *Native) unreachable;
                const observation = try p.watch(.{ .function = job.function }, "materialize");
                defer if (observation) |watcher| watcher.end();
                const source = try workspace.materialize(tmp, summary.id, summary.calls);
                var view = p.*;
                view.a = tmp;
                if (try plan.validate(&view, job, source)) |gap| {
                    sink.deferred_gap = gap;
                    return error.DeferredGap;
                }
                break :deferred try translate.declaration(tmp, &rows, &view, job, source);
            } else try translate.body(tmp, &rows, p, job);
            defer rows.recycle(&g);
            try ctx.body(sink, &g, job.name, .private);
        }
    }
    if (ordered) |d| try d.finishCopies();
    const cleanups = names[jobs.len..p.keyBase()];
    if (@TypeOf(sink) == *Native) {
        try sink.emitHeld(ctx, &scratch, cleanups);
    } else {
        // The LLVM oracle has no fragment fixups to follow.
        for (cleanups, 0..) |name, i| {
            scratch.reset(body_scratch_limit);
            try ctx.cleanup(sink, tmp, name, i);
        }
    }
}

/// Every entry, each after the entries its body calls (but along a cycle):
/// the postorder of a depth-first walk of the plan's call edges from each
/// entry in turn, with the bodies called from one site moved to the end.
fn calleesFirst(a: A, p: *const plan.Plan) A.Error![]const u32 {
    const count = p.entries.items.len;
    const starts = try a.alloc(u32, count + 1);
    @memset(starts, 0);
    for (p.call_edges.items) |e| starts[e[0] + 1] += 1;
    for (1..count + 1) |i| starts[i] += starts[i - 1];
    const targets = try a.alloc(u32, p.call_edges.items.len);
    const fill = try a.dupe(u32, starts[0..count]);
    for (p.call_edges.items) |e| {
        targets[fill[e[0]]] = e[1];
        fill[e[0]] += 1;
    }
    const order = try a.alloc(u32, count);
    var done: usize = 0;
    // A body called from one site comes after everything else: its caller
    // builds it on demand, knowing whether it will splice it.
    var last = count;
    const seen = try a.alloc(bool, count);
    @memset(seen, false);
    // Each frame is an entry and the next of its edges to follow.
    var stack: std.ArrayList([2]u32) = .empty;
    for (0..count) |root| {
        if (seen[root]) continue;
        seen[root] = true;
        try stack.append(a, .{ @intCast(root), starts[root] });
        while (stack.items.len != 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top[1] == starts[top[0] + 1]) {
                if (p.optimise.called_once and once(p.entries.items[top[0]])) {
                    last -= 1;
                    order[last] = top[0];
                } else {
                    order[done] = top[0];
                    done += 1;
                }
                stack.items.len -= 1;
                continue;
            }
            const next = targets[top[1]];
            top[1] += 1;
            if (seen[next]) continue;
            seen[next] = true;
            try stack.append(a, .{ next, starts[next] });
        }
    }
    return order;
}

/// The program calls the entry from one site and reaches it no other way.
fn once(entry: plan.Entry) bool {
    return entry.calls == 1 and !entry.referenced;
}

fn walkShape(kind: Walk.Kind) G.Shape {
    return switch (kind) {
        .display => Display.shape,
        .equal => V.KeyBody.equal_shape,
        .hash => V.KeyBody.hash_shape,
        .clone => Clone.shape,
    };
}

fn exportSite(p: *const plan.Plan, f: u32) G.Site {
    const loc = p.module.functionAt(f).exported.?.at;
    return .{ .file = loc.file, .line = loc.line, .col = loc.col };
}

const Compile = struct {
    p: *const plan.Plan,
    optimiser: ?*Opt.Driver,
    work: *Opt.Work,
    bindings: *Bindings.Set,
    operators: *const Inline.Operators,

    /// C's `main(int argc, char **argv)` of a written or system-linked program: it starts
    /// the runtime, then runs the adapter's body and gives C the exit status.
    const Process = struct {
        /// The program can hash: start-up reads the seed.
        seed_hash: bool,
        /// The written checking heap starts before anything allocates.
        checked_heap: bool,
        /// The runtime checks the heap at the end (`kova_native_status`): the checking heap,
        /// or a system link, whose runtime may be built with it.
        status_hook: bool,
    };

    /// The adapter from C to the Kova `main`: a body the hosted helper calls with the
    /// program's arguments as a borrowed slice, or, with `process`, the program's C `main`.
    fn startup(c: Compile, a: A, shape: G.Shape, process: ?Process) !G.Graph {
        const p = c.p;
        const types = p.module.typeDecls();
        const entry = p.entries.items[0];
        const result: ?G.Ty = if (p.root_error) G.status else shape.result;
        const params: []const G.Ty = if (process != null) &.{ V.signed32, .ptr } else &.{ .ptr, G.word };
        const words: usize = if (process != null or p.root_args != null) 2 else 0;
        var g = try G.Graph.init(a, .{ .params = params[0..words], .result = if (process != null) V.signed32 else result, .foreign = true });
        // A development trace ends at `main`'s frame.
        if (p.trace) g.trace = .stop;
        var items: ?G.Value = null;
        var count: G.Value = undefined;
        if (process) |start| {
            try Text.call(&g, if (start.checked_heap) .start_checked else .start, &.{});
            if (start.seed_hash) try Text.call(&g, .start_hash, &.{});
            if (p.root_args != null) {
                const argc: G.Value = @fromBackingInt(0);
                // The array of the strings' descriptors, which borrow C's; C's `argc` is never negative.
                items = try g.emit(.ptr, .{ .runtime_call = .{ .callee = .native_argv, .args = try a.dupe(G.Value, &.{ argc, @fromBackingInt(1) }) } });
                count = try g.emit(G.word, .{ .convert = argc });
            }
        } else if (p.root_args != null) {
            items = @fromBackingInt(0);
            count = @fromBackingInt(1);
        }
        // C's `main` sends every return of the adapter's body to one exit block, after
        // the others: it frees the descriptors and gives C an `int`.
        var exit: Exit = .{ .process = process != null, .result = result };
        var args: std.ArrayList(G.Value) = .empty;
        const site: G.Site = .{ .file = "main", .line = 0, .col = 0 };
        if (entry.result_home) try args.append(a, try V.reserve(&g, V.layout(types, entry.result).?));
        if (p.root_args) |ty| try args.append(a, try roots.argv(&g, types, ty, items.?, count));
        if (p.root_io) |ty| try args.append(a, try roots.realIo(&g, types, ty));
        const call: G.Op = .{ .call = .{ .callee = @fromBackingInt(0), .args = args.items, .site = site } };
        if (shape.result) |lane| {
            try exit.ret(&g, try g.emit(lane, call));
        } else {
            try g.effect(call);
            if (p.root_error) {
                const value = args.items[0];
                const failed = try V.read(&g, .bool_, try V.sumTag(&g, types, entry.result, value));
                const good = try g.block();
                const bad = try g.block();
                g.end(.{ .branch = .{ .cond = failed, .yes = bad, .no = good } });
                g.begin(good);
                const sum = F.layout(types, entry.result).result;
                try exit.ret(&g, if (sum.ok.source == .void) try g.emit(G.status, .{ .iconst = 0 }) else try V.read(&g, G.status, value));
                g.begin(bad);
                const err = try V.project(&g, types, .{ .type = entry.result, .repr = .{ .object = .{ .address = value } } }, .{ .type = sum.err }, true);
                if (p.trace) {
                    const tag = try V.read(&g, V.enum_tag, try V.sumTag(&g, types, entry.result, value));
                    try Text.call(&g, .error_trace_capture, &.{tag});
                }
                const buffer = try Text.buffer(&g);
                try p.display().render(&g, buffer, err, false, site);
                try Text.append(&g, buffer, "\n");
                // The diagnostic writer takes the buffer and bounds its wait
                // on nonblocking stderr before we finish dropping the error.
                try Text.call(&g, if (p.trace) .error_trace_stderr else .text_stderr, &.{buffer});
                try p.drop(&g, sum.err, value);
                try exit.ret(&g, try g.emit(G.status, .{ .iconst = 1 }));
            } else try exit.ret(&g, null);
        }
        const proc = process orelse return g;
        g.begin(exit.block.?);
        // The strings stay C's; the descriptor array is the adapter's.
        if (items) |array| try Text.call(&g, .free, &.{array});
        // A void `main` exits with 0; a `u8` status is zero-extended.
        var status = if (result != null) try g.emit(V.signed32, .{ .convert = g.param(exit.block.?, 0) }) else try g.emit(V.signed32, .{ .iconst = 0 });
        if (proc.status_hook) status = try g.emit(V.signed32, .{ .runtime_call = .{ .callee = .native_status, .args = try a.dupe(G.Value, &.{status}) } });
        g.end(.{ .ret = status });
        return g;
    }

    const Exit = struct {
        process: bool,
        result: ?G.Ty,
        block: ?G.Block = null,

        fn ret(e: *Exit, g: *G.Graph, value: ?G.Value) !void {
            if (!e.process) return g.end(.{ .ret = value });
            if (e.block == null) e.block = try g.blockWith(if (e.result) |ty| &.{ty} else &.{});
            try g.jumpWith(e.block.?, if (value) |v| &.{v} else &.{});
        }
    };

    /// C's `main` of a test image: `argv[1]` selects the root of the table at `table`.
    fn testsMain(a: A, table: G.Witness, count: usize, checked_heap: bool) !G.Graph {
        var g = try G.Graph.init(a, .{ .params = &.{ V.signed32, .ptr }, .result = V.signed32, .foreign = true });
        const args = try a.dupe(G.Value, &.{
            @fromBackingInt(0),
            @fromBackingInt(1),
            try g.emit(.ptr, .{ .witness_addr = table }),
            try g.emit(G.word, .{ .iconst = count }),
            try g.emit(.bool_, .{ .iconst = @intFromBool(checked_heap) }),
        });
        g.end(.{ .ret = try g.emit(V.signed32, .{ .runtime_call = .{ .callee = .native_tests, .args = args } }) });
        return g;
    }

    fn cleanup(c: Compile, sink: anytype, a: A, name: image.Name, i: usize) !void {
        const p = c.p;
        if (try reuse(sink, name)) return;
        const observation = if (i >= 2) try @import("../driver/fragment_hashes.zig").watchRecipe(name) else null;
        defer if (observation) |watcher| watcher.end();
        const g = switch (i) {
            0 => try Drop.runnerGraph(a, p.sanitizer),
            1 => try Drop.pushGraph(a, p.sanitizer),
            else => try Drop.stepGraph(a, &p.cleanup, i - 2, p.module.typeDecls(), &p.index, p.cleanupEntry(0), p.sanitizer, p.trace),
        };
        try c.body(sink, &g, name, .private);
    }

    fn body(c: Compile, sink: anytype, g: *const G.Graph, name: image.Name, visibility: Bindings.Visibility) !void {
        // Every build verifies the frozen body
        // and, when a pass edited it, the optimised one; only the action
        // audit, allocation check and trace-line rule stay Debug/-Dverify-lowered.
        const checker: Checker = .{ .c = c, .name = name };
        const ix = try checker.transported(g);
        checker.preOpt(&ix);
        const out = if (c.optimiser) |o| out: {
            if (!o.config.dev_operators) break :out (try o.run(c.work, ix, checker, {})).g;
            if (c.p.operators.items.len == 0) {
                checker.skips(o.config, ix.g);
                break :out g;
            }
            if (try @import("../driver/fragment_hashes.zig").noteOperators(c.p, name, g) and try reuse(sink, name)) return;
            if (!Inline.hasOperatorCandidate(g, c.operators)) {
                checker.skips(o.config, ix.g);
                break :out g;
            }
            break :out (try o.run(c.work, ix, checker, c.operators)).g;
        } else ix.g;
        try sink.body(out, name, visibility, c.bindings.*, c.p);
    }

    const Checker = struct {
        c: Compile,
        name: image.Name,

        pub inline fn observe(k: Checker, stage: []const u8, status: []const u8, g: *const G.Graph) void {
            if (Receipt.lane) |l| l.observe(k.name, stage, status, g, k.c.p.module.typeDecls());
        }

        inline fn preOpt(k: Checker, ix: *const @import("index.zig").Index) void {
            if (Receipt.lane) |l| l.preOpt(k.name, ix, k.c.p.module.typeDecls(), k.c.bindings);
        }

        pub inline fn skips(k: Checker, config: OptPolicy.Config, g: *const G.Graph) void {
            if (Receipt.lane) |l| {
                var passes = config.passes.iterator();
                while (passes.next()) |pass| l.observe(k.name, @tagName(pass), "skipped", g, k.c.p.module.typeDecls());
            }
        }

        pub fn verify(k: Checker, g: *const G.Graph, pass: ?[]const u8) !@import("index.zig").Index {
            return k.verifyWith(g, pass, k.c.bindings.shapes);
        }

        /// Verify a translated body, then give its transported form, verified,
        /// whose index every later step takes (`transport.zig`).
        fn transported(k: Checker, g: *const G.Graph) !@import("index.zig").Index {
            const b = k.c.bindings;
            if (b.logical.len == 0) return k.verify(g, null);
            // A checked compiler verifies the translation itself first; the
            // transported graph holds every row of it, verified as its own.
            const translated: ?@import("index.zig").Index = if (Opt.verify_each) try k.verifyWith(g, null, b.logical) else null;
            // In the translation's arena, which outlives the body's passes.
            const out = try g.a.create(G.Graph);
            out.* = (try Transport.rewrite(g.a, g, b.logical)) orelse return translated orelse k.verify(g, null);
            if (comptime @import("build_options").graph_kernel) {
                const recorder = @import("opt/kernel_trace.zig");
                if (recorder.active) |t| t.noteTransport(g, b.logical, out);
            }
            // A rebuilt entry keeps no projection identities, as after a pass.
            const transformed = try k.verifyWith(out, if (g.shape.transport != null) "transport" else null, b.shapes);
            k.observe("translated", if (translated != null) "verified" else "unchecked", g);
            k.observe("transport", "verified", out);
            return transformed;
        }

        fn verifyWith(k: Checker, g: *const G.Graph, pass: ?[]const u8, shapes: []const G.Shape) !@import("index.zig").Index {
            const v = @import("verify.zig");
            const b = k.c.bindings;
            v.after_pass = pass;
            defer v.after_pass = null;
            if (Receipt.lane) |l| l.verifying(shapes, pass != null);
            return v.indexed(k.name, g, shapes, b.import_shapes, b.callbacks.len, b.outlines.len, b.closures.len, b.witnesses.len) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidBounds => v.fail("item access outside its bounds witness"),
                error.InvalidEdge => v.fail("jump arguments do not match the target's parameters"),
            };
        }
    };
};

/// Release bodies may suspend at a call while its callee is built and
/// emitted. A level owns all scratch for that activation, not its variant.
fn Demand(comptime Sink: type) type {
    return struct {
        const Self = @This();
        const depth_limit = 32;
        /// `deferred`: unbuilt, and known to call, so past the cap it waits for a shallower caller.
        const State = union(enum) { unbuilt, deferred, building, done: ?*const Variant.Variant };
        const Level = struct {
            translation: Scratch = .{},
            rows: G.Graph.Rows = .{},
            passes: Opt.Work = .{},
        };

        a: A,
        ctx: Compile,
        sink: Sink,
        states: []State,
        names: []image.Name,
        shapes: []G.Shape,
        base: usize,
        eligible: [][]const G.Value,
        accesses: []CallAccess.Access,
        copies: Specialise.Copies = .{},
        depth: usize = 0,
        /// One level past the cap builds only a body that calls no Kova body.
        levels: [depth_limit + 1]Level = @splat(.{}),
        store: Variant.Store,
        repeated: Inline.Repeats,
        /// The next build is for a call that may splice a body called only
        /// there whatever its size (`Resolver.spliceOnce`).
        once: bool = false,

        fn init(a: A, ctx: Compile, sink: Sink, names: []image.Name, shapes: []G.Shape) A.Error!*Self {
            const p = ctx.p;
            const base = ctx.bindings.private.len;
            const extra = names.len - base;
            const d = try a.create(Self);
            const states = try a.alloc(State, p.entries.items.len + p.closures.items.len + p.passes.items.len + extra);
            d.* = .{
                .a = a,
                .ctx = ctx,
                .sink = sink,
                .states = states,
                .names = names,
                .shapes = shapes,
                .base = base,
                .eligible = if (extra == 0) &.{} else try a.alloc([]const G.Value, p.entries.items.len),
                .accesses = if (p.optimise.passes.contains(.@"forward-snapshots") or p.optimise.passes.contains(.@"path-leaves") or p.optimise.passes.contains(.memory)) try a.alloc(CallAccess.Access, p.entries.items.len) else &.{},
                .store = .init(states.len),
                .repeated = .{ .a = a },
            };
            @memset(states, .unbuilt);
            @memset(d.eligible, &.{});
            @memset(d.accesses, .unknown);
            return d;
        }

        fn finishCopies(d: *Self) !void {
            var i: usize = 0;
            while (i < d.copies.len) : (i += 1) _ = try d.build(.{ .entry = d.copyId(i) });
        }

        fn calledOnce(d: *const Self, e: G.Entry) bool {
            const entries = d.ctx.p.entries.items;
            const at = @backingInt(e);
            return at < entries.len and once(entries[at]);
        }

        fn copyId(d: *const Self, i: usize) G.Entry {
            return @fromBackingInt(@intCast(d.base + i));
        }

        fn deinit(d: *Self) void {
            if (d.ctx.p.optimise.report) {
                var buf: [256]u8 = undefined;
                const stderr = std.debug.lockStderr(&buf);
                defer std.debug.unlockStderr();
                if (d.eligible.len != 0) stderr.file_writer.interface.print("opt copies: {d} kept, {d} cap refusals\n", .{ d.copies.len, d.copies.refused }) catch {};
                stderr.file_writer.interface.print("opt variants: {d} kept, {d} / {d} units, {d} small units, {d} called-once units, {d} cap refusals, {d} payload bytes, {d} arena capacity\n", .{ d.store.kept, d.store.units, d.store.limit, d.store.unbudgeted, d.store.once_units, d.store.capped, d.store.bytes, d.store.arena.queryCapacity() }) catch {};
            }
            d.store.deinit();
            for (&d.levels) |*level| {
                level.passes.deinit();
                level.translation.deinit();
                level.rows.deinit();
            }
        }

        const Resolver = struct {
            demand: *Self,
            target: Inline.Target,
            nested_ns: u64 = 0,
            once: bool = false,

            pub fn resolve(r: *Resolver, callee: Inline.Target) anyerror!?*const Variant.Variant {
                const d = r.demand;
                const start = if (d.ctx.p.optimise.report) Opt.now() else 0;
                defer if (d.ctx.p.optimise.report) {
                    r.nested_ns += Opt.now() - start;
                };
                const once_request = r.once;
                d.once = once_request;
                r.once = false;
                if (Receipt.lane) |l| l.event("resolve", .{ r.target, callee, once_request });
                const result = try d.build(callee);
                if (Receipt.lane) |l| l.event("resolved", .{ r.target, callee, l.variantId(result) });
                return result;
            }

            /// The next callee resolved is for a call that splices it at
            /// any size if the program calls it from there alone: then a
            /// variant past the large size is kept for that splice.
            pub fn spliceOnce(r: *Resolver, ok: bool) void {
                r.once = ok;
            }

            pub fn prepare(r: *Resolver, a: A, ix: *Ix.Index) A.Error!?Specialise.Key {
                if (r.target != .entry) return null;
                const d = r.demand;
                const e = @backingInt(r.target.entry);
                if (e >= d.base) return d.copies.items[e - d.base];
                d.eligible[e] = try Specialise.eligible(a, d.a, ix, r.codeParams(r.target.entry), r);
                return null;
            }

            pub fn repeats(r: *const Resolver) *Inline.Repeats {
                return &r.demand.repeated;
            }

            pub fn specialising(r: *const Resolver) bool {
                return r.demand.eligible.len != 0;
            }

            pub fn access(r: *const Resolver, e: G.Entry) CallAccess.Access {
                const entries = r.demand.accesses;
                return if (@backingInt(e) < entries.len) entries[@backingInt(e)] else .unknown;
            }

            /// Whether `e` takes a hidden result home as its first lane.
            pub fn resultHome(r: *const Resolver, e: G.Entry) bool {
                const d = r.demand;
                const at = @backingInt(e);
                const source = if (at < d.base) at else if (at - d.base < d.copies.len) @backingInt(d.copies.items[at - d.base].callee) else return false;
                const entries = d.ctx.p.entries.items;
                return source < entries.len and entries[source].homeLane();
            }

            /// Whether the body being optimised is an iterator's producer,
            /// or a copy of one.
            pub fn ownProducer(r: *const Resolver) bool {
                if (r.target != .entry) return false;
                const d = r.demand;
                const at = @backingInt(r.target.entry);
                const source = if (at < d.base) at else if (at - d.base < d.copies.len) @backingInt(d.copies.items[at - d.base].callee) else return false;
                const entries = d.ctx.p.entries.items;
                return source < entries.len and entries[source].yielded != null;
            }

            /// Whether the body being optimised takes a hidden result home.
            pub fn ownResultHome(r: *const Resolver) bool {
                return r.target == .entry and r.resultHome(r.target.entry);
            }

            /// The program calls `e` from one site and reaches it no other way.
            pub fn calledOnce(r: *const Resolver, e: G.Entry) bool {
                return r.demand.calledOnce(e);
            }

            /// Whether the body being optimised is called once.
            pub fn ownCalledOnce(r: *const Resolver) bool {
                return r.target == .entry and r.demand.calledOnce(r.target.entry);
            }

            pub fn codeParams(r: *const Resolver, e: G.Entry) []const G.Value {
                const entries = r.demand.ctx.p.entries.items;
                return if (@backingInt(e) < entries.len) entries[@backingInt(e)].code_params else &.{};
            }

            pub fn specialise(r: *Resolver, key: Specialise.Key) anyerror!?G.Entry {
                const d = r.demand;
                const e = @backingInt(key.callee);
                if (d.states[e] == .unbuilt or d.states[e] == .deferred) _ = try r.resolve(.{ .entry = key.callee });
                if (std.mem.indexOfScalar(G.Value, d.eligible[e], key.lane) == null) {
                    if (Receipt.lane) |l| l.event("copy-declined", .{ r.target, key, "ineligible"[0..] });
                    return null;
                }
                const ordinal = d.copies.claim(key) orelse {
                    if (Receipt.lane) |l| l.event("copy-declined", .{ r.target, key, "limit"[0..] });
                    return null;
                };
                const id = d.copyId(ordinal);
                const at = @backingInt(id);
                const bindings = d.ctx.bindings;
                if (at == bindings.private.len) {
                    const original = d.names[e];
                    d.names[at] = .init(OptPolicy.specialise_scope, try std.fmt.allocPrintSentinel(d.a, "{d}:{s}", .{ ordinal, original.spelling }, 0));
                    d.shapes[at] = d.shapes[e];
                    bindings.private = d.names[0 .. at + 1];
                    bindings.shapes = d.shapes[0 .. at + 1];
                    bindings.copies = d.names[d.base .. at + 1];
                    if (Receipt.lane) |l| {
                        l.copy(d.names[at], original, ordinal);
                        l.event("copy-created", .{ r.target, key, id, ordinal });
                    }
                } else if (Receipt.lane) |l| l.event("copy-reused", .{ r.target, key, id, ordinal });
                return id;
            }
        };

        fn build(d: *Self, callee: Inline.Target) anyerror!?*const Variant.Variant {
            const splice_once = d.once;
            d.once = false;
            const p = d.ctx.p;
            const entries = p.entries.items;
            const closures = p.closures.items;
            const outlines = p.passes.items;
            const copies_start = entries.len + closures.len + outlines.len;
            const key = switch (callee) {
                .entry => |e| if (@backingInt(e) < entries.len) @backingInt(e) else if (@backingInt(e) >= d.base) copies_start + @backingInt(e) - d.base else return null,
                .closure => |c| entries.len + @backingInt(c),
                .outline => |o| if (@backingInt(o) < outlines.len) entries.len + closures.len + @backingInt(o) else return null,
            };
            const mark = &d.states[key];
            switch (mark.*) {
                .building => return null,
                .done => |v| return v,
                .unbuilt => {},
                .deferred => if (d.depth >= depth_limit) return null,
            }
            if (d.depth > depth_limit) return null;
            mark.* = .building;
            const level = &d.levels[d.depth];
            level.translation.reset(body_scratch_limit);
            d.depth += 1;
            defer {
                d.depth -= 1;
                // A large body at a seldom-used depth doesn't pin its peak
                // scratch for the rest of the image.
                if (d.depth != 0) {
                    level.translation.reset(128 * 1024);
                    level.passes.reset();
                }
            }
            const tmp = level.translation.allocator();
            const name = switch (callee) {
                .entry => |e| d.names[@backingInt(e)],
                .closure => |c| closures[@backingInt(c)].name,
                .outline => |o| outlines[@backingInt(o)].name,
            };
            var g = switch (callee) {
                .entry => |e| body: {
                    const at = @backingInt(e);
                    const source = if (at < d.base) at else @backingInt(d.copies.items[at - d.base].callee);
                    break :body try translate.body(tmp, &level.rows, p, entries[source]);
                },
                .closure => |c| try translate.closure(tmp, &level.rows, p, c, closures[@backingInt(c)]),
                .outline => |o| try translate.outline(tmp, &level.rows, p, outlines[@backingInt(o)]),
            };
            // Inlining moves a callee's typed slots and receipts into its
            // caller, so every body it edits carries the image's one table,
            // a generated one (a blocking call's runner, an adapter) too.
            g.layout_types = p.module.typeDecls();
            defer level.rows.recycle(&g);
            // Past the cap a body that calls no Kova body (C and runtime calls
            // build nothing) still builds, as it needs no level of its own
            // callees: a deep caller still splices its leaves. Any other body
            // waits for a shallower caller.
            if (d.depth > depth_limit and calls(&g)) {
                mark.* = .deferred;
                return null;
            }
            const checker: Compile.Checker = .{ .c = d.ctx, .name = name };
            const ix = try checker.transported(&g);
            checker.preOpt(&ix);
            var resolve: Resolver = .{ .demand = d, .target = callee };
            var out = try d.ctx.optimiser.?.run(&level.passes, ix, checker, &resolve);
            const result_home = callee == .entry and resolve.resultHome(callee.entry);
            if (callee == .entry and @backingInt(callee.entry) < d.accesses.len)
                d.accesses[@backingInt(callee.entry)] = try CallAccess.summarise(tmp, &out, result_home, &resolve);
            // A body kept out of line has no variant, so no call splices it,
            // nor its specialised copies.
            const own = if (callee == .entry and @backingInt(callee.entry) >= d.base) d.names[@backingInt(d.copies.items[@backingInt(callee.entry) - d.base].callee)] else name;
            const splices = !p.optimise.outOfLine(own);
            const whole = if (splices) try d.store.keepForCall(&out, splice_once and callee == .entry and d.calledOnce(callee.entry)) else null;
            const guard = if (splices and whole == null and !Variant.fits(out.g) and p.optimise.passes.contains(.@"inline"))
                try d.keepGuard(tmp, callee, &out, checker)
            else
                null;
            const variant = whole orelse guard;
            if (Receipt.lane) |l| l.keptVariant(name, if (whole != null) "whole" else if (guard != null) "leading-guard" else if (splices) "declined" else "out-of-line", variant, .{ callee, out.g.insts.items.len, out.rpo.len, d.store.units, d.store.bytes, d.store.once_units, d.store.capped });
            if (p.optimise.report) {
                var buf: [256]u8 = undefined;
                const stderr = std.debug.lockStderr(&buf);
                defer std.debug.unlockStderr();
                stderr.file_writer.interface.print("opt variant {s}:{s}: {d} blocks, {d} insts, {d} slots, {s}\n", .{ name.scope, name.spelling, out.rpo.len, out.g.insts.items.len, out.g.slots.items.len, if (whole != null) "kept" else if (guard != null) "guard kept" else "not kept" }) catch {};
            }
            if (whole != null and p.optimise.drop_spliced and comptime @hasDecl(@typeInfo(Sink).pointer.child, "hold"))
                try d.sink.hold(&whole.?.g, name, d.ctx.bindings.*)
            else
                try d.sink.body(out.g, name, .private, d.ctx.bindings.*, p);
            mark.* = .{ .done = variant };
            return variant;
        }

        fn keepGuard(d: *Self, a: A, callee: Inline.Target, ix: *const Ix.Index, checker: Compile.Checker) !?*const Variant.Variant {
            const p = d.ctx.p;
            if (callee != .entry or @backingInt(callee.entry) >= p.entries.items.len) return null;
            const entry = p.entries.items[@backingInt(callee.entry)];
            if (entry.homeLane() or entry.yielded != null or entry.handoff != null) return null;
            const facts = p.module.functionAt(entry.function).body.facts orelse return null;
            const graph = (try LeadingGuard.build(a, ix, callee.entry, facts, p.module.typeDecls())) orelse return null;
            const verified = try checker.verify(&graph, "leading guard");
            checker.observe("leading-guard", "verified", &graph);
            return d.store.keep(&verified);
        }
    };
}

fn calls(g: *const G.Graph) bool {
    for (g.insts.items) |inst| switch (inst.op) {
        .call, .call_indirect => return true,
        else => {},
    };
    return false;
}

/// A distinct C entry with the same lanes as the C function it calls. A
/// record result comes back through a home of whole words, which it returns.
fn forwarder(a: A, callee: G.Import, shape: G.Shape) !G.Graph {
    var g = try G.Graph.init(a, shape);
    const hidden = shape.hidden();
    const args = try a.alloc(G.Value, hidden + shape.params.len);
    if (shape.recordResult()) |r| args[0] = try V.slot(&g, .{ .size = std.mem.alignForward(u32, r.size, 8), .alignment = @max(8, r.alignment) });
    for (args[hidden..], 0..) |*arg, i| arg.* = @fromBackingInt(@intCast(i));
    const call: G.Op = .{ .foreign_call = .{ .callee = callee, .shape = shape, .args = args, .site = null } };
    const value = if (shape.result) |r| try g.emit(r, call) else blk: {
        try g.effect(call);
        break :blk null;
    };
    g.end(.{ .ret = if (hidden != 0) args[0] else value });
    return g;
}

/// A Kova function's C entry (`shape`): convert C's lanes, call the private
/// entry, and give its result as C's prototype says. A record result is a
/// fresh private result home of whole words, which the entry returns for
/// selection to give C as its convention says. A handle result moves into a
/// fresh heap box, whose address C gets.
/// The call runs between the runtime's C entry and exit: in a library the
/// outermost one owns the runtime threads its tasks start and joins them on
/// exit. The exit directly follows the call, so every way of giving C the
/// result runs after it and none can skip it.
fn adapter(a: A, p: *const plan.Plan, function: u32, shape: G.Shape, r: Inbound.Recipe) !G.Graph {
    const observation = try p.watch(.{ .function = function }, "adapter");
    defer if (observation) |watcher| watcher.end();
    var g = try G.Graph.init(a, shape);
    g.sanitize = p.sanitizer;
    g.checks = p.checks;
    const entry = p.cCallee(function);
    const spec = p.entries.items[@backingInt(entry)];
    const private = spec.shape.?;
    const args = try a.alloc(G.Value, private.params.len);
    const types = p.module.typeDecls();
    const site = exportSite(p, function);
    // Running out of memory for a handle's box panics where the export is named.
    const at: ?G.Value = if (r.result != .value) try g.emit(.ptr, .{ .data_addr = try std.fmt.allocPrint(a, "{s}:{d}:{d}", .{ site.file, site.line, site.col }) }) else null;
    const home = if (spec.result_home) blk: {
        const extent = V.layout(types, spec.result).?.bytes();
        if (r.result == .handle) break :blk try box(&g, extent, at.?);
        break :blk try V.slot(&g, .{ .size = std.mem.alignForward(u32, extent.size, 8), .alignment = extent.alignment });
    } else null;
    if (home) |h| args[0] = h;
    const passed = args[@intFromBool(home != null)..][0..r.params.len];
    try Inbound.arguments(&g, types, r, passed);
    // C's call gives the real `io`, as start-up gives `main`'s: one with no simulated world
    // and no stop, two words zeroed on the entry's stack.
    if (r.io) |ty| args[args.len - 1] = try roots.realIo(&g, types, ty);
    const reentry = try g.emit(.bool_, .{ .runtime_call = .{ .callee = .c_enter, .args = &.{} } });
    const call: G.Op = .{ .call = .{ .callee = entry, .args = args, .site = site } };
    const value: ?G.Value = if (home == null and private.result != null) try g.emit(private.result.?, call) else none: {
        try g.effect(call);
        break :none null;
    };
    try g.effect(.{ .runtime_call = .{ .callee = .c_leave, .args = try a.dupe(G.Value, &.{reentry}) } });
    switch (r.result) {
        .value => {},
        .handle => {
            g.end(.{ .ret = home.? });
            return g;
        },
        .optional => {
            // An absent result is NULL; a present one's payload leads its home.
            const payload = F.layout(types, spec.result).optional.payload;
            const yes = try g.block();
            const no = try g.block();
            g.end(.{ .branch = .{ .cond = try V.present(&g, types, .{ .type = spec.result, .repr = .{ .object = .{ .address = home.? } } }), .yes = yes, .no = no } });
            g.begin(no);
            g.end(.{ .ret = try g.emit(.ptr, .pnull) });
            g.begin(yes);
            const extent = V.layout(types, payload).?.bytes();
            const boxed = try box(&g, extent, at.?);
            try V.copyBytes(&g, boxed, home.?, extent);
            g.end(.{ .ret = boxed });
            return g;
        },
    }
    if (home) |h| {
        g.end(.{ .ret = h });
    } else if (value) |v| {
        // C's prototype can give the same width its own signedness.
        g.end(.{ .ret = if (std.meta.eql(shape.result, private.result)) v else try g.emit(shape.result.?, .{ .convert = v }) });
    } else g.end(.{ .ret = null });
    return g;
}

/// A fresh heap block for one value: an empty one still gets its own address.
fn box(g: *G.Graph, extent: V.Extent, at: G.Value) !G.Value {
    return V.resize(g, try g.emit(.ptr, .pnull), try g.emit(G.word, .{ .iconst = 1 }), .{ .size = @max(extent.size, 1), .alignment = extent.alignment }, at);
}

fn reuse(sink: anytype, name: image.Name) !bool {
    if (@TypeOf(sink) != *Native) return false;
    if (sink.std_link) |*lib| if (try lib.request(sink.a, name)) {
        if (Receipt.lane) |l| l.event("packed", name);
        return true;
    };
    const cache = if (sink.cache) |*c| c else return false;
    const f = try cache.lookup(name, &sink.constants, sink.out.items.len) orelse return false;
    try sink.out.append(sink.a, try checked(cache.plan, f, name, &sink.planned));
    if (Receipt.lane) |l| l.event("fragment-hit", name);
    return true;
}

const Native = struct {
    std_link: ?@import("../std_pack.zig").Link = null,
    a: A,
    /// The machine's fixup of an address in a pointer-sized slot.
    pointer_fixup: image.Kind,
    target: @import("../target.zig").Target,
    out: std.ArrayList(image.Fragment) = .empty,
    deferred_gap: ?plan.Gap = null,
    frame_limit: ?image.Name = null,
    /// The body the arm64 back end stopped at, and what in it.
    unsupported: ?image.Name = null,
    gap: NativeBody.Gap = .{ .what = "" },
    planned: Planned,
    /// The read-only objects the emitted bodies name, each laid out once after them.
    constants: Constant.Pool,
    cache: ?FragmentCache = null,
    rows: Mir.Rows = .{},
    fixture: ?BackendFixture.Capture = null,
    /// Bodies the image holds, each with its reserved place in `out`.
    held: std.ArrayList(Held) = .empty,

    const Held = struct { g: *const G.Graph, name: image.Name, bindings: Bindings.Set, at: usize };
    /// An unfilled place: every emitted fragment defines its own name.
    const vacant: image.Fragment = .{ .sections = &.{}, .symbols = &.{} };

    pub fn witness(n: *Native, p: *const plan.Plan, sym: image.Name, slots: []const ?image.Name) !void {
        const f = try @import("witness.zig").fragment(n.a, sym, slots, n.pointer_fixup);
        try n.out.append(n.a, try checked(p, f, sym, &n.planned));
    }

    pub fn body(n: *Native, g: *const G.Graph, name: image.Name, visibility: Bindings.Visibility, bindings: Bindings.Set, p: *const plan.Plan) !void {
        try n.out.append(n.a, try n.fragment(g, name, visibility, bindings, p));
    }

    /// Reserve the next place for a private body whose graph outlives the
    /// image's bodies; `emitHeld` fills it if an emitted fragment names it.
    pub fn hold(n: *Native, g: *const G.Graph, name: image.Name, bindings: Bindings.Set) !void {
        try n.held.append(n.a, .{ .g = g, .name = name, .bindings = bindings, .at = n.out.items.len });
        try n.out.append(n.a, vacant);
        if (Receipt.lane) |l| l.event("held", .{ name, n.out.items.len - 1 });
    }

    /// Direct drops need no cleanup bodies. Follow actual imports in both
    /// tiers: a held caller can need a step, and a step can call a held hook.
    /// Held graphs keep their reserved places; build cleanup graphs on demand.
    fn emitHeld(n: *Native, ctx: Compile, scratch: *Scratch, cleanups: []const image.Name) !void {
        const held = n.held.items;
        const count = held.len + cleanups.len;
        if (count == 0) return;
        var pending: image.NameMap(u32) = .empty;
        defer pending.deinit(n.a);
        var queue: std.ArrayList(u32) = try .initCapacity(n.a, count);
        defer queue.deinit(n.a);
        for (0..count) |i| {
            const name = if (i < held.len) held[i].name else cleanups[i - held.len];
            if (ctx.p.building_pack or n.planned.names.contains(name)) queue.appendAssumeCapacity(@intCast(i)) else try pending.put(n.a, name, @intCast(i));
        }
        var emitted: usize = 0;
        var next: usize = 0;
        while (next < queue.items.len) : (next += 1) {
            const i = queue.items[next];
            scratch.reset(body_scratch_limit);
            const f = if (i < held.len) body: {
                const h = held[i];
                // Selection's scratch is the body's, not the image's store.
                var g = h.g.*;
                g.a = scratch.allocator();
                n.out.items[h.at] = try n.fragment(&g, h.name, .private, h.bindings, ctx.p);
                emitted += 1;
                if (Receipt.lane) |l| l.event("held-emitted", .{ h.name, h.at });
                break :body n.out.items[h.at];
            } else cleanup: {
                const ordinal = i - held.len;
                const before = n.out.items.len;
                try ctx.cleanup(n, scratch.allocator(), cleanups[ordinal], ordinal);
                if (n.out.items.len == before) continue; // pack carries its own closure
                break :cleanup n.out.getLast();
            };
            for (f.fixups) |r| switch (f.symbols[r.symbol].linkage) {
                .imported => |name| if (pending.fetchRemove(name)) |entry| queue.appendAssumeCapacity(entry.value),
                else => {},
            };
        }
        if (held.len == 0) return;
        if (Receipt.lane) |l| for (held) |h| {
            if (n.out.items[h.at].symbols.len == 0) l.event("held-dropped", .{ h.name, h.at });
        };
        // The development cache tracks pending writes and wire digests by
        // position. Only release images can compact the fragment list.
        std.debug.assert(n.cache == null);
        var kept: usize = 0;
        for (n.out.items) |f| if (f.symbols.len != 0) {
            n.out.items[kept] = f;
            kept += 1;
        };
        n.out.shrinkRetainingCapacity(kept);
        if (ctx.p.optimise.report) {
            var buf: [256]u8 = undefined;
            const stderr = std.debug.lockStderr(&buf);
            defer std.debug.unlockStderr();
            stderr.file_writer.interface.print("opt held bodies: {d} held, {d} emitted, {d} dropped\n", .{ held.len, emitted, held.len - emitted }) catch {};
        }
    }

    fn fragment(n: *Native, built: *const G.Graph, name: image.Name, visibility: Bindings.Visibility, bindings: Bindings.Set, p: *const plan.Plan) !image.Fragment {
        const g = if (p.optimise.unroll) try unrolled(built, name, bindings, p.optimise.report) else built;
        if (p.optimise.unroll) if (Receipt.lane) |l| l.observe(name, "unroll", if (g == built) "unchanged" else "edited", g, p.module.typeDecls());
        const opts: NativeBody.Options = .{
            .target = n.target,
            .direct_code = p.release and p.optimise.passes.contains(.specialise),
            .release = p.release,
            .schedule_float = p.release and !p.system_link and p.sanitizer == .none,
            .read_seed = !p.library,
        };
        const ordinal = if (n.fixture) |*fixture| fixture.pick(g) else null;
        var trace: BackendFixture.Tape.Trace = undefined;
        if (ordinal != null) trace = .{};
        defer if (ordinal != null) trace.deinit();
        const emitted = emitBody(n, g, name, bindings, opts, if (ordinal != null) &trace else null) catch |err| {
            if (err == error.FrameLimit) n.frame_limit = name;
            if (err == error.Unsupported) n.unsupported = name;
            return err;
        };
        const f = try NativeBody.visibility(n.a, try checkedWithCopies(p, emitted, name, &n.planned, bindings.copies), visibility);
        if (ordinal) |i| n.fixture.?.observe(i, g, name, bindings, visibility, opts, f, &trace);
        return f;
    }

    fn emitBody(n: *Native, g: *const G.Graph, name: image.Name, bindings: Bindings.Set, opts: NativeBody.Options, trace: ?*BackendFixture.Tape.Trace) !image.Fragment {
        if (trace) |t| {
            const outer = BackendFixture.Tape.fixture;
            BackendFixture.Tape.fixture = t;
            defer BackendFixture.Tape.fixture = outer;
            return NativeBody.fragment(n.a, g, name, bindings, &n.constants, opts, &n.rows, &n.gap);
        }
        return NativeBody.fragment(n.a, g, name, bindings, &n.constants, opts, &n.rows, &n.gap);
    }
};

/// `g` with its small counted loops that check unrolled (`opt/unroll.zig`),
/// verified as a pass's output is, or `g` itself. In the body's arena.
fn unrolled(g: *const G.Graph, name: image.Name, bindings: Bindings.Set, report: bool) !*const G.Graph {
    if (!Unroll.hasCandidate(g)) return g;
    var fault: Ix.Fault = .{};
    var ix = Ix.build(g.a, g, &fault) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Every graph is verified before it is emitted.
        error.InvalidGraph, error.InvalidEdge => unreachable,
    };
    const out = try g.a.create(G.Graph);
    var loops: u32 = 0;
    out.* = (try Unroll.run(g.a, &ix, &loops)) orelse return g;
    if (report) {
        var buf: [256]u8 = undefined;
        const stderr = std.debug.lockStderr(&buf);
        defer std.debug.unlockStderr();
        stderr.file_writer.interface.print("opt unroll {s}:{s}: {d} loops\n", .{ name.scope, name.spelling, loops }) catch {};
    }
    const v = @import("verify.zig");
    v.after_pass = "unroll";
    defer v.after_pass = null;
    _ = v.indexed(name, out, bindings.shapes, bindings.import_shapes, bindings.callbacks.len, bindings.outlines.len, bindings.closures.len, bindings.witnesses.len) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBounds => v.fail("item access outside its bounds witness"),
        error.InvalidEdge => v.fail("jump arguments do not match the target's parameters"),
    };
    return out;
}

/// Imported names the plan admitted for one image. Fragments import the same
/// names many times over, and the plan's answer for a name is fixed while the
/// image is emitted, so the plan is asked once per name, not once per fixup.
/// A name the plan refuses panics on first sight, so the set never holds one.
const Planned = struct {
    a: A,
    names: image.NameMap(void) = .empty,
    /// Per symbol of the fragment being checked: whether a fixup named it already.
    named: std.ArrayList(bool) = .empty,

    fn check(s: *Planned, p: *const plan.Plan, n: image.Name, copies: []const image.Name) A.Error!void {
        if (!(try s.names.getOrPut(s.a, n)).found_existing and !p.binding(n, copies)) @panic("core: unplanned binding");
    }
};

fn checked(p: *const plan.Plan, f: image.Fragment, want: image.Name, planned: *Planned) A.Error!image.Fragment {
    return checkedWithCopies(p, f, want, planned, &.{});
}

fn checkedWithCopies(p: *const plan.Plan, f: image.Fragment, want: image.Name, planned: *Planned, copies: []const image.Name) A.Error!image.Fragment {
    const eq: image.NameContext = .{};
    const own = switch (f.symbols[0].linkage) {
        .global, .exported => |d| d.name,
        else => unreachable,
    };
    if (!eq.eql(want, own)) @panic("core: unplanned image entry");
    // Each symbol once, however many of the fragment's fixups name it.
    planned.named.clearRetainingCapacity();
    try planned.named.appendNTimes(planned.a, false, f.symbols.len);
    for (f.fixups) |r| {
        if (planned.named.items[r.symbol]) continue;
        planned.named.items[r.symbol] = true;
        const sym = f.symbols[r.symbol];
        if (sym.linkage == .imported) try planned.check(p, sym.linkage.imported, copies);
    }
    return f;
}
