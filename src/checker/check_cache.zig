//! Development checks and image planning. A hit supplies the body-local uses and the inputs
//! to specialization, not its decisions: reach, instances, marks and warnings
//! are recomputed against this build's other bodies.
const std = @import("std");
const Allocator = std.mem.Allocator;
const store = @import("../body_store.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const diag = @import("../diag.zig");
const F = @import("../facts.zig");
const Root = F.BodyKey.Root;
const bodies = @import("body_replay.zig");
const fp = @import("fingerprints.zig");
const tables = @import("tables.zig");
const BodyResult = @import("declarations.zig").BodyResult;
const GenericUse = @import("generics.zig").GenericUse;
const Capability = @import("types.zig").Capability;
const Error = error{ OutOfMemory, Uncacheable };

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
    vertices: std.AutoHashMapUnmanaged(fp.Fp, ?u32) = .empty,
    hits: std.AutoHashMapUnmanaged(Root, []const Event) = .empty,
    buffer: []u8,
    emit: bool = false,
    // Probes, pending writes and specialization events die with checking;
    // only the image summaries need to survive until translation.
    temporary: @import("../scratch_arena.zig") = .{},
    summaries: std.AutoHashMapUnmanaged(Root, bodies.Summary) = .empty,
    table: tables.Table = undefined,
    pending: std.ArrayList(Entry) = .empty,
    values: std.ArrayList(u8) = .empty,

    const Entry = struct { root: Root, src: *const diag.Source, first: u32, last: u32, len: u32 };

    pub fn init(cache: *Cache, a: Allocator, db: *store.Store, keys: *fp.Keys, emit: bool) !void {
        cache.* = .{ .a = a, .store = db, .keys = keys, .emit = emit, .buffer = undefined };
        errdefer cache.temporary.deinit();
        const tmp = cache.temporary.allocator();
        cache.buffer = try tmp.alloc(u8, store.max_value);
        try cache.vertices.ensureTotalCapacity(tmp, @intCast(keys.graph.fp.len));
        for (keys.graph.fp, 0..) |digest, i| {
            const slot = cache.vertices.getOrPutAssumeCapacity(digest);
            slot.value_ptr.* = if (slot.found_existing) null else @intCast(i);
        }
    }

    fn body(c: *Cache, root: Root) *fp.Body {
        return if (root.test_) &c.keys.tests[root.ordinal] else c.keys.body(root.ordinal);
    }

    fn keyOf(c: *Cache, root: Root) store.Key {
        const key = c.body(root).key;
        if (!c.emit) return key;
        var k = store.KeyBuilder.init(key, "image summary", "1");
        return k.finish();
    }

    fn read(c: *Cache, root: Root, fresh: []const u8) ?[]const u8 {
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

    pub fn lookup(c: *Cache, source: bodies.Source) !?BodyResult {
        if (c.store.verify) return null;
        const bytes = c.read(source.root, &.{}) orelse return null;
        var d: Decoder = .{ .c = c, .bytes = bytes, .file = source.file };
        return d.decode(source) catch |err| switch (err) {
            error.Uncacheable => null,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    pub fn record(c: *Cache, root: Root, file: *const tables.FileScope, start: u32, end: u32, result: BodyResult, values: []const u32, clean: bool, scratch: Allocator) !void {
        const from = c.values.items.len;
        var encoder: Encoder = .{ .c = c, .scratch = scratch, .from = from };
        if (clean and c.body(root).publishable) encoder.encode(file, start, result, values) catch |err| switch (err) {
            error.Uncacheable => c.values.shrinkRetainingCapacity(from),
            error.OutOfMemory => return error.OutOfMemory,
        };
        const bytes = c.values.items[from..];
        // In verify mode check first, then probe, including when the fresh
        // check found a diagnostic or rewrite (no valid summary is empty).
        const hit = c.store.verify and c.read(root, bytes) != null;
        if (hit or bytes.len == 0 or bytes.len > store.max_value) {
            c.values.shrinkRetainingCapacity(from);
            return;
        }
        try c.pending.append(c.temporary.allocator(), .{ .root = root, .src = file.src, .first = file.src.lineCol(start).line, .last = file.src.lineCol(end).line, .len = @intCast(bytes.len) });
    }

    /// Wait for specialization's containment scopes and late diagnostics.
    pub fn publish(c: *Cache, diags: []const diag.Diagnostic) !void {
        if (c.pending.items.len == 0) return;
        const keys = try c.a.alloc(store.Key, c.pending.items.len);
        const lens = try c.a.alloc(u32, keys.len);
        var n: usize = 0;
        var read_at: usize = 0;
        var write_at: usize = 0;
        outer: for (c.pending.items) |e| {
            defer read_at += e.len;
            const b = c.body(e.root);
            if (!b.publishable) continue;
            for (diags) |d| if (d.line >= e.first and d.line <= e.last and std.mem.eql(u8, d.file, e.src.name)) continue :outer;
            keys[n] = c.keyOf(e.root);
            lens[n] = e.len;
            if (write_at != read_at) std.mem.copyForwards(u8, c.values.items[write_at..][0..e.len], c.values.items[read_at..][0..e.len]);
            write_at += e.len;
            n += 1;
        }
        if (n != 0) c.store.putMany(keys[0..n], c.values.items[0..write_at], lens[0..n]);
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

const Encoder = struct {
    c: *Cache,
    scratch: Allocator,
    from: usize,
    args_of: ?C.Loc = null,
    seen: std.AutoHashMapUnmanaged(Type, void) = .empty,
    failed: bool = false,
    hash: bool = false,

    fn put(e: *Encoder, x: anytype) !void {
        try e.c.values.appendSlice(e.c.temporary.allocator(), std.mem.asBytes(&x));
    }
    fn count(e: *Encoder, n: usize) !void {
        try e.put(@as(u32, @intCast(n)));
    }
    fn text(e: *Encoder, s: []const u8) !void {
        try e.count(s.len);
        try e.c.values.appendSlice(e.c.temporary.allocator(), s);
    }
    fn ref(e: *Encoder, kind: Ref, i: u32) Error!void {
        const g = e.c.keys.graph;
        const v = base(g, kind) + i;
        if (v >= g.fp.len or (kind == .decl and i >= g.n_types)) return error.Uncacheable;
        const digest = g.fp[v];
        if (e.c.vertices.get(digest).? == null) return error.Uncacheable;
        try e.put(digest);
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
        if (e.c.values.items.len - e.from > store.max_value) return error.Uncacheable;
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
        // Decline complex image plans before encoding any references.
        if (e.c.emit) {
            // Planning recognizes compiler-supplied library placeholders by
            // their single panic statement, not just their signatures.
            if (file.src.in_std and r.body.stmts.len == 1 and r.body.stmts[0] == .panic) return error.Uncacheable;
            if (!try bodies.simple(r.body)) return error.Uncacheable;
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
        if (e.c.emit) try e.plan(r.body);
        const walk: @import("../instances.zig").Validator(*Encoder) = .{ .arena = e.scratch, .ctx = e };
        _ = try walk.body(r.body);
        if (e.failed) return error.Uncacheable;
        if (e.hash) try e.event(.hash);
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

    fn event(e: *Encoder, tag: std.meta.Tag(Event)) !void {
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
    pub fn ty(e: *Encoder, t: Type) Allocator.Error!Type {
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
        const v = (d.c.vertices.get(d.get(fp.Fp)) orelse return error.Uncacheable) orelse return error.Uncacheable;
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
        const rows = try a.alloc(F.Occurrence, n + 1);
        const values = try a.alloc(F.ValueRow, n);
        b.locals = try a.alloc(C.Local, n);
        rows[0] = .init(.root, n + 1, .root, null);
        for (values, b.locals, source.params[0..n], 0..) |*value, *l, p, i| {
            rows[i + 1] = .init(.root, @intCast(i + 2), .binding, @intCast(i));
            value.* = .{ .source = try d.typeOf(), .mode = d.get(F.ValueTypeId.Mode) };
            value.setPlace(@fromBackingInt(@intCast(i)));
            l.* = .{ .name = p.name.text, .type = value.source, .mutable = false, .by_ref = d.get(bool), .read_only = d.get(bool), .own = d.get(bool) };
        }
        b.facts = try F.store(a, .{ .occurrences = rows, .values = values, .binding_count = n, .signature = .{ .formals = .{ .len = n }, .in_formal = if (sig) |s| s.view else null, .result = .{ .source = if (sig) |s| s.ret orelse .void else .void, .mode = mode } } }, .{ .root = source.root });
        var drops: std.ArrayList(F.ValueTypeId) = .empty;
        while (d.get(bool)) try drops.append(a, .{ .source = try d.typeOf(), .mode = d.get(F.ValueTypeId.Mode) });
        return drops.items;
    }

    fn decode(d: *Decoder, source: bodies.Source) Error!BodyResult {
        const root = source.root;
        const start = source.start;
        const a = d.c.a;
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
        for (values) |i| d.c.keys.graph.table.function_values[i] = true;
        if (d.c.emit) try d.c.summaries.put(a, root, .{ .source = source, .drops = drops, .calls = try a.alloc(u32, calls) });
        try d.c.hits.put(d.c.temporary.allocator(), root, events.items);
        d.c.body(root).replayed = true;
        return r;
    }
};
