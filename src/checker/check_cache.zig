//! Development checks and image planning. A hit supplies the body-local uses and the inputs
//! to specialization, not its decisions: reach, instances, marks and warnings
//! are recomputed against this build's other bodies.
const std = @import("std");
const Allocator = std.mem.Allocator;
const store = @import("../body_store.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const diag = @import("../diag.zig");
const F = @import("../checked.zig").facts;
const Root = F.BodyKey.Root;
const bodies = @import("body_replay.zig");
const fp = @import("fingerprints.zig");
const tables = @import("tables.zig");
const BodyResult = @import("declarations.zig").BodyResult;
const GenericUse = @import("generics.zig").GenericUse;
const Capability = @import("types.zig").Capability;
const Error = error{ OutOfMemory, Uncacheable };
const World = @import("../world_cache.zig").Cache;

const Event = union(enum) {
    held: Type,
    call: C.Call,
    indirect,
    table: struct { impl: Type, iface: u32 },
    hash,
};

pub const Cache = struct {
    a: Allocator,
    store: *store.Store,
    keys: *fp.Keys,
    vertices: std.HashMapUnmanaged(fp.Fp, ?u32, VertexContext, 80) = .empty,
    ambiguous: []bool,

    hits: std.AutoHashMapUnmanaged(Root, []const Event) = .empty,
    buffer: []u8,
    emit: bool = false,
    // Probes, pending writes and specialization events die with checking;
    // only the image summaries need to survive until translation.
    temporary: @import("../scratch_arena.zig") = .{},
    summaries: C.Replay.Summaries = .empty,
    replay_sources: std.ArrayList(bodies.Source) = .empty,
    table: tables.Table = undefined,

    pending: std.ArrayList(Entry) = .empty,
    values: std.ArrayList(u8) = .empty,
    /// An image check takes a body's specialization events from the
    /// specialization walk itself (`tee`), not a walk of its own: the pending
    /// entry of each body that walk is still to visit, and the events taken.
    waiting: std.AutoHashMapUnmanaged(Root, u32) = .empty,
    events: std.ArrayList(u8) = .empty,
    joined: std.ArrayList(u8) = .empty,
    /// Package worlds: references are positions in the publishing world.
    world: ?*World = null,
    /// The world's keys (`keys` unless an audit derives fine keys), and the
    /// previous world's for the bodies a declaration change carries.
    local: *fp.Keys,
    carried: ?*fp.Keys = null,
    audit: bool = false,
    /// Verification: what the world would replay, in this world's positions.
    expected: std.AutoHashMapUnmanaged(Root, []const u8) = .empty,

    pub const Replay = struct {
        workspace: bodies.Workspace = .{},
        cache: ?*const Cache,

        pub fn deinit(r: *Replay) void {
            r.workspace.deinit();
        }

        pub fn materialize(r: *Replay, a: Allocator, id: C.Replay.Id, calls: []const u32) !C.Body {
            const cache = r.cache.?;
            return r.workspace.materialize(a, &cache.table, cache.replay_sources.items[@backingInt(id)], calls);
        }
    };

    // A fingerprint is already a digest. Use one half for bucket selection
    // and both halves for identity.
    const VertexContext = struct {
        pub fn hash(_: @This(), key: fp.Fp) u64 {
            return @bitCast(key[0..8].*);
        }
        pub fn eql(_: @This(), x: fp.Fp, y: fp.Fp) bool {
            return std.mem.eql(u8, &x, &y);
        }
    };

    /// `stored`: a carried result unchanged, published as an alias to that key.
    /// `later`: its events and recipes come from the specialization walk,
    /// their ranges in `events` (`tail`: the recipes, which go after the
    /// rest); null until then, and if the walk never visits the body or finds
    /// it can't cache it: nothing is published.
    const Entry = struct { root: Root, src: *const diag.Source, start: u32, end: u32, len: u32, stored: ?store.Key = null, events: ?[2]u32 = .{ 0, 0 }, tail: [2]u32 = .{ 0, 0 }, later: bool = false };

    pub fn init(cache: *Cache, a: Allocator, db: *store.Store, keys: *fp.Keys, emit: bool, world: ?*World, local: ?*fp.Keys, carried: ?*fp.Keys, audit: bool) !void {
        cache.* = .{ .a = a, .store = db, .keys = keys, .emit = emit, .buffer = undefined, .ambiguous = &.{}, .world = world, .local = local orelse keys, .carried = carried, .audit = audit };
        errdefer cache.temporary.deinit();
        const tmp = cache.temporary.allocator();
        if (world != null) return;
        cache.buffer = try tmp.alloc(u8, store.max_value);
        cache.ambiguous = try tmp.alloc(bool, keys.graph.fp.len);
        @memset(cache.ambiguous, false);
        for (keys.graph.runs()) |run| {
            try cache.vertices.ensureUnusedCapacity(tmp, run.end - run.start);
            for (run.start..run.end) |i| {
                const digest = keys.graph.fp[i];
                const slot = cache.vertices.getOrPutAssumeCapacity(digest);
                if (slot.found_existing) {
                    if (slot.value_ptr.*) |other| cache.ambiguous[other] = true;
                    cache.ambiguous[i] = true;
                    slot.value_ptr.* = null;
                } else slot.value_ptr.* = @intCast(i);
            }
        }
    }

    fn body(c: *Cache, root: Root) *fp.Body {
        return of(c.keys, root);
    }

    fn keyOf(c: *Cache, root: Root) store.Key {
        return c.domain(c.body(root).key);
    }

    fn of(keys: *fp.Keys, root: Root) *fp.Body {
        return if (root.test_) &keys.tests[root.ordinal] else keys.body(root.ordinal);
    }

    fn domain(c: *Cache, key: store.Key) store.Key {
        if (!c.emit) return key;
        // BodyHash leaves the second half of the store key zero. Separate
        // the image domain without rehashing the body digest at get and put.
        std.debug.assert(std.mem.allEqual(u8, key[16..], 0));
        return key[0..16].* ++ "image summary v2".*;
    }

    fn read(c: *Cache, root: Root, fresh: []const u8) ?[]const u8 {
        if (c.world != null) {
            const want = c.expected.get(root) orelse return null;
            if (!std.mem.eql(u8, want, fresh)) std.debug.panic("package world summary mismatch ({s}, {d} fresh bytes vs {d})", .{ if (root.test_) "test" else c.keys.graph.table.sigAt(root.ordinal).name, fresh.len, want.len });
            return want;
        }
        const Verify = struct {
            fresh: []const u8,
            pub fn recompute(v: @This(), _: usize) ![]const u8 {
                return v.fresh;
            }
        };
        var lens: [1]u32 = undefined;
        const key = c.keyOf(root);
        _ = c.store.getMany(&.{key}, c.buffer, &lens, Verify{ .fresh = fresh }) catch {
            std.debug.panic("check summary mismatch for {x} ({s}, {d} fresh bytes vs {d})", .{ &key, if (root.test_) "test" else c.keys.graph.table.sigAt(root.ordinal).name, fresh.len, lens[0] });
        };
        return if (lens[0] == store.miss) null else c.buffer[0..lens[0]];
    }

    fn found(c: *Cache, w: *World, root: Root) ?World.Record {
        if (w.exact) return w.record(.summary, c.domain(of(c.local, root).key));
        const old = of(c.carried orelse return null, root);
        return if (old.publishable) w.record(.summary, c.domain(old.key)) else null;
    }

    /// A decision for the checked-body receipt, keyed by the body's root.
    fn note(c: *Cache, root: Root, step: []const u8, outcome: []const u8) !void {
        const table = c.keys.graph.table;
        if (table.receipt) |l| try l.cache(table, root, step, "", outcome);
    }

    pub fn lookup(c: *Cache, source: bodies.Source) !?BodyResult {
        if (c.store.verify) {
            if (c.world) |w| try c.expect(w, source);
            try c.note(source.root, "lookup", "verify");
            return null;
        }
        const found_at: ?World.Record = if (c.world) |w| c.found(w, source.root) else if (c.read(source.root, &.{})) |bytes| .{ .bytes = bytes, .key = undefined } else null;
        const at = found_at orelse {
            try c.note(source.root, "lookup", "miss");
            return null;
        };
        const bytes = at.bytes;
        // A result carried from another world is written again in this one's positions.
        const carried = if (c.world) |w| !w.exact else false;
        var d: Decoder = .{ .c = c, .bytes = bytes, .file = source.file, .start = bytes.ptr, .out = if (carried) try c.temporary.allocator().dupe(u8, bytes) else null };
        const hit = d.decode(source) catch |err| switch (err) {
            error.Uncacheable => {
                try c.note(source.root, "lookup", "uncacheable");
                return null;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        try c.note(source.root, "lookup", if (carried) (if (d.moved) "carried-moved" else "carried") else "hit");
        if (d.out) |out| {
            const entry: Entry = .{ .root = source.root, .src = source.file.src, .start = source.start, .end = source.close, .len = 0 };
            // No position moved and the new world reads the old block: an alias.
            if (!d.moved and c.world.?.inherited != null) {
                var stored = entry;
                stored.stored = at.key;
                try c.pending.append(c.temporary.allocator(), stored);
            } else {
                try c.values.appendSlice(c.temporary.allocator(), out);
                var copied = entry;
                copied.len = @intCast(out.len);
                try c.pending.append(c.temporary.allocator(), copied);
            }
        }
        return hit;
    }

    /// Decode what the world would replay without taking it, for the fresh
    /// check to match. What an ordinary build can't decode, it misses.
    fn expect(c: *Cache, w: *World, source: bodies.Source) !void {
        const at = c.found(w, source.root) orelse return;
        const out = if (w.exact) null else try c.temporary.allocator().dupe(u8, at.bytes);
        var d: Decoder = .{ .c = c, .bytes = at.bytes, .file = source.file, .start = at.bytes.ptr, .out = out, .dry = true };
        _ = d.decode(source) catch |err| switch (err) {
            error.Uncacheable => return,
            error.OutOfMemory => return error.OutOfMemory,
        };
        try c.expected.put(c.temporary.allocator(), source.root, out orelse at.bytes);
    }

    pub fn record(c: *Cache, root: Root, file: *const tables.FileScope, start: u32, end: u32, result: BodyResult, values: []const u32, clean: bool, scratch: Allocator) !void {
        const from = c.values.items.len;
        // An image summary's events come from the specialization walk, later.
        const later = c.emit;
        var encoder: Encoder = .{ .c = c, .scratch = scratch, .from = from, .out = &c.values };
        var refused: []const u8 = if (!clean) "diagnosed" else if (!c.body(root).publishable) "unpublishable" else "";
        if (refused.len == 0) encoder.encode(file, start, result, values) catch |err| switch (err) {
            error.Uncacheable => {
                c.values.shrinkRetainingCapacity(from);
                refused = "uncacheable";
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        const bytes = c.values.items[from..];
        // In verify mode check first, then probe, including when the fresh
        // check found a diagnostic or rewrite (no valid summary is empty).
        // A summary whose events come later is checked once it has them.
        const hit = c.store.verify and (!later or bytes.len == 0) and c.read(root, bytes) != null;
        // A new world writes a verified carry again, in its own positions.
        const stored = hit and (if (c.world) |w| w.exact else true);
        if (stored or bytes.len == 0 or bytes.len > store.max_value) {
            c.values.shrinkRetainingCapacity(from);
            try c.note(root, "record", if (stored) "verified" else if (refused.len != 0) refused else if (bytes.len == 0) "empty" else "oversized");
            return;
        }
        try c.note(root, "record", if (later) "awaiting-events" else "pending");
        const tmp = c.temporary.allocator();
        if (later) try c.waiting.put(tmp, root, @intCast(c.pending.items.len));
        try c.pending.append(tmp, .{ .root = root, .src = file.src, .start = start, .end = end, .len = @intCast(bytes.len), .events = if (later) null else .{ 0, 0 }, .later = later });
    }

    /// Before the specialization walk visits a declared body: an encoder for
    /// its events, if its summary waits for them. `teed` after the walk.
    pub fn tee(c: *Cache, root: Root) !?*Encoder {
        const at = (c.waiting.fetchRemove(root) orelse return null).value;
        const tmp = c.temporary.allocator();
        const e = try tmp.create(Encoder);
        e.* = .{ .c = c, .scratch = tmp, .from = c.events.items.len, .out = &c.events, .entry = at };
        try e.count(0);
        return e;
    }

    pub fn teed(c: *Cache, e: *Encoder, recipes: *const bodies.Recipes) !void {
        const entry = &c.pending.items[e.entry];
        if (e.failed or !recipes.ok) return;
        const mid = c.events.items.len;
        try e.count(recipes.requests.items.len);
        for (recipes.requests.items) |recipe| {
            try e.put(recipe.operation);
            try e.put(recipe.calls_before);
            try e.accept(e.typeOf(recipe.ty));
        }
        const len = mid - e.from - 4;
        if (e.failed or c.events.items.len - e.from > store.max_value) return;
        c.events.items[e.from..][0..4].* = @bitCast(@as(u32, @intCast(len)));
        entry.events = .{ @intCast(e.from), @intCast(mid) };
        entry.tail = .{ @intCast(mid), @intCast(c.events.items.len) };
    }

    /// An entry's bytes: its events, if taken apart, the rest, and its recipes.
    fn joinedBytes(c: *Cache, e: Entry, rest: []const u8) !?[]const u8 {
        const range = e.events orelse return null;
        if (range[0] == range[1]) return rest;
        const events = c.events.items[range[0]..range[1]];
        const tail = c.events.items[e.tail[0]..e.tail[1]];
        if (events.len + rest.len + tail.len > store.max_value) return null;
        c.joined.clearRetainingCapacity();
        try c.joined.appendSlice(c.temporary.allocator(), events);
        try c.joined.appendSlice(c.temporary.allocator(), rest);
        try c.joined.appendSlice(c.temporary.allocator(), tail);
        return c.joined.items;
    }

    /// `publish` can't fail; a receipt that can't take a row says so.
    fn published(c: *Cache, root: Root, outcome: []const u8) void {
        c.note(root, "publish", outcome) catch if (c.keys.graph.table.receipt) |l| {
            l.cache_failed = true;
        };
    }

    /// Wait for specialization's containment scopes and late diagnostics.
    pub fn publish(c: *Cache, diags: []const diag.Diagnostic) void {
        var read_at: usize = 0;
        outer: for (c.pending.items) |e| {
            defer read_at += e.len;
            const joined = c.joinedBytes(e, c.values.items[read_at..][0..e.len]) catch return;
            if (e.later and c.store.verify) {
                // As `record` checks a summary whose events it has.
                const hit = c.read(e.root, joined orelse &.{}) != null;
                if (hit and (if (c.world) |w| w.exact else true)) {
                    c.published(e.root, "verified");
                    continue;
                }
            }
            const bytes = joined orelse {
                c.published(e.root, "no-events");
                continue;
            };
            const b = c.body(e.root);
            if (!b.publishable) {
                c.published(e.root, "unpublishable");
                continue;
            }
            if (diags.len != 0) {
                const first = e.src.lineCol(e.start).line;
                const last = e.src.lineCol(e.end).line;
                for (diags) |d| if (d.line >= first and d.line <= last and std.mem.eql(u8, d.file, e.src.name)) {
                    c.published(e.root, "diagnosed");
                    continue :outer;
                };
            }
            if (c.world) |w| {
                const local = of(c.local, e.root);
                if (e.stored) |key| w.alias(c.domain(local.key), key) catch return else w.put(.summary, c.domain(local.key), bytes);
                // An audit records each fine key's local body for the next change.
                if (c.audit and local != b) w.alias(b.key, local.key) catch return;
            } else c.store.stage(c.keyOf(e.root), bytes);
            c.published(e.root, if (e.stored != null) "aliased" else "written");
        }
        if (!c.emit and c.world == null) c.store.flush();
    }

    pub fn replay(c: *Cache, root: Root, m: anytype) !bool {
        const events = c.hits.get(root) orelse return false;
        var targets = if (c.summaries.get(root)) |s| s.calls else null;
        for (events) |event| switch (event) {
            .held => |t| _ = try m.ty(t),
            .call => |call| {
                const i = try m.call(call);
                if (targets) |rest| {
                    rest[0] = i;
                    targets = rest[1..];
                }
            },
            .indirect => try m.observeIndirect(),
            .table => |x| _ = try m.tableOf(x.impl, x.iface),
            .hash => m.hashed(),
        };
        try m.replayed();
        return true;
    }
};

// Only declaration fingerprints cross builds. Constructed types are recipes
// even if an unrelated declaration happened to intern one during pass one.
const Ref = enum { decl, sig, constant };
const Shape = enum(u8) { builtin, named, optional, result, instance, array, pointer, function };
fn base(g: *const fp.Graph, kind: Ref) u32 {
    return switch (kind) {
        .decl => 0,
        .sig => g.n_types,
        .constant => g.n_types + g.n_sigs,
    };
}

pub const Encoder = struct {
    c: *Cache,
    scratch: Allocator,
    /// Where this encoding starts in `out`.
    from: usize,
    out: *std.ArrayList(u8),
    /// The pending entry whose events these are.
    entry: u32 = 0,
    args_of: ?C.Loc = null,
    seen: std.AutoHashMapUnmanaged(Type, void) = .empty,
    failed: bool = false,
    hash: bool = false,

    inline fn put(e: *Encoder, x: anytype) !void {
        try e.out.appendSlice(e.c.temporary.allocator(), std.mem.asBytes(&x));
    }
    inline fn count(e: *Encoder, n: usize) !void {
        try e.put(@as(u32, @intCast(n)));
    }
    fn text(e: *Encoder, s: []const u8) !void {
        try e.count(s.len);
        try e.out.appendSlice(e.c.temporary.allocator(), s);
    }
    fn ref(e: *Encoder, kind: Ref, i: u32) Error!void {
        const g = e.c.keys.graph;
        const v = base(g, kind) + i;
        if (v >= g.fp.len or (kind == .decl and i >= g.n_types)) return error.Uncacheable;
        if (e.c.world != null) return e.put(fp.position(v));
        if (e.c.ambiguous[v]) return error.Uncacheable;
        try e.put(g.digest(v));
    }
    fn refs(e: *Encoder, kind: Ref, list: []const u32) Error!void {
        try e.count(list.len);
        for (list) |i| try e.ref(kind, i);
    }
    fn types(e: *Encoder, ts: []const Type) Error!void {
        try e.count(ts.len);
        for (ts) |t| try e.typeOf(t);
    }
    fn typeOf(e: *Encoder, t: Type) Error!void {
        if (e.out.items.len - e.from > store.max_value) return error.Uncacheable;
        if (t.isOptional()) {
            try e.put(Shape.optional);
            return e.typeOf(t.item());
        }
        if (t.isUnion()) {
            try e.put(Shape.result);
            try e.typeOf(t.unionValue());
            return e.typeOf(t.unionError());
        }
        const i = t.namedIndex() orelse {
            try e.put(Shape.builtin);
            return e.put(t);
        };
        const info = e.c.keys.graph.table.typeAt(i);
        if (info.open or info.param or info.c_record != null) return error.Uncacheable;
        if (info.array) |n| {
            try e.put(Shape.array);
            try e.put(n);
            return e.typeOf(info.args[0]);
        }
        if (info.pointer) {
            try e.put(Shape.pointer);
            return e.typeOf(info.args[0]);
        }
        if (info.func) |f| {
            try e.put(Shape.function);
            try e.put(f.ret);
            try e.count(f.modes.len);
            for (f.modes) |mode| try e.put(@as(u8, @backingInt(mode)));
            return e.types(info.args);
        }
        if (info.generic) |g| {
            try e.put(Shape.instance);
            try e.ref(.decl, g);
            return e.types(info.args);
        }
        try e.put(Shape.named);
        try e.ref(.decl, i);
    }

    fn encode(e: *Encoder, file: *const tables.FileScope, start: u32, r: BodyResult, values: []const u32) Error!void {
        // An image summary's specialization events go in front, framed, and
        // its recipes at the end, once the specialization walk gives them
        // (`Cache.tee`), so decoding still restores formals before visiting
        // any calls.
        if (e.c.emit) {
            // Planning recognizes compiler-supplied library placeholders by
            // their single panic statement, not just their signatures.
            if (file.src.in_std and r.body.stmts.len == 1 and r.body.stmts[0] == .panic) return error.Uncacheable;
            if (!bodies.plannable(r.body)) return error.Uncacheable;
        }
        if (@import("c_reach.zig").hasCall(r.body)) return error.Uncacheable;
        try e.refs(.sig, r.calls);
        try e.refs(.decl, r.types);
        try e.refs(.constant, r.consts);
        try e.refs(.sig, values);
        try e.count(r.names.len);
        for (r.names) |m| try e.text(file.modules.paths[m]);
        for (std.enums.values(Capability)) |cap| try e.put(r.lacks.contains(cap));
        try e.put(r.least_authority != null);
        if (r.least_authority) |name| {
            try e.count(name.start - start);
            try e.count(name.text.len);
        }
        try e.count(r.generic_uses.len);
        for (r.generic_uses) |use| {
            try e.ref(.sig, use.callee);
            try e.types(use.args);
            try e.put(use.callback);
        }
        try e.types(r.body.formats);
        if (e.c.emit) try e.plan(r.body) else {
            const walk: @import("../instances.zig").Validator(*Encoder) = .{ .arena = e.scratch, .ctx = e };
            _ = try walk.body(r.body);
            if (e.hash) try e.event(.hash);
        }
        if (e.failed) return error.Uncacheable;
    }

    fn plan(e: *Encoder, b: C.Body) Error!void {
        const facts = b.facts.?;
        const sig = facts.template.signature;
        if (sig.result_role != .returned) return error.Uncacheable;
        try e.put(sig.result.mode);
        try e.count(sig.formals.len);
        for (b.locals[0..sig.formals.len], 0..) |l, i| {
            if (l.callback) return error.Uncacheable;
            try e.typeOf(l.type);
            try e.put(facts.binding(facts.formal(@intCast(i))).type.mode);
            try e.put(l.by_ref);
            try e.put(l.read_only);
            try e.put(l.own);
        }
        for (facts.template.actions) |action| {
            if (action.kind == .drop_remainder) return error.Uncacheable;
            if (action.kind != .drop) continue;
            const drop = switch (action.target) {
                .binding => |id| (facts.ownerHome(id) orelse return error.Uncacheable).type,
                .temporary => |id| facts.value(id).?.type,
                else => return error.Uncacheable,
            };
            try e.put(true);
            try e.typeOf(drop.source);
            try e.put(drop.mode);
        }
        try e.put(false);
    }

    inline fn event(e: *Encoder, tag: std.meta.Tag(Event)) !void {
        try e.put(@as(u8, @backingInt(tag)));
    }
    // Validator's callbacks return only allocation errors. An unsupported
    // type makes this whole entry a miss, not a failed check.
    fn accept(e: *Encoder, result: Error!void) Allocator.Error!void {
        result catch |err| switch (err) {
            error.Uncacheable => e.failed = true,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    pub inline fn ty(e: *Encoder, t: Type) Allocator.Error!Type {
        if (t.base().namedIndex() == null and !t.base().isUnion()) return t;
        if (!(try e.seen.getOrPut(e.scratch, t)).found_existing) {
            try e.event(.held);
            try e.accept(e.typeOf(t));
        }
        return t;
    }
    pub fn call(e: *Encoder, site: C.Call) Allocator.Error!u32 {
        if (site.type_args.len == 1 and @import("generics.zig").privateCheck(e.c.keys.graph.table.sigAt(site.func)) != null) e.failed = true;
        try e.event(.call);
        try e.accept(e.ref(.sig, site.func));
        try e.accept(e.types(site.type_args));
        const loc = site.location() orelse e.args_of;
        try e.put(loc != null);
        if (loc) |l| {
            try e.text(l.file);
            try e.put(l.line);
            try e.put(l.col);
            try e.put(l.in_std);
        }
        return site.func;
    }
    pub fn funcValue(e: *Encoder, f: @FieldType(C.Expr.Kind, "func"), _: Type) Allocator.Error!u32 {
        return e.call(.{ .func = f.func, .type_args = f.type_args, .args = &.{} });
    }
    pub fn observeIndirect(e: *Encoder) Allocator.Error!void {
        try e.event(.indirect);
    }
    pub fn observeCAddress(e: *Encoder, _: []const u8) Allocator.Error!void {
        // Replay does not restore the address or its callback registration.
        e.failed = true;
    }
    pub fn hashed(e: *Encoder) void {
        e.hash = true;
    }
    pub fn tableOf(e: *Encoder, impl: Type, iface: u32) Allocator.Error!u32 {
        try e.event(.table);
        try e.accept(e.typeOf(impl));
        try e.accept(e.ref(.decl, iface));
        return 0;
    }
};

// kstash checksums the bytes and key (including the compiler identity).
// No slice into the reusable read buffer can outlive decode.
const Decoder = struct {
    c: *Cache,
    bytes: []const u8,
    file: *const tables.FileScope,
    start: [*]const u8,
    /// A copy rewritten in this world's positions.
    out: ?[]u8 = null,
    moved: bool = false,
    /// Verification only reads: nothing is replayed.
    dry: bool = false,

    fn get(d: *Decoder, comptime T: type) T {
        defer d.bytes = d.bytes[@sizeOf(T)..];
        return std.mem.bytesToValue(T, d.bytes[0..@sizeOf(T)]);
    }
    fn text(d: *Decoder) []const u8 {
        const n = d.get(u32);
        defer d.bytes = d.bytes[n..];
        return d.bytes[0..n];
    }
    fn ref(d: *Decoder, kind: Ref) Error!u32 {
        const at = d.bytes.ptr - d.start;
        const digest = d.get(fp.Fp);
        const g = d.c.keys.graph;
        if (d.c.world) |w| {
            const recorded = fp.unposition(digest) orelse return error.Uncacheable;
            const v = w.vertex(switch (kind) {
                .decl => .ty,
                .sig => .sig,
                .constant => .constant,
            }, recorded) orelse return error.Uncacheable;
            if (d.out) |out| {
                out[at..][0..@sizeOf(fp.Fp)].* = fp.position(v);
                if (v != recorded) d.moved = true;
            }
            return v - base(g, kind);
        }
        if (g.lib) |lib| if (lib.lookup(digest)) |id| return g.vertex(id) - base(g, kind);
        const v = (d.c.vertices.get(digest) orelse return error.Uncacheable) orelse return error.Uncacheable;
        return v - base(d.c.keys.graph, kind);
    }
    fn refs(d: *Decoder, kind: Ref) Error![]const u32 {
        const out = try d.c.a.alloc(u32, d.get(u32));
        for (out) |*i| i.* = try d.ref(kind);
        return out;
    }
    fn types(d: *Decoder) Error![]const Type {
        const ts = try d.c.a.alloc(Type, d.get(u32));
        for (ts) |*t| t.* = try d.typeOf();
        return ts;
    }
    fn typeOf(d: *Decoder) Error!Type {
        const list = d.c.keys.graph.table.list;
        return switch (d.get(Shape)) {
            .builtin => d.get(Type),
            .named => .ofNamed(try d.ref(.decl)),
            .optional => (try d.typeOf()).optional(),
            .result => Type.errorUnion(try d.typeOf(), try d.typeOf()),
            .array => list.array(d.get(u64), try d.typeOf()),
            .pointer => list.pointer(try d.typeOf()),
            .instance => list.instance(try d.ref(.decl), try d.types()),
            .function => blk: {
                const ret = d.get(bool);
                const modes = try d.c.a.alloc(C.Mode, d.get(u32));
                for (modes) |*m| m.* = @fromBackingInt(@intCast(d.get(u8)));
                break :blk list.function(.{ .modes = modes, .ret = ret }, try d.types());
            },
        };
    }
    fn plan(d: *Decoder, source: bodies.Source, b: *C.Body) Error![]const F.ValueTypeId {
        const a = d.c.a;
        const mode = d.get(F.ValueTypeId.Mode);
        const n = d.get(u32);
        const sig = if (source.root.test_) null else d.c.keys.graph.table.sigAt(source.root.ordinal);
        const values = try a.alloc(F.ValueRow, n);
        b.locals = try a.alloc(C.Local, n);
        for (values, b.locals, source.params[0..n]) |*value, *l, p| {
            value.* = .{ .source = try d.typeOf(), .mode = d.get(F.ValueTypeId.Mode) };
            l.* = .{ .name = p.name.text, .type = value.source, .mutable = false, .by_ref = d.get(bool), .read_only = d.get(bool), .own = d.get(bool) };
        }
        b.facts = try F.boundary(a, source.root, values, .{ .formals = .{ .len = n }, .in_formal = if (sig) |s| s.view else null, .result = .{ .source = if (sig) |s| s.ret orelse .void else .void, .mode = mode } });
        var drops: std.ArrayList(F.ValueTypeId) = .empty;
        while (d.get(bool)) try drops.append(a, .{ .source = try d.typeOf(), .mode = d.get(F.ValueTypeId.Mode) });
        return drops.items;
    }

    fn decode(d: *Decoder, source: bodies.Source) Error!BodyResult {
        const root = source.root;
        const start = source.start;
        const a = d.c.a;
        const prefix = if (d.c.emit) d.text() else null;
        var r: BodyResult = .{ .body = .{ .stmts = &.{}, .locals = &.{} }, .calls = try d.refs(.sig), .types = try d.refs(.decl), .consts = try d.refs(.constant), .names = &.{} };
        const values = try d.refs(.sig);
        const names = try a.alloc(u32, d.get(u32));
        for (names) |*m| m.* = d.file.modules.by_path.get(d.text()) orelse return error.Uncacheable;
        r.names = names;
        for (std.enums.values(Capability)) |cap| if (d.get(bool)) {
            r.lacks.insert(cap);
        };
        if (d.get(bool)) {
            const at = start + d.get(u32);
            r.least_authority = .{ .start = at, .text = d.file.src.text[at..][0..d.get(u32)] };
        }
        const uses = try a.alloc(GenericUse, d.get(u32));
        for (uses) |*use| use.* = .{ .callee = try d.ref(.sig), .args = try d.types(), .callback = d.get(bool) };
        r.generic_uses = uses;
        r.body.formats = try d.types();
        const drops = if (d.c.emit) try d.plan(source, &r.body) else &.{};
        const recipes = try a.alloc(C.Replay.Recipe, if (d.c.emit) d.get(u32) else 0);
        for (recipes) |*recipe| recipe.* = .{ .operation = d.get(@FieldType(C.Replay.Recipe, "operation")), .calls_before = d.get(u32), .ty = try d.typeOf() };
        if (prefix) |bytes| {
            std.debug.assert(d.bytes.len == 0);
            d.bytes = bytes;
        }
        var events: std.ArrayList(Event) = .empty;
        var calls: usize = 0;
        while (d.bytes.len > 0) {
            const tag: std.meta.Tag(Event) = @fromBackingInt(@intCast(d.get(u8)));
            calls += @intFromBool(tag == .call);
            try events.append(d.c.temporary.allocator(), switch (tag) {
                .held => .{ .held = try d.typeOf() },
                .call => .{ .call = .{ .func = try d.ref(.sig), .args = &.{}, .type_args = try d.types(), .loc = if (d.get(bool)) try (C.Loc{ .file = try a.dupe(u8, d.text()), .line = d.get(u32), .col = d.get(u32), .in_std = d.get(bool) }).save(a) else null } },
                .indirect => .indirect,
                .hash => .hash,
                .table => .{ .table = .{ .impl = try d.typeOf(), .iface = try d.ref(.decl) } },
            });
        }
        if (d.dry) return r;
        for (values) |i| d.c.keys.graph.table.function_values[i] = true;
        if (d.c.emit) {
            const id: C.Replay.Id = @fromBackingInt(@intCast(d.c.replay_sources.items.len));
            try d.c.replay_sources.append(a, source);
            try d.c.summaries.put(a, root, .{ .id = id, .drops = drops, .recipes = recipes, .calls = try a.alloc(u32, calls) });
        }
        try d.c.hits.put(d.c.temporary.allocator(), root, events.items);
        d.c.body(root).replayed = true;
        return r;
    }
};
