//! `KOVA_INTERNAL_RESULT_HASHES=FILE`: sorted, tab-separated results beside their keys.
//! Package worlds report their local keys unless explicitly audited. Audits report fine keys.
//! `check MODULE FILE NAME KEY HASH DIAGS REWRITES`: diagnostics, with places and fixes,
//! and pending rewrites. The image builder adds fragment rows (`driver/fragment_hashes.zig`).
//! `cpu NS FUNCTIONS` times pass-1 fingerprints and keys.
//! `global WARNING` records diagnostics recomputed across bodies, never replayed.
//! `contain READS OUTSIDE` reports the optional declaration-read audit.
//! `world KIND SUMMARIES FRAGMENTS`: a package world (exact, carried or new) and its
//! hits; under verification, the hits compared with fresh results. `store HITS`: hits
//! of the body store's own records, for keys with no package world.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const diag = @import("diag.zig");
const ast = @import("ast.zig");
const fp = @import("checker/fingerprints.zig");
const tables = @import("checker/tables.zig");
const store = @import("body_store.zig");
const C = @import("checked.zig");
const world = @import("checker/world.zig");
const blocks = @import("package_store.zig");
pub const World = @import("world_cache.zig").Cache;

pub const env_name = "KOVA_INTERNAL_RESULT_HASHES";
/// The share of bodies an ordinary build that writes a new package world
/// checks for containment: one in this many.
pub const default_sample = 32;
/// Set too: a build stops once its fragments are hashed, linking and running nothing.
pub const only_env = "KOVA_INTERNAL_RESULT_HASHES_ONLY";
pub const all_env = "KOVA_INTERNAL_RESULT_HASHES_ALL";
pub const prefix_diff_env = "KOVA_INTERNAL_STD_PREFIX_DIFF";
pub const pack_diff_env = "KOVA_INTERNAL_STD_PACK_DIFF";

// The same serial scope as C.Reads.current, including on a fresh stack.
pub var active: ?*State = null;

const Blake3 = std.crypto.hash.Blake3;

pub const State = struct {
    a: Allocator,
    /// Whether the current check observes declaration reads.
    contain: bool = false,
    dumping: bool = false,
    // Compare results, not the keys of two different declaration tables.
    prefix_diff: bool = false,
    body_hit: bool = false,
    only: bool = false,
    reads: u64 = 0,
    outside: u64 = 0,
    std_key: ?store.Key = null,
    keys: ?fp.Keys = null,
    /// The checked-body receipt of the current check, held here because the
    /// keys drop their table once checking ends while containment goes on.
    receipt: ?*@import("checker/body_receipt.zig").Lane = null,
    /// An ordinary check only needs keys and containment for the summaries
    /// it can publish. Explicit containment and verification cover all bodies.
    summaries_only: bool = false,
    store_handle: ?*store.Store = null,
    /// Explicit containment or verification: fine keys and containment on
    /// every body, in an exact world too. Observation alone never sets this.
    audit: bool = false,
    /// An ordinary build that writes a new package world checks the
    /// containment of one body in `sample`, chosen before checking from the
    /// world's root: each new world a different share. Zero: every body.
    sample: u32 = default_sample,
    seed: u64 = 0,
    /// A test control (`KOVA_INTERNAL_CONTAIN_NO_ROOTS=1`): containment takes
    /// each body's key to name none of the package's declarations, so a body
    /// that reads one reads outside its key.
    no_roots: bool = false,
    /// Containment's common set waits for the first body it checks.
    common_pending: bool = false,
    /// The artifact store's package directories.
    heads: ?@import("store.zig").Store = null,
    world: ?*World = null,
    /// With a world: its keys (`keys` itself unless an audit derives fine
    /// keys), and the previous world's keys for what a change carries.
    local: ?*fp.Keys = null,
    carried: ?*fp.Keys = null,
    /// Package world hits of every world this invocation opened, and the
    /// body store's own hits (keys with no world: `--std`, a scan bypass).
    world_hits: u64 = 0,
    /// Every package world this invocation opened, in order (`KOVA_INTERNAL_CACHE_STATS`).
    worlds: std.ArrayList(*World) = .empty,
    store_hits: u64 = 0,
    cache: ?*@import("checker/check_cache.zig").Cache = null,
    files: std.StringHashMapUnmanaged([]const Span) = .empty,
    by_label: std.StringHashMapUnmanaged(store.Key) = .empty,
    /// Formatting precedes checking. Keep its input distinct from the clean
    /// probe for the same body after formatting.
    unformatted: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Pending rewrites by body label.
    rewrites: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    lines: std.ArrayList([]const u8) = .empty,

    pub fn startPackage(s: *State) void {
        s.keys = null;
        s.by_label.clearRetainingCapacity();
        s.files.clearRetainingCapacity();
        s.unformatted.clearRetainingCapacity();
        s.rewrites.clearRetainingCapacity();
    }

    pub fn begin(s: *State, arena: Allocator, table: *const tables.Table, units: []const @import("checker.zig").Unit, files: []const tables.FileScope, options: @import("checker.zig").CheckOptions, linked: ?[]const ?@import("std_pack.zig").Record) !void {
        const now = @import("host/clock.zig").processCpuNs;
        const timing = s.dumping and !s.prefix_diff;
        const start = if (timing) now() else 0;
        try s.closeWorld();
        s.receipt = table.receipt;
        s.world = null;
        s.local = null;
        s.carried = null;
        s.contain = s.audit or s.store_handle != null;
        // Without a store, use the scan's body digests for comparison with
        // a store-backed audit. An audit uses the same inputs with or without a dump.
        const scan = if ((s.audit or s.heads != null or s.store_handle == null) and s.std_key == null) try world.scan(arena, table, options, null) else null;
        if (s.heads != null) if (scan) |found| {
            const package = blocks.Package.init(s.heads.?, s.store_handle.?, found.hint, if (options.emit) .image else .check);
            // A command can check several times (programs under `cmd/`, a
            // retry), each in an arena of its own. The world is published at
            // the next check or the command's end: it lives as long as the state.
            const w = try s.a.create(World);
            w.* = .{ .a = s.a, .exact = false, .package = package, .root = found.root, .snapshot = null, .current = undefined };
            s.world = w;
            try s.worlds.append(s.a, w);
            if (package.open(s.a, found.root)) |snapshot| if (world.Manifest.decode(found.root, snapshot.manifest) != null) {
                w.exact = true;
                w.snapshot = snapshot;
            };
            if (w.exact and !s.audit) {
                // Same root and bytes, same result: no fine key, probe or containment.
                s.keys = try world.keys(try fp.positional(arena, table), table, found);
                s.local = &s.keys.?;
                w.current = World.layout(s.keys.?.graph);
                s.contain = false;
                if (s.dumping) try s.noteSources(table, units);
                return;
            }
            if (!w.exact) w.snapshot = package.open(s.a, null);
        };
        // An ordinary build writing a new world keys by its root and local
        // digests, and contains a sample of bodies by their read roots alone.
        // An audit or a build with no world derives fine keys.
        if (s.world == null or s.audit) {
            s.keys = try fp.build(arena, table, units, files, options.target, s.std_key, s.summaries_only, linked, if (scan) |found| .{ .written = found.written, .tests = found.tests } else null);
        } else {
            s.keys = try fp.lazy(arena, try fp.fingerprints(arena, table, true), table, units, files, s.world.?.root, s.summaries_only);
        }
        const keys = &s.keys.?;
        if (s.world) |w| {
            const found = scan.?;
            const local = try arena.create(fp.Keys);
            local.* = try world.keys(try fp.positional(arena, table), table, found);
            keys.shadow = local;
            s.local = local;
            w.current = World.layout(keys.graph);
            // An audit of an exact world probes it by the local keys. A new
            // world's declarations are what the next change compares by.
            if (!w.exact) {
                const shared = if (keys.index_files == found.files.len) keys.index else null;
                const current = try world.manifest(arena, keys.graph, table, found, shared);
                try w.carry(current);
                if (w.old) |old| {
                    const carried = try arena.create(fp.Keys);
                    carried.* = try world.carried(arena, table, found, old.manifest, current, old.translation, &w.delta);
                    local.shadow = carried;
                    s.carried = carried;
                    if (s.audit) try w.oracle(keys, carried);
                }
            }
        }
        if (timing) try s.lines.append(s.a, try std.fmt.allocPrint(s.a, "cpu\t{d}\t{d}", .{ now() - start, keys.bodies.items.len }));
        s.seed = if (s.sampling()) std.mem.readInt(u64, s.world.?.root[0..8], .little) else 0;
        s.common_pending = s.contain;
        if (s.dumping) try s.noteSources(table, units);
    }

    pub fn reportedKeys(s: *State) *fp.Keys {
        return if (s.audit) &s.keys.? else s.local orelse &s.keys.?;
    }

    fn noteSources(s: *State, table: *const tables.Table, units: []const @import("checker.zig").Unit) !void {
        const keys = &s.keys.?;
        const reported = s.reportedKeys();
        // A diagnostic retry uses all of std; a typed-local retry uses rewritten
        // text. Check hits are probed against the first input, fragments against
        // the module actually emitted. Locate diagnostics on the final source.
        const first = s.by_label.count() == 0;
        s.files.clearRetainingCapacity();
        var i: usize = 0;
        var j: usize = 0;
        for (units) |unit| {
            const ss = try spans(s.a, unit.src, unit.file);
            try s.files.put(s.a, unit.src.name, ss);

            for (ss) |span| {
                const id: Subject = if (span.test_body) b: {
                    defer j += 1;
                    break :b .{ .test_body = j };
                } else b: {
                    defer i += 1;
                    break :b .{ .function = table.written.start + i };
                };
                const l = try label(s.a, unit.src, span.name);
                id.get(keys).label = l;
                if (!first) continue;
                const key = id.get(reported).key;
                const slot = try s.by_label.getOrPut(s.a, l);
                if (slot.found_existing) {
                    var k = store.KeyBuilder.init(slot.value_ptr.*, "overload", "1");
                    k.add(&key);
                    slot.value_ptr.* = k.finish();
                } else slot.value_ptr.* = key;
            }
        }
    }
    /// Whether containment checks a sample of bodies, not all of them: an
    /// ordinary build, writing a package world. Its results carry by fine
    /// key; CI and verification check every body.
    fn sampling(s: *const State) bool {
        return s.sample != 0 and !s.audit and s.world != null;
    }

    /// Chosen before the body is checked, the same for each of its phases.
    fn sampled(s: *const State, id: Subject, body: *const fp.Body) bool {
        if (!s.sampling()) return true;
        const n: u64 = switch (id) {
            .function => |i| i,
            .test_body => |i| i | 1 << 32,
            .recipe => std.mem.readInt(u64, body.key[0..8], .little),
        };
        return std.hash.int(n ^ s.seed) % s.sample == 0;
    }

    /// Publish the package world, and note in a dump what it was and hit.
    pub fn closeWorld(s: *State) !void {
        const w = s.world orelse return;
        if (w.closed) return;
        w.closed = true;
        w.finish();
        const hits = w.hits.get(.summary) + w.hits.get(.fragment);
        s.world_hits += hits;
        if (s.dumping and !s.prefix_diff) try s.lines.append(s.a, try std.fmt.allocPrint(s.a, "world\t{s}\t{d}\t{d}", .{ w.describe(), w.hits.get(.summary), w.hits.get(.fragment) }));
    }

    pub fn write(s: *State, io: Io, path: []const u8) !void {
        // An explicit audit can reach no bodies (for example, a declaration error).
        if ((s.audit or s.contain) and !s.prefix_diff) try s.lines.append(s.a, try std.fmt.allocPrint(s.a, "contain\t{d}\t{d}", .{ s.reads, s.outside }));
        if (s.store_hits != 0 and !s.prefix_diff) try s.lines.append(s.a, try std.fmt.allocPrint(s.a, "store\t{d}", .{s.store_hits}));
        std.mem.sort([]const u8, s.lines.items, {}, less);
        var out: Io.Writer.Allocating = .init(s.a);
        // Hit rates may differ. Keep evidence of reuse separate from the results.
        if (s.body_hit) try out.writer.writeAll("body-hit\n");
        for (s.lines.items) |l| try out.writer.print("{s}\n", .{l});
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
    }
};

pub const Subject = union(enum) {
    function: usize,
    test_body: usize,
    recipe: *fp.Body,

    fn get(id: Subject, keys: *const fp.Keys) *fp.Body {
        return switch (id) {
            .function => |i| keys.body(i),
            .test_body => |i| &keys.tests[i],
            .recipe => |b| b,
        };
    }
};

/// Checking a deferred template can interrupt specialization. Stack the scopes
/// and keep indices, not pointers into the growing list of instances.
pub fn watch(id: Subject, phase: []const u8) !?*Scope {
    return watchReads(active orelse return null, id, phase);
}

pub fn watchReads(s: *State, id: Subject, phase: []const u8) !?*Scope {
    if (!s.contain) return null;
    const k = &s.keys.?;
    const g = k.graph;
    const body = id.get(k);
    // An ordinary check never republishes a hit, and checks a sample. A
    // nested visit must still suspend the caller's observation while it uses
    // another body's inputs.
    if ((s.summaries_only and (body.replayed or !body.publishable)) or !s.sampled(id, body)) {
        if (s.receipt != null) try noteContainment(s, id, phase, if (s.sampled(id, body)) "unneeded" else "not-sampled");
        const previous = C.Reads.current orelse return null;
        const paused = try g.arena.create(Scope);
        paused.* = .{ .s = s, .id = id, .phase = phase, .previous = previous, .hook = undefined };
        C.Reads.current = null;
        return paused;
    }
    if (s.common_pending) {
        try k.initCommon();
        s.common_pending = false;
    }
    if (!s.no_roots) try k.ensureRoots(body);
    const scope = try g.arena.create(Scope);
    scope.* = .{
        .s = s,
        .id = id,
        .phase = phase,
        .previous = C.Reads.current,
        .hook = .{
            .set = if (s.no_roots) k.common else try body.readSet(k),
            .n_types = g.n_types,
            .n_sigs = g.n_sigs,
            .fallback = Scope.fallback,
            .proofs = &k.proofs,
        },
    };
    if (C.Reads.cross_check) scope.hook.eager = try eagerSet(k, if (s.no_roots) &.{} else body.roots);
    C.Reads.current = &scope.hook;
    return scope;
}

/// A containment decision for the checked-body receipt.
fn noteContainment(s: *const State, id: Subject, phase: []const u8, outcome: []const u8) !void {
    const l = s.receipt orelse return;
    const root: C.facts.BodyKey.Root = switch (id) {
        .function => |i| .{ .ordinal = @intCast(i) },
        .test_body => |i| .{ .ordinal = @intCast(i), .test_ = true },
        .recipe => return,
    };
    try l.cache(s.keys.?.graph.table, root, "contain", phase, outcome);
}

/// Debug containment uses a separate walk, marking on pop, for every scope.
fn eagerSet(k: *const fp.Keys, roots: []const u32) !std.DynamicBitSetUnmanaged {
    const g = k.graph;
    var set = try std.DynamicBitSetUnmanaged.initEmpty(g.arena, g.fp.len);
    const scratch = @import("arena_backing.zig").allocator;
    var pending: std.ArrayList(u32) = .empty;
    defer pending.deinit(scratch);
    try pending.appendSlice(scratch, roots);
    while (pending.pop()) |v| {
        if (set.isSet(v)) continue;
        set.set(v);
        try pending.appendSlice(scratch, g.deps(v));
    }
    set.setUnion(k.common);
    return set;
}

/// A check can complete a parser error, or specialization can report the
/// same error on several visits. In neither case does counting new entries
/// in the body's diagnostic list reliably identify the diagnostic result.
pub fn noteDiagnostic() !void {
    const hook = C.Reads.current orelse return;
    const scope: *Scope = @fieldParentPtr("hook", hook);
    try scope.diagnosed();
}

pub const Scope = struct {
    hook: C.Reads,
    /// Debug: set on the copy that walks the eager reference graph, to the hook of the
    /// scope it checks, which marks the copy's proofs in their own table.
    reference: ?*const C.Reads = null,
    previous: ?*C.Reads,
    s: *State,
    id: Subject,
    phase: []const u8,
    diagnostic_only: u64 = 0,
    diagnosed_body: bool = false,
    missed: u64 = 0,
    first_kind: C.Reads.Kind = undefined,
    first_index: ?usize = null,

    /// Test both possible results against their own inputs. A clean check
    /// may not rely on the diagnostic context, even on the error-only retry.
    /// Keep the original probe in by_label: the differential must still catch
    /// a clean hit on one side that would hide an error on the other.
    pub fn diagnosed(w: *Scope) !void {
        const s = w.s;
        const k = &s.keys.?;
        w.reject();
        if (!w.diagnosed_body) try noteContainment(s, w.id, w.phase, "diagnosed");
        w.diagnosed_body = true;
        if (s.audit and s.dumping and !s.prefix_diff) {
            const probe = w.id.get(k).key;
            const key = k.diagnosticKey(probe);
            try s.lines.append(s.a, try std.fmt.allocPrint(s.a, "diagnostic\t{x}\t{x}\t{d}", .{ &probe, &key, w.diagnostic_only }));
        }
    }

    pub fn reject(w: *Scope) void {
        w.id.get(&w.s.keys.?).publishable = false;
    }

    pub fn end(w: *Scope) void {
        const paused = C.Reads.current == null;
        C.Reads.current = w.previous;
        if (paused) return;
        w.s.reads += w.hook.count;
        // Only the diagnostic result includes the whole pass-1 table.
        if (!w.diagnosed_body) w.missed += w.diagnostic_only;
        // An observation that can't be recorded leaves the receipt incomplete.
        noteContainment(w.s, w.id, w.phase, if (w.missed == 0) "inside" else "outside") catch if (w.s.receipt) |l| {
            l.cache_failed = true;
        };
        if (w.missed == 0) return;
        const s = w.s;
        const body = w.id.get(&s.keys.?);
        if (s.audit and s.outside < 100) std.debug.print("outside {s} {t}: {t} {?d} ({d} reads)\n", .{ w.phase, w.id, w.first_kind, w.first_index, w.missed });
        s.outside += w.missed;
        w.reject();
        if (body.label) |l| _ = s.by_label.remove(l);
    }

    fn fallback(hook: *C.Reads, kind: C.Reads.Kind, index: usize) void {
        const w: *Scope = @fieldParentPtr("hook", hook);
        // The audit itself inspects the type construction through the same accessors.
        C.Reads.current = null;
        defer C.Reads.current = hook;
        // Debug sends proof hits here too, to compare them with the eager walk.
        const accepted = index != C.Reads.scan and ((C.Reads.cross_check and hook.proved(kind, index)) or w.accepts(kind, index));
        if (C.Reads.cross_check) {
            var eager = w.*;
            eager.reference = hook;
            eager.hook.set = hook.eager;
            eager.hook.proofs = &w.s.keys.?.reference_proofs;
            const expected = index != C.Reads.scan and (eager.hook.covers(kind, index) or eager.constructed(kind, index));
            if (accepted != expected) std.debug.panic("{s}: {t} {d} accepted: lazy {}, eager {}", .{ w.phase, kind, index, accepted, expected });
        }
        if (accepted) return;
        if (w.missed + w.diagnostic_only == 0) {
            w.first_kind = kind;
            w.first_index = if (index == C.Reads.scan) null else index;
        }
        // Test the other key too. Scans of signatures, types and constants
        // can supply suggestions. No diagnostic key covers other bodies.
        switch (kind) {
            .info, .sig, .constant => w.diagnostic_only += 1,
            .function, .decl => w.missed += 1,
        }
    }

    fn accepts(w: *const Scope, kind: C.Reads.Kind, index: usize) bool {
        if (w.constructed(kind, index)) return true;
        if (w.s.no_roots) return false;
        const k = &w.s.keys.?;
        const body = w.id.get(k);
        if (body.expanded) return false;
        body.expand(k);
        return w.hook.covers(kind, index) or w.constructed(kind, index);
    }

    fn constructed(w: *const Scope, kind: C.Reads.Kind, i: usize) bool {
        const k = &w.s.keys.?;
        const g = k.graph;
        if (w.reference != null and w.proved(kind, i)) return true;
        return switch (kind) {
            .constant, .sig => false,
            .function => blk: {
                if (i < g.n_sigs) return false;
                if (w.id == .function and w.id.function == i) return true;
                const b = k.body(i);
                const generic = b.instance_of orelse return false;
                if (!w.hook.set.isSet(g.n_types + generic) or !w.contains(b.arguments)) return false;
                w.remember(.function, i);
                break :blk true;
            },
            .decl => blk: {
                if (!w.contains(k.typeRoots(i) catch return false)) return false;
                w.remember(.decl, i);
                break :blk true;
            },
            .info => w.info(i),
        };
    }

    fn contains(w: *const Scope, roots: []const u32) bool {
        for (roots) |v| if (!w.hook.set.isSet(v)) return false;
        return true;
    }

    fn info(w: *const Scope, i: usize) bool {
        const k = &w.s.keys.?;
        const g = k.graph;
        if (i < g.n_types and w.hook.set.isSet(i)) return true;
        // Only memoize successful checks of published rows. A private index
        // can be reused; a different scope (even a nested one) has its own
        // arena-allocated hook and must prove the construction for itself.
        if (w.proved(.info, i)) return true;
        const infos = g.table.types();
        if (i >= infos.len) return true;
        if (!w.validConstruction(tables.infoAt(infos, i), i)) return false;
        w.remember(.info, i);
        return true;
    }

    /// Each walk's proofs share one table, each marked with its scope's hook: the
    /// lazy walk's, and in Debug the reference walk's, kept apart so the cross-check
    /// never accepts what only the walk it checks proved. A scope's reference set
    /// never changes, so its own proofs stay good for as long as it lasts.
    fn proved(w: *const Scope, kind: C.Reads.Kind, i: usize) bool {
        const own = w.reference orelse return w.hook.proved(kind, i);
        if (kind == .sig or kind == .constant) return false;
        const rows = w.hook.proofs.get(kind).items;
        return i < rows.len and rows[i] == own;
    }

    fn remember(w: *const Scope, comptime kind: C.Reads.Kind, i: usize) void {
        const rows = w.hook.proofs.getPtr(kind);
        if (i >= rows.items.len) {
            rows.appendNTimes(w.s.keys.?.graph.arena, null, i + 1 - rows.items.len) catch return;
        }
        rows.items[i] = w.reference orelse &w.hook;
    }

    fn validConstruction(w: *const Scope, t: *const @import("checker/types.zig").TypeInfo, i: usize) bool {
        const g = w.s.keys.?.graph;
        if (t.c_record) |record| if (record.export_fn) |callback| return w.argument(callback.func);
        const d = t.decl(@intCast(i));
        if (d == i) return i >= g.n_types and (t.pointer or t.array != null or t.func != null or (t.param and t.line == 0) or t.identity_header != null);
        if (!w.info(d)) return false;
        for (t.args) |arg| if (!w.argument(arg)) return false;
        return true;
    }

    fn argument(w: *const Scope, t: C.Type) bool {
        if (t.isOptional()) return w.argument(t.item());
        if (t.isUnion()) return w.argument(t.unionValue()) and w.argument(t.unionError());
        return if (t.namedIndex()) |i| w.info(i) else true;
    }
};

fn less(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

pub fn digest(h: *Blake3) [8]u8 {
    var full: [32]u8 = undefined;
    h.final(&full);
    return full[0..8].*;
}

fn label(a: Allocator, src: *const diag.Source, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}\t{s}\t{s}", .{ if (src.module.len == 0) "-" else src.module, src.name, name });
}

/// A source-level function label for the result dump.
pub fn funcName(a: Allocator, f: ast.Fn) ![]const u8 {
    return if (f.owner) |o| try std.fmt.allocPrint(a, "{s}.{s}", .{ o.text, f.name.text }) else f.name.text;
}

const Span = struct { name: []const u8, first: u32, last: u32, start: u32, end: u32, test_body: bool = false };

fn spans(a: Allocator, src: *const diag.Source, file: ast.File) ![]Span {
    var out: std.ArrayList(Span) = .empty;
    for (file.decls) |d| switch (d) {
        .func => |f| {
            const start = if (f.marks.len > 0) @min(f.start, f.marks[0].start) else f.start;
            try out.append(a, .{ .name = try funcName(a, f), .first = src.lineCol(start).line, .last = src.lineCol(f.end).line, .start = start, .end = f.end });
        },
        .@"test" => |t| {
            const start = if (t.marks.len > 0) @min(t.start, t.marks[0].start) else t.start;
            try out.append(a, .{ .test_body = true, .name = t.name, .first = src.lineCol(start).line, .last = src.lineCol(t.end).line, .start = start, .end = t.end });
        },
        else => {},
    };
    return out.items;
}

fn bodyAt(ss: []const Span, offset: u32) ?Span {
    for (ss) |x| if (offset >= x.start and offset <= x.end) return x;
    return null;
}

fn addRewrite(s: *State, l: []const u8, text: []const u8) !void {
    const slot = try s.rewrites.getOrPut(s.a, l);
    if (!slot.found_existing) slot.value_ptr.* = .empty;
    try slot.value_ptr.append(s.a, text);
}

/// Typed-local insertions a development build has pending in `src`.
pub fn noteTyped(src: *const diag.Source, pieces: []const diag.Piece) !void {
    const s = active orelse return;
    const ss = s.files.get(src.name) orelse return;
    for (pieces) |p| {
        const at = bodyAt(ss, p.start);
        const l = try label(s.a, src, if (at) |b| b.name else "#decls");
        const rel = if (at) |b| p.start - b.start else p.start;
        try addRewrite(s, l, try std.fmt.allocPrint(s.a, "typed {d} {d} {s}", .{ rel, p.end - p.start, p.text }));
    }
}

/// A file the formatter rewrites: each body whose text it changes.
pub fn noteFormatted(old: *const diag.Source, old_file: ast.File, new: *const diag.Source, new_file: ast.File) !void {
    const s = active orelse return;
    if (!s.dumping) return;
    const before = try spans(s.a, old, old_file);
    const after = try spans(s.a, new, new_file);
    for (after) |b| {
        const input = for (before) |x| {
            if (std.mem.eql(u8, x.name, b.name)) break old.text[x.start..x.end];
        } else "";
        const output = new.text[b.start..b.end];
        if (std.mem.eql(u8, input, output)) continue;
        const l = try label(s.a, new, b.name);
        try s.unformatted.put(s.a, l, input);
        try addRewrite(s, l, try std.fmt.allocPrint(s.a, "format {s}", .{output}));
    }
    try addRewrite(s, try label(s.a, new, "#decls"), "format file");
}

/// The diagnostics of a check, each to the body it is in.
pub fn noteChecked(diags: []const diag.Diagnostic, files: []const *const diag.Source, comptime globalWarning: fn ([]const u8) bool) !void {
    const s = active orelse return;

    if (!s.dumping) return;
    if (s.prefix_diff) {
        // The rendered diagnostics don't show the exact replacement ranges. Include
        // declaration errors and global warnings, even when no body has a key.
        for (diags, 0..) |d, i| {
            for (d.edit, 0..) |piece, j| try s.lines.append(s.a, try std.fmt.allocPrint(s.a, "edit\t{d}:{d}\t{s}\t{d}-{d}\t{x}", .{ i, j, piece.file orelse d.file, piece.start, piece.end, piece.text }));
        }
        for (s.rewrites.keys(), s.rewrites.values()) |label_text, list| {
            for (list.items) |text| try s.lines.append(s.a, try std.fmt.allocPrint(s.a, "rewrite\t{s}\t{x}", .{ label_text, text }));
        }
        return;
    }
    var hashes: std.StringArrayHashMapUnmanaged(struct { h: Blake3, n: u32 = 0 }) = .empty;
    const all = try s.a.alloc([]const Span, files.len);
    for (files, all) |src, *ss| {
        ss.* = s.files.get(src.name) orelse &.{};
        for (ss.*) |b| try hashes.put(s.a, try label(s.a, src, b.name), .{ .h = .init(.{}) });
        try hashes.put(s.a, try label(s.a, src, "#decls"), .{ .h = .init(.{}) });
    }
    for (diags) |d| {
        if (d.warning and globalWarning(d.name)) {
            try s.lines.append(s.a, try std.fmt.allocPrint(s.a, "global\t{s}", .{d.name}));
            continue;
        }
        const k = for (files, 0..) |src, k| {
            if (std.mem.eql(u8, src.name, d.file)) break k;
        } else null;
        const l = if (k) |i| l: {
            const b = for (all[i]) |x| {
                if (d.line >= x.first and d.line <= x.last) break x.name;
            } else "#decls";
            break :l try label(s.a, files[i], b);
        } else try std.fmt.allocPrint(s.a, "?\t{s}\t#unattributed", .{d.file});
        const slot = try hashes.getOrPut(s.a, l);
        if (!slot.found_existing) slot.value_ptr.* = .{ .h = .init(.{}) };
        const e = slot.value_ptr;
        e.n += 1;
        var text: Io.Writer.Allocating = .init(s.a);
        const w = &text.writer;
        try w.print("{s}|{}|{d}:{d}|{s}|{s}|{s}|{s}|{s}", .{ d.name, d.warning, d.line, d.col, d.message, d.fix orelse "", d.detail orelse "", d.unreached orelse "", d.line_text });
        for (d.edit) |p| try w.print("|{d}-{d}:{s}:{s}", .{ p.start, p.end, p.file orelse "", p.text });
        e.h.update(text.written());
        e.h.update(&.{0});
    }
    var it = hashes.iterator();
    while (it.next()) |e| {
        const pending = s.rewrites.get(e.key_ptr.*);
        if (pending) |list| for (list.items) |r| {
            e.value_ptr.h.update("rewrite|");
            e.value_ptr.h.update(r);
            e.value_ptr.h.update(&.{0});
        };
        var key = s.by_label.get(e.key_ptr.*) orelse continue;
        if (s.unformatted.get(e.key_ptr.*)) |input| {
            var probe = store.KeyBuilder.init(key, "before formatting", "1");
            probe.add(input);
            key = probe.finish();
        }
        try s.lines.append(s.a, try std.fmt.allocPrint(s.a, "check\t{s}\t{x}\t{x}\t{d}\t{d}", .{ e.key_ptr.*, &key, &digest(&e.value_ptr.h), e.value_ptr.n, if (pending) |list| list.items.len else 0 }));
    }
}

pub fn recipeKey(keys: *const fp.Keys, args: []const C.Type) !fp.Body {
    var roots: std.ArrayList(u32) = .empty;
    if (keys.later != null) {
        // Containment's keys: the roots, and a cheap name for sampling.
        for (args) |arg| try keys.argument(null, arg, &roots);
        var h: @import("store.zig").BodyHash = .init(.{});
        h.update(std.mem.sliceAsBytes(roots.items));
        for (args) |arg| h.update(std.mem.asBytes(&@backingInt(arg)));
        return .{ .key = h.finalResult(), .roots = roots.items };
    }
    var b = store.KeyBuilder.init(keys.base, "recipe", "1");
    for (args) |arg| try keys.argument(&b, arg, &roots);
    return .{ .key = b.finish(), .roots = roots.items };
}
