//! Checked-body observations. No table IDs or pointers cross the receipt boundary.
const std = @import("std");
const C = @import("../checked.zig");
const F = @import("../checked.zig").facts;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const checker = @import("../checker.zig");
const tables = @import("tables.zig");
const identity = @import("body_identity.zig");
const A = std.mem.Allocator;
const Error = A.Error;
const Writer = std.Io.Writer;
const Blake3 = std.crypto.hash.Blake3;
const Digest = [16]u8;
const Root = F.BodyKey.Root;

pub const env_name = "KOVA_INTERNAL_CHECKED_BODIES";
pub var active: ?*Dump = null;

pub const Status = enum { deferred, bodyless, incomplete, checked, validated, specialized, summary, replayed, linked, refused };
pub const EventKind = enum { discover, resolve, publish, replay, types_published };
pub const Outcome = enum { discovered, linked, walked, cached, refused, published, reconstructed };
const Event = struct { key: []const u8, kind: EventKind, outcome: Outcome, hash: ?Digest };
const Role = enum { function, iterator, hoisted, writable, test_body, closure, generated };
const Span = [2]u32;

pub const File = struct {
    package: []const u8,
    path: []const u8,

    fn of(src: *const diag.Source) File {
        if (src.in_std) return .{ .package = "std", .path = if (std.mem.startsWith(u8, src.name, "std/")) src.name[4..] else src.name };
        return .{ .package = "root", .path = src.package_path orelse src.name };
    }

    fn logical(src: *const diag.Source, a: A, packages: tables.PackageRows) Error!File {
        var file = of(src);
        if (!src.in_std) if (packages.get(src.package)) |p| {
            if (p.dep) file.package = try std.fmt.allocPrint(a, "dep:{s}@{s}", .{ p.name, p.version });
        };
        return file;
    }
};

pub const Origin = struct {
    file: File,
    span: Span,
    role: Role,
    lexical: []const u8 = "",
    template: bool = false,

    fn key(o: Origin, a: A, arguments: ?[]const u8) Error![]const u8 {
        const tag: []const u8 = if (arguments != null) "concrete" else if (o.template) "template" else "ordinary";
        return std.fmt.allocPrint(a, "{x}\t{x}\t{d}\t{d}\t{t}{s}\t{s}{x}", .{ o.file.package, o.file.path, o.span[0], o.span[1], o.role, o.lexical, tag, arguments orelse "" });
    }

    fn nested(o: Origin, a: A, prev_anons: []const C.Anon, span: Span) Error!Origin {
        var child = o;
        child.span = span;
        child.role = .closure;
        child.lexical = try std.fmt.allocPrint(a, "/{t}{s}/{d}:{d}", .{ o.role, o.lexical, o.span[0], o.span[1] });
        // Recovered/generated siblings may have exactly the same origin.
        var sibling: usize = 0;
        for (prev_anons) |prev| sibling += @intFromBool(std.meta.eql(prev.span, child.span));
        if (sibling != 0) child.lexical = try std.fmt.allocPrint(a, "{s}/{d}", .{ child.lexical, sibling });
        return child;
    }

    fn function(src: *const diag.Source, a: A, f: ast.Fn, sig: tables.Signature, file: File) Error!Origin {
        return .{
            .file = file,
            .span = bounded(src, f.start, f.end),
            .role = if (sig.twin) .writable else if (f.local != null) .hoisted else if (f.iterator) .iterator else .function,
            .lexical = if (f.local) |l| if (l.around) |at| try std.fmt.allocPrint(a, "/{d}", .{at}) else "/test" else "",
            .template = sig.type_params.len != 0,
        };
    }
};

fn bounded(src: *const diag.Source, start: u32, end: u32) Span {
    const close: u32 = @intCast(@min(src.text.len, @as(u64, end) + 1));
    return .{ @min(start, close), close };
}

const Payload = struct { types: Digest, nodes: Digest, occurrences: ?Digest, edges: Digest, facts: ?Digest };
const Row = struct {
    status: Status = .deferred,
    needs_observation: bool = false,
    observed: bool = false,
    data: ?Payload = null,
    edits: ?Digest = null,
    specialization_edits: ?Digest = null,

    fn editHash(row: Row) ?Digest {
        if (row.specialization_edits) |extra| {
            const first = row.edits orelse return extra;
            var h: Blake3 = .init(.{});
            h.update(&first);
            h.update(&extra);
            return digest(&h);
        }
        return row.edits;
    }
};

pub const Dump = struct {
    a: A,
    lanes: std.ArrayList(*Lane) = .empty,

    pub fn begin(d: *Dump, table: *const tables.Table, units: []const checker.Unit, options: checker.CheckOptions) Error!*Lane {
        const lane = try d.a.create(Lane);
        lane.* = .{
            .a = d.a,
            .mode = try std.fmt.allocPrint(d.a, "{f}\t{t}\t{}\t{t}\t{}", .{ options.target, options.purpose, options.emit, options.main_roots, options.every }),
        };
        try d.lanes.append(d.a, lane);
        var snapshot: Blake3 = .init(.{});
        try lane.seed(table, units, &snapshot);
        lane.snapshot = digest(&snapshot);
        return lane;
    }

    pub fn write(d: *Dump, io: std.Io, path: []const u8) !void {
        var out: Writer.Allocating = .init(d.a);
        const w = &out.writer;
        try w.writeAll("checked-bodies\t3\n");
        for (d.lanes.items, 0..) |lane, i| {
            const keys = try d.a.dupe([]const u8, lane.rows.keys());
            std.mem.sort([]const u8, keys, {}, less);
            var trees: usize = 0;
            var missing_bodies: usize = 0;
            for (lane.rows.values()) |row| {
                trees += @intFromBool(row.data != null);
                missing_bodies += @intFromBool(row.needs_observation and !row.observed);
            }
            try w.print("lane\t{d}\t{s}\t{x}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\n", .{ i, lane.mode, &lane.snapshot, keys.len, trees, keys.len - trees, lane.duplicates, lane.unkeyed, missing_bodies, lane.admissions.items.len, lane.admissions.items.len - lane.events.items.len });
            for (keys) |key| {
                const row = lane.rows.get(key).?;
                try w.print("body\t{d}\t{s}\t{t}", .{ i, key, row.status });
                if (row.data) |p| {
                    try w.print("\t{x}\t{x}", .{ &p.types, &p.nodes });
                    try writeDigest(w, p.occurrences);
                    try w.print("\t{x}", .{&p.edges});
                    try writeDigest(w, p.facts);
                } else try w.writeAll("\t-\t-\t-\t-\t-");
                try writeDigest(w, row.editHash());
                try w.writeByte('\n');
            }
            for (lane.events.items, 0..) |event, seq| {
                try w.print("event\t{d}\t{d}\t{s}\t{t}\t{t}", .{ i, seq, event.key, event.kind, event.outcome });
                try writeDigest(w, event.hash);
                try w.writeByte('\n');
            }
            if (lane.cache_failed) return error.OutOfMemory;
            if (lane.cache_world) |world| try w.print("world\t{d}\t{s}\n", .{ i, world });
            for (lane.cache_events.items, 0..) |event, seq| {
                try w.print("cache\t{d}\t{d}\t", .{ i, seq });
                if (event.key) |key| try w.writeAll(key) else if (lane.origins.get(@bitCast(event.root))) |o| try w.writeAll(try o.key(d.a, null)) else try w.writeAll("-\t-\t0\t0\t-\t-");
                try w.print("\t{s}{s}{s}\t{s}\n", .{ event.step, if (event.phase.len != 0) ":" else "", event.phase, event.outcome });
            }
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
    }
};

fn writeDigest(w: *Writer, hash: ?Digest) Writer.Error!void {
    if (hash) |value| try w.print("\t{x}", .{&value}) else try w.writeAll("\t-");
}

fn less(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

pub const Lane = struct {
    a: A,
    mode: []const u8 = "",
    keys_only: bool = false,
    snapshot: Digest = undefined,
    duplicates: usize = 0,
    unkeyed: usize = 0,
    admissions: std.ArrayList(Expected) = .empty,
    events: std.ArrayList(Event) = .empty,
    /// The summary store's package world (`exact`, `carried`, `new`), or
    /// `store` without one; null if this check has no summary store.
    cache_world: ?[]const u8 = null,
    /// Summary-store and containment decisions in the order they're made.
    /// Keys are resolved when written: a decision never adds a body row.
    cache_events: std.ArrayList(CacheEvent) = .empty,
    /// A decision made where no error can return was lost: no receipt.
    cache_failed: bool = false,
    closure_parent: ?Origin = null,
    closure_edits: std.HashMapUnmanaged(F.BodyKey, Digest, EditKey, 80) = .empty,
    origins: std.AutoHashMapUnmanaged(u32, Origin) = .empty,
    rows: std.StringArrayHashMapUnmanaged(Row) = .empty,
    // Positions are joins inside this check only. The receipt uses their symbolic targets.
    instances: std.AutoHashMapUnmanaged(u32, Instance) = .empty,
    std_asts: std.AutoHashMapUnmanaged(*const diag.Source, ast.File) = .empty,

    const Instance = struct { root: u32, args: []const C.Type };
    const EditKey = struct {
        pub fn hash(_: @This(), key: F.BodyKey) u64 {
            return key.hash();
        }

        pub fn eql(_: @This(), a: F.BodyKey, b: F.BodyKey) bool {
            return a.eql(b);
        }
    };

    pub fn closureEdits(l: *Lane, table: *const tables.Table, key: F.BodyKey, edits: []const diag.Diagnostic, typed: ?TypedEdits) Error!void {
        if (try editDigest(table, l.a, edits, typed)) |hash| {
            try l.closure_edits.put(l.a, key, hash);
        } else {
            // A rejected closure can leave this ordinal for a later sibling.
            _ = l.closure_edits.remove(key);
        }
    }

    fn seed(lane: *Lane, table: *const tables.Table, units: []const checker.Unit, snapshot: ?*Blake3) Error!void {
        var i = table.written.start;
        var j: u31 = 0;
        for (units) |unit| {
            const src = unit.src;
            const file = try File.logical(src, lane.a, table.list.packages);
            if (snapshot) |h| {
                bytes(h, file.package);
                bytes(h, file.path);
                bytes(h, src.text);
            }
            for (unit.file.decls) |decl| switch (decl) {
                .func => |f| {
                    const root: Root = .{ .ordinal = @intCast(i) };
                    i += 1;
                    const o = try Origin.function(src, lane.a, f, table.sigAt(root.ordinal).*, file);
                    try lane.expect(root, o, if (f.bodyless) .bodyless else if (f.body_incomplete) .incomplete else .deferred);
                },
                .@"test" => |t| {
                    try lane.expect(.{ .ordinal = j, .test_ = true }, .{ .file = file, .span = bounded(src, t.start, t.end), .role = .test_body }, if (t.body_incomplete) .incomplete else .deferred);
                    j += 1;
                },
                else => {},
            };
        }
    }

    fn expect(l: *Lane, root: Root, o: Origin, initial: Status) Error!void {
        try l.origins.put(l.a, @bitCast(root), o);
        if (l.keys_only) return;
        const key = try o.key(l.a, null);
        const slot = try l.rows.getOrPut(l.a, key);
        if (slot.found_existing) {
            l.duplicates += 1;
        } else slot.value_ptr.* = .{ .status = initial };
    }

    fn origin(l: *Lane, table: *const tables.Table, root: Root) Error!?Origin {
        if (l.origins.get(@bitCast(root))) |o| return o;
        if (root.test_) return null;
        const sig = table.sigAt(root.ordinal).*;
        if (sig.written) {
            const info = table.typeAt(sig.owner.?);
            const wire = info.wire orelse return null;
            const end = switch (wire.decl.*) {
                .@"struct" => |s| s.end,
                .@"enum" => |e| e.end,
                else => unreachable,
            };
            const o: Origin = .{ .file = try File.logical(sig.src, l.a, table.list.packages), .span = bounded(sig.src, info.decl_start, end), .role = .generated, .lexical = try std.fmt.allocPrint(l.a, "/{s}", .{sig.short}), .template = sig.type_params.len != 0 };
            try l.expect(root, o, .deferred);
            return o;
        }
        // A carried library preserves its source and signatures, not its AST.
        if (!sig.src.in_std or sig.kind != .declared) return null;
        const slot = try l.std_asts.getOrPut(l.a, sig.src);
        if (!slot.found_existing) {
            var ignored: diag.List = .{ .arena = l.a };
            slot.value_ptr.* = @import("../parser.zig").parseStd(l.a, sig.src, &ignored) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => .{ .imports = &.{}, .decls = &.{} },
            };
        }
        for (slot.value_ptr.decls) |decl| if (decl == .func and decl.func.name.start == sig.name_start) {
            const o = try Origin.function(sig.src, l.a, decl.func, sig, try File.logical(sig.src, l.a, table.list.packages));
            try l.expect(root, o, .deferred);
            return o;
        };
        return null;
    }

    pub const CacheEvent = struct { root: Root, key: ?[]const u8, step: []const u8, phase: []const u8, outcome: []const u8 };

    /// A summary-store or containment decision. The key is the body's own,
    /// an instance's with its type arguments; without a source origin yet,
    /// the one the body has when the receipt is written.
    pub fn cache(l: *Lane, table: *const tables.Table, root: Root, step: []const u8, phase: []const u8, outcome: []const u8) Error!void {
        const previous = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = previous;
        const key: ?[]const u8 = if (l.origins.get(@bitCast(root))) |o|
            try o.key(l.a, null)
        else if (root.test_) null else if (l.instances.get(root.ordinal)) |inst|
            if (l.origins.get(@bitCast(Root{ .ordinal = @intCast(inst.root) }))) |o| try o.key(l.a, try typeArguments(l.a, table, inst.args)) else null
        else
            null;
        try l.cache_events.append(l.a, .{ .root = root, .key = key, .step = step, .phase = phase, .outcome = outcome });
    }

    pub const Admission = enum(usize) { _ };
    const Expected = struct { key: []const u8, kind: EventKind, seen: bool = false };

    pub fn admit(l: *Lane, table: *const tables.Table, root: Root, args: ?[]const C.Type, kind: EventKind) Error!?Admission {
        const key = try l.bodyKey(table, root, args) orelse return null;
        return try l.expectEvent(key, kind);
    }

    fn expectEvent(l: *Lane, key: []const u8, kind: EventKind) Error!Admission {
        const id: Admission = @fromBackingInt(l.admissions.items.len);
        try l.admissions.append(l.a, .{ .key = key, .kind = kind });
        return id;
    }

    pub fn closureOrigin(l: *Lane, table: *const tables.Table, root: Root, enclosing: ?Origin, prior: []const C.Anon, span: Span) Error!?Origin {
        const previous = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = previous;
        const parent = enclosing orelse (try l.origin(table, root) orelse return null);
        return try parent.nested(l.a, prior, span);
    }

    pub fn admitClosure(l: *Lane) Error!?Admission {
        const o = l.closure_parent orelse return null;
        return try l.expectEvent(try o.key(l.a, null), .publish);
    }

    pub fn observe(l: *Lane, admission: ?Admission, outcome: Outcome, hash: ?Digest) Error!void {
        const entry = &l.admissions.items[@backingInt(admission orelse return)];
        if (entry.seen) {
            l.duplicates += 1;
            return;
        }
        try l.events.append(l.a, .{ .key = entry.key, .kind = entry.kind, .outcome = outcome, .hash = hash });
        entry.seen = true;
    }

    fn bodyKey(l: *Lane, table: *const tables.Table, root: Root, args: ?[]const C.Type) Error!?[]const u8 {
        const previous = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = previous;
        const o = try l.origin(table, root) orelse {
            l.unkeyed += 1;
            return null;
        };
        return try o.key(l.a, if (args) |as| try typeArguments(l.a, table, as) else null);
    }

    pub fn expectBody(l: *Lane, table: *const tables.Table, root: Root, args: ?[]const C.Type, body: ?C.Body) Error!void {
        const previous = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = previous;
        const o = try l.origin(table, root) orelse return;
        const arguments = if (args) |as| try typeArguments(l.a, table, as) else null;
        try l.expectTree(o, arguments, body);
    }

    fn expectTree(l: *Lane, o: Origin, arguments: ?[]const u8, body: ?C.Body) Error!void {
        const row = try l.rows.getOrPut(l.a, try o.key(l.a, arguments));
        if (!row.found_existing) row.value_ptr.* = .{};
        row.value_ptr.needs_observation = true;
        if (body) |b| for (b.anons, 0..) |anon, i| {
            try l.expectTree(try o.nested(l.a, b.anons[0..i], anon.span), arguments, anon.body);
        };
    }

    pub fn instance(l: *Lane, index: u32, root: u32, args: []const C.Type) Error!void {
        try l.instances.put(l.a, index, .{ .root = root, .args = args });
    }

    pub fn status(l: *Lane, table: *const tables.Table, root: Root, args: ?[]const C.Type, kind: Status) Error!void {
        try l.recordTree(table, root, args, kind, null, &.{}, null);
    }

    pub fn record(l: *Lane, table: *const tables.Table, root: Root, args: ?[]const C.Type, kind: Status, body: ?C.Body, edits: []const diag.Diagnostic, typed: ?TypedEdits) Error!void {
        try l.recordTree(table, root, args, kind, if (body) |b| .{ .body = b } else null, edits, typed);
    }

    pub fn recordSpecialization(l: *Lane, table: *const tables.Table, root: Root, args: ?[]const C.Type, body: C.Body, witnesses: ?[]const C.Table, edits: []const diag.Diagnostic) Error!void {
        try l.recordTree(table, root, args, .specialized, .{ .body = body, .witnesses = if (witnesses) |ws| .{ .admitted = ws } else .unadmitted }, edits, null);
    }

    fn recordTree(l: *Lane, table: *const tables.Table, root: Root, args: ?[]const C.Type, kind: Status, body: ?Tree, edits: []const diag.Diagnostic, typed: ?TypedEdits) Error!void {
        // Observing the result is not a declaration read by the checked program.
        const previous = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = previous;
        defer if (kind == .checked or kind == .replayed) l.closure_edits.clearRetainingCapacity();
        const o = try l.origin(table, root) orelse {
            l.unkeyed += 1;
            return;
        };
        const arguments = if (args) |as| try typeArguments(l.a, table, as) else null;
        const hash = try editDigest(table, l.a, edits, typed);
        try l.tree(table, o, arguments, kind, body, hash, .{ .root = root });
    }

    fn tree(l: *Lane, table: *const tables.Table, o: Origin, arguments: ?[]const u8, kind: Status, body: ?Tree, edit_hash: ?Digest, local: F.BodyKey) Error!void {
        const key = try o.key(l.a, arguments);
        const row = try l.rows.getOrPut(l.a, key);
        if (!row.found_existing) row.value_ptr.* = .{};
        const bodyless = row.value_ptr.status == .bodyless;
        if (!bodyless) row.value_ptr.status = kind;
        row.value_ptr.observed = true;
        const tree_body = if (bodyless) null else body;
        if (tree_body) |b| row.value_ptr.data = try payload(table, l, b);
        if (edit_hash) |hash| {
            if ((kind == .specialized or kind == .refused) and arguments == null and row.value_ptr.edits != null) {
                row.value_ptr.specialization_edits = hash;
            } else row.value_ptr.edits = hash;
        } else if (body != null and row.value_ptr.edits == null) {
            var empty: Blake3 = .init(.{});
            row.value_ptr.edits = digest(&empty);
        }
        if (tree_body) |b| for (b.body.anons, 0..) |anon, i| {
            const nested = try o.nested(l.a, b.body.anons[0..i], anon.span);
            const frame: F.BodyKey.Frame = .{ .parent = local.lexical, .ordinal = @intCast(i) };
            const child: F.BodyKey = .{ .root = local.root, .lexical = &frame };
            try l.tree(table, nested, arguments, kind, .{ .body = anon.body, .witnesses = b.witnesses }, l.closure_edits.get(child), child);
        };
    }
};

/// A source key is borrowed by the graph recorder without turning on body
/// receipts (or any check, fact-export or cache option). The symbolic identity's
/// address is a private join, preserved when a test is wrapped as a function.
pub var core_keys: ?*CoreKeys = null;

pub const CoreKeys = struct {
    a: A,
    bodies: std.AutoHashMapUnmanaged([*]const u8, Key) = .empty,
    files: std.StringHashMapUnmanaged(File) = .empty,
    snapshot: Digest = @splat(0),
    failed: bool = false,

    pub const Key = struct {
        origin: Origin,
        arguments: ?[]const u8,
        text: []const u8,

        pub fn closure(k: Key, a: A, siblings: []const C.Anon, i: usize) Error!Key {
            const o = try k.origin.nested(a, siblings[0..i], siblings[i].span);
            return .{ .origin = o, .arguments = k.arguments, .text = try o.key(a, k.arguments) };
        }
    };

    pub fn file(k: *const CoreKeys, name: []const u8) File {
        return k.files.get(name) orelse .{ .package = "external", .path = if (std.fs.path.isAbsolute(name)) std.fs.path.basename(name) else name };
    }

    pub fn capture(k: *CoreKeys, table: *const tables.Table, units: []const checker.Unit, module: *const C.Module, library_ids: []const u32, instances: anytype) Error!void {
        // The next checked program can reuse the last one's addresses.
        k.bodies.clearRetainingCapacity();
        k.files.clearRetainingCapacity();
        // Key extraction is not a dependency read of any audited body.
        const reads = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = reads;
        var scratch: @import("../scratch_arena.zig") = .{};
        defer scratch.deinit();
        var lane: Lane = .{ .a = scratch.allocator(), .keys_only = true };
        var snapshot: Blake3 = .init(.{});
        try lane.seed(table, units, &snapshot);
        k.snapshot = digest(&snapshot);
        for (units) |u| try k.addFile(u.src, table.list.packages);
        // Unedited installed stubs are never reached. Do not decode them just
        // to discover that they have no body in this image.
        const first = module.firstLocal();
        const locals = module.localFunctions();
        for (locals[0 .. table.sigCount() - first], first..) |f, i| {
            try k.addReached(&lane, table, f, @intCast(i));
        }
        for (library_ids, module.libraryFunctions()) |i, f| {
            try k.addReached(&lane, table, f, i);
        }
        for (instances) |inst| {
            const f = module.functionAt(inst.index);
            if (!f.reached or f.identity == null) continue;
            try k.addFunction(&lane, table, f.identity.?, inst.func, inst.args);
        }
        // Tests can be filtered or reordered later. At publication there is
        // still one test slot per declaration.
        for (module.tests, 0..) |t, i| if (t.identity) |id| {
            const o = (try lane.origin(table, .{ .ordinal = @intCast(i), .test_ = true })) orelse continue;
            try k.put(id, o, null);
        };
    }

    fn addReached(k: *CoreKeys, lane: *Lane, table: *const tables.Table, f: C.Function, i: u32) Error!void {
        if (!f.reached or f.generic) return;
        if (f.identity) |id| try k.addFunction(lane, table, id, i, null);
    }

    fn addFile(k: *CoreKeys, src: *const diag.Source, packages: tables.PackageRows) Error!void {
        const slot = try k.files.getOrPut(k.a, src.name);
        if (!slot.found_existing) slot.value_ptr.* = try File.logical(src, k.a, packages);
    }

    fn addFunction(k: *CoreKeys, lane: *Lane, table: *const tables.Table, id: []const u8, i: u32, args: ?[]const C.Type) Error!void {
        const sig = table.sigAt(i);
        try k.addFile(sig.src, table.list.packages);
        const o = (try lane.origin(table, .{ .ordinal = @intCast(i) })) orelse return;
        try k.put(id, o, if (args) |as| try typeArguments(k.a, table, as) else null);
    }

    fn put(k: *CoreKeys, id: []const u8, origin: Origin, args: ?[]const u8) Error!void {
        var o = origin;
        o.file.package = try k.a.dupe(u8, o.file.package);
        o.lexical = try k.a.dupe(u8, o.lexical);
        try k.bodies.put(k.a, id.ptr, .{ .origin = o, .arguments = args, .text = try o.key(k.a, args) });
    }
};

fn typeArguments(a: A, table: *const tables.Table, args: []const C.Type) Error![]const u8 {
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    out.writer.print("{d}:", .{args.len}) catch return error.OutOfMemory;
    for (args) |t| try typeText(&out.writer, table, t);
    return out.toOwnedSlice();
}

fn typeText(w: *Writer, table: *const tables.Table, t: C.Type) Error!void {
    if (!try identity.writeType(w, table.types(), &table.list.packages, t, true)) w.writeByte('X') catch return error.OutOfMemory;
}

fn digest(h: *const Blake3) Digest {
    var full: [32]u8 = undefined;
    h.final(&full);
    return full[0..16].*;
}

fn integer(h: *Blake3, n: anytype) void {
    const U = @Int(.unsigned, std.mem.alignForward(usize, @bitSizeOf(@TypeOf(n)), 8));
    h.update(&std.mem.toBytes(std.mem.nativeToLittle(U, @bitCast(@as(@Int(@typeInfo(@TypeOf(n)).int.signedness, @bitSizeOf(U)), n)))));
}

fn count(h: *Blake3, len: usize) void {
    integer(h, @as(u64, len));
}

fn bytes(h: *Blake3, text: []const u8) void {
    count(h, text.len);
    h.update(text);
}

fn fileRef(h: *Blake3, table: *const tables.Table, a: A, name: []const u8) Error!void {
    if (table.source(name)) |src| {
        const f = try File.logical(src, a, table.list.packages);
        bytes(h, f.package);
        bytes(h, f.path);
    } else {
        bytes(h, "external");
        bytes(h, if (std.fs.path.isAbsolute(name)) std.fs.path.basename(name) else name);
    }
}

pub const TypedEdits = struct { list: *const checker.Typed, from: usize };

fn editDigest(table: *const tables.Table, a: A, edits: []const diag.Diagnostic, typed: ?TypedEdits) Error!?Digest {
    var h: Blake3 = .init(.{});
    var any = false;
    for (edits) |d| {
        if (d.edit.len == 0) continue;
        any = true;
        bytes(&h, d.name);
        count(&h, d.edit.len);
        for (d.edit) |piece| {
            try fileRef(&h, table, a, piece.file orelse d.file);
            integer(&h, piece.start);
            integer(&h, piece.end);
            bytes(&h, piece.text);
        }
    }
    if (typed) |t| for (t.list.entries.items[t.from..]) |entry| {
        any = true;
        bytes(&h, "typed-local");
        try fileRef(&h, table, a, entry.src.name);
        integer(&h, entry.name.start);
        bytes(&h, entry.text);
        count(&h, entry.imports.len);
        for (entry.imports) |name| bytes(&h, name);
        integer(&h, @as(u8, @intFromBool(entry.bytes != null)));
        if (entry.bytes) |piece| {
            integer(&h, piece.start);
            integer(&h, piece.end);
            bytes(&h, piece.text);
        }
    };
    return if (any) digest(&h) else null;
}

const Witnesses = union(enum) {
    pending,
    // A diagnostic-only copy can carry a placeholder index, not a selected witness.
    unadmitted,
    admitted: []const C.Table,
};

const Tree = struct { body: C.Body, witnesses: Witnesses = .pending };

fn payload(table: *const tables.Table, lane: *const Lane, tree: Tree) Error!Payload {
    var scratch: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var e: Encode = .{ .table = table, .lane = lane, .a = a, .text = .init(a), .witnesses = tree.witnesses };
    const b = tree.body;
    try e.value(&e.nodes, b.locals);
    try e.value(&e.nodes, b.formats);
    try e.value(&e.nodes, b.end);
    try e.value(&e.nodes, b.calls_c);
    try e.value(&e.nodes, b.foreign_call);
    count(&e.nodes, b.anons.len);
    for (b.anons) |anon| {
        try e.value(&e.nodes, anon.span);
        try e.value(&e.nodes, anon.first_param);
        try e.value(&e.nodes, anon.params);
        try e.value(&e.nodes, anon.ret);
        try e.value(&e.nodes, anon.captures);
    }
    try e.value(&e.nodes, b.stmts);
    var occ: Blake3 = .init(.{});
    var facts: Blake3 = .init(.{});
    if (b.facts) |f| {
        try e.value(&occ, f.template.occurrences);
        try e.value(&occ, f.overlay.holes);
        inline for (@typeInfo(F.Template).@"struct".field_names) |field| {
            if (comptime !std.mem.eql(u8, field, "occurrences")) try e.value(&facts, @field(f.template, field));
        }
        try e.value(&facts, f.overlay.types);
    }
    try e.finishGraph();
    return .{
        .types = digest(&e.types),
        .nodes = digest(&e.nodes),
        .occurrences = if (b.facts != null) digest(&occ) else null,
        .edges = digest(&e.edges),
        .facts = if (b.facts != null) digest(&facts) else null,
    };
}

test "checked-body receipt changes with a literal at the same span" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dump: Dump = .{ .a = a };
    active = &dump;
    defer active = null;
    for ([_][]const u8{ "pub fn value() u32 { return 1 }\n", "pub fn value() u32 { return 2 }\n" }) |source| {
        const src = try diag.Source.init(a, "value.kova", source);
        var diags: diag.List = .{ .arena = a };
        const file = try @import("../parser.zig").parse(a, &src, &diags);
        _ = try checker.check(a, &.{.{ .src = &src, .file = file }}, &.{}, &diags, .{ .purpose = .complete }, "");
        try std.testing.expect(!checker.hasError(diags.items.items));
    }
    const left, const right = .{ dump.lanes.items[0].rows, dump.lanes.items[1].rows };
    try std.testing.expectEqual(@as(usize, 1), left.count());
    try std.testing.expectEqual(@as(usize, 1), right.count());
    try std.testing.expectEqualStrings(left.keys()[0], right.keys()[0]);
    var expected = left.values()[0].data.?;
    const actual = right.values()[0].data.?;
    try std.testing.expect(!std.mem.eql(u8, &expected.nodes, &actual.nodes));
    expected.nodes = actual.nodes;
    try std.testing.expectEqualDeep(expected, actual);
}

test "checked-body receipt observes the selected witness, not its index" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try diag.Source.init(a, "witness.kova",
        \\interface Base {}
        \\interface Child extends Base {}
        \\fn value<T>(v: T) T { return v }
        \\fn other<T>(v: T) T { return v }
        \\
    );
    var diags: diag.List = .{ .arena = a };
    const file = try @import("../parser.zig").parse(a, &src, &diags);
    const pass = (try checker.passOne(a, &.{.{ .src = &src, .file = file }}, &.{}, &diags, .{ .purpose = .complete }, null)).?;
    defer pass.deinit();
    try std.testing.expect(!checker.hasError(diags.items.items));
    const table = &pass.table;
    const base = table.nominal.start;
    const child = base + 1;
    const f = table.written.start;
    const u32_slot: u32 = @intCast(table.sigCount());
    const u64_slot = u32_slot + 1;
    const other_slot = u64_slot + 1;
    var lane: Lane = .{ .a = a, .mode = "" };
    try lane.instance(u32_slot, f, &.{.u32});
    try lane.instance(u64_slot, f, &.{.u64});
    try lane.instance(other_slot, f + 1, &.{.u32});

    var operand: C.Expr = .{ .type = .u32, .kind = .{ .int = 1 } };
    var erasure: C.Expr = .{ .type = .ofNamed(child), .kind = .{ .dyn = .{ .operand = &operand, .borrowed = false, .table = 0 } } };
    var stmts = [_]C.Stmt{.{ .eval = &erasure }};
    const body: C.Body = .{ .locals = &.{}, .stmts = &stmts };
    var ws = [_]C.Table{
        .{ .iface = child, .impl = .u32, .bases = &.{1}, .fns = &.{null} },
        .{ .iface = base, .impl = .u32, .bases = &.{}, .fns = &.{ u32_slot, null } },
    };
    const tree: Tree = .{ .body = body, .witnesses = .{ .admitted = &ws } };
    const selected = try payload(table, &lane, tree);
    var validation: Resolution = .init(&lane, table, a, null);
    try validation.note(.{ .witness = .{ .impl = .u32, .iface = child, .result = .{ .selected = 0 }, .tables = &ws } });
    const selected_resolution = digest(&validation.hash);
    validation.hash = .init(.{});
    try validation.note(.{ .witness = .{ .impl = .u32, .iface = child, .result = .{ .unadmitted = &.{ u32_slot, null } }, .tables = &ws } });
    try std.testing.expect(!std.mem.eql(u8, &selected_resolution, &digest(&validation.hash)));

    validation.hash = .init(.{});
    try validation.note(.{ .direct = u32_slot });
    const direct = digest(&validation.hash);
    validation.hash = .init(.{});
    try validation.note(.{ .direct = other_slot });
    try std.testing.expect(!std.mem.eql(u8, &direct, &digest(&validation.hash)));

    const pending = try payload(table, &lane, .{ .body = body });
    const unadmitted = try payload(table, &lane, .{ .body = body, .witnesses = .unadmitted });
    try std.testing.expect(!std.mem.eql(u8, &selected.nodes, &pending.nodes));
    try std.testing.expect(!std.mem.eql(u8, &selected.nodes, &unadmitted.nodes));
    try std.testing.expect(!std.mem.eql(u8, &pending.nodes, &unadmitted.nodes));

    // Only the selected index changes; the erasure's types are untouched.
    erasure.kind.dyn.table = 1;
    const wrong_table = try payload(table, &lane, tree);
    try std.testing.expect(!std.mem.eql(u8, &selected.nodes, &wrong_table.nodes));
    erasure.kind.dyn.table = 0;

    // Change a base's slot to a different instance of the *same* declaration.
    ws[1].fns = &.{ u64_slot, null };
    const wrong_args = try payload(table, &lane, tree);
    try std.testing.expect(!std.mem.eql(u8, &selected.nodes, &wrong_args.nodes));

    // Now keep the concrete signature and arguments, but select a different function.
    ws[1].fns = &.{ other_slot, null };
    const wrong_function = try payload(table, &lane, tree);
    try std.testing.expect(!std.mem.eql(u8, &selected.nodes, &wrong_function.nodes));

    ws[1].fns = &.{ null, u32_slot };
    const reordered_slots = try payload(table, &lane, tree);
    try std.testing.expect(!std.mem.eql(u8, &selected.nodes, &reordered_slots.nodes));
    ws[1].fns = &.{ u32_slot, null };

    std.mem.swap(C.Table, &ws[0], &ws[1]);
    ws[1].bases = &.{0};
    erasure.kind.dyn.table = 1;
    try std.testing.expectEqualDeep(selected, try payload(table, &lane, tree));
    validation = .init(&lane, table, a, null);
    try validation.note(.{ .witness = .{ .impl = .u32, .iface = child, .result = .{ .selected = 1 }, .tables = &ws } });
    try std.testing.expectEqual(selected_resolution, digest(&validation.hash));
}

/// The resolution stream belongs to one visit, not to the tree eventually kept.
/// Both a read-only walk and a cache replay can resolve targets without a copy.
pub const Resolution = struct {
    admission: ?Lane.Admission,
    symbols: Encode,
    hash: Blake3 = .init(.{}),

    pub fn init(l: *const Lane, table: *const tables.Table, a: A, admission: ?Lane.Admission) Resolution {
        return .{ .admission = admission, .symbols = .{ .table = table, .lane = l, .a = a, .text = .init(a), .witnesses = .pending } };
    }

    pub const Witness = union(enum) { selected: u32, unadmitted: []const ?u32 };

    pub const Decision = union(enum) {
        substitute: C.Type,
        direct: u32,
        value: u32,
        indirect,
        elided: u32,
        body,
        witness: struct {
            impl: C.Type,
            iface: u32,
            result: Witness,
            tables: []const C.Table,
        },
    };

    pub fn note(r: *Resolution, decision: Decision) Error!void {
        const previous = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = previous;
        const h = &r.hash;
        const e = &r.symbols;
        bytes(h, @tagName(decision));
        switch (decision) {
            .substitute => |t| try e.typeRef(h, h, t),
            .direct, .value, .elided => |f| try e.target(h, h, f),
            .witness => |w| {
                try e.typeRef(h, h, w.impl);
                try e.typeRef(h, h, .ofNamed(w.iface));
                bytes(h, @tagName(w.result));
                switch (w.result) {
                    .selected => |i| try e.witness(h, w.tables, i),
                    .unadmitted => |slots| try e.slots(h, slots),
                }
            },
            .indirect, .body => {},
        }
    }

    pub fn hashed(r: *Resolution) void {
        bytes(&r.hash, "hash");
    }

    pub fn finish(r: *const Resolution, l: *Lane, outcome: Outcome) Error!void {
        try l.observe(r.admission, outcome, digest(&r.hash));
    }
};

const Encode = struct {
    table: *const tables.Table,
    lane: *const Lane,
    a: A,
    text: Writer.Allocating,
    witnesses: Witnesses,
    witness_hashes: std.AutoHashMapUnmanaged(u32, ?Digest) = .empty,
    types: Blake3 = .init(.{}),
    nodes: Blake3 = .init(.{}),
    edges: Blake3 = .init(.{}),
    seen: std.AutoArrayHashMapUnmanaged(*const C.Expr, Digest) = .empty,
    refs: std.ArrayList(usize) = .empty,
    parent: usize = 0,

    fn finishGraph(e: *Encode) Error!void {
        const nodes: []const Digest = e.seen.values();
        const order = try e.a.alloc(usize, nodes.len);
        for (order, 0..) |*id, i| id.* = i;
        std.mem.sort(usize, order, nodes, struct {
            fn before(hashes: []const Digest, a: usize, b: usize) bool {
                return less({}, &hashes[a], &hashes[b]);
            }
        }.before);
        // Target ranks don't depend on which edge visited a node first. Keep
        // encounter IDs as well: two equal payloads may be distinct nodes.
        const ranks = try e.a.alloc(usize, nodes.len);
        count(&e.nodes, nodes.len);
        var rank: usize = 0;
        for (order, 0..) |id, i| {
            if (i != 0 and !std.mem.eql(u8, &nodes[id], &nodes[order[i - 1]])) rank += 1;
            ranks[id] = rank;
            e.nodes.update(&nodes[id]);
        }
        for (e.refs.items) |id| count(&e.edges, ranks[id]);
    }

    fn ty(e: *Encode, h: *Blake3, t: C.Type) Error!void {
        // The type stream is in structural traversal order. Type positions are
        // fixed by the schema; their interned indices are never serialized.
        return e.typeRef(h, &e.types, t);
    }

    fn typeRef(e: *Encode, h: *Blake3, type_stream: *Blake3, t: C.Type) Error!void {
        bytes(h, "type");
        e.text.clearRetainingCapacity();
        try typeText(&e.text.writer, e.table, t);
        bytes(type_stream, e.text.written());
    }

    fn target(e: *Encode, h: *Blake3, type_stream: *Blake3, i: u32) Error!void {
        const ins = e.lane.instances.get(i);
        const root = if (ins) |x| x.root else i;
        if (root >= e.table.sigCount()) {
            bytes(h, "unresolved");
            return;
        }
        const s = e.table.sigAt(root).*;
        const file = try File.logical(s.src, e.a, e.table.list.packages);
        bytes(h, file.package);
        bytes(h, file.path);
        integer(h, s.name_start);
        bytes(h, @tagName(s.kind));
        bytes(h, s.short);
        integer(h, @as(u8, @intFromBool(s.twin)));
        integer(h, @as(u8, @intFromBool(s.owner_type != null)));
        if (s.owner_type) |t| try e.typeRef(h, type_stream, t);
        integer(h, @as(u8, @intFromBool(ins != null)));
        if (ins) |x| {
            count(h, x.args.len);
            for (x.args) |t| try e.typeRef(h, type_stream, t);
        }
    }

    fn witness(e: *Encode, h: *Blake3, ws: []const C.Table, i: u32) Error!void {
        if (i >= ws.len) return bytes(h, "missing-witness");
        const entry = try e.witness_hashes.getOrPut(e.a, i);
        if (!entry.found_existing) {
            entry.value_ptr.* = null;
            const w = ws[i];
            var hash: Blake3 = .init(.{});
            try e.typeRef(&hash, &hash, .ofNamed(w.iface));
            try e.typeRef(&hash, &hash, w.impl);
            count(&hash, w.bases.len);
            for (w.bases) |base| try e.witness(&hash, ws, base);
            try e.slots(&hash, w.fns);
            e.witness_hashes.getPtr(i).?.* = digest(&hash);
        }
        if (e.witness_hashes.get(i).?) |symbolic| bytes(h, &symbolic) else bytes(h, "cyclic-witness");
    }

    fn slots(e: *Encode, h: *Blake3, fns: []const ?u32) Error!void {
        count(h, fns.len);
        for (fns) |slot| {
            bytes(h, if (slot != null) "function" else "format");
            if (slot) |f| try e.target(h, h, f);
        }
    }

    fn erasure(e: *Encode, h: *Blake3, x: C.Expr) Error!void {
        const d = x.kind.dyn;
        const ws = switch (e.witnesses) {
            .pending => return bytes(h, "pending-witness"),
            .unadmitted => return bytes(h, "unadmitted-witness"),
            .admitted => |ws| ws,
        };
        if (d.operand.type == .err or e.table.invalidOptionalWitness(d.operand.type, x.type.namedIndex().?)) {
            return bytes(h, "unadmitted-witness");
        }
        try e.witness(h, ws, d.table);
    }

    fn link(e: *Encode, x: *const C.Expr) Error!struct { index: usize, new: bool } {
        const slot = try e.seen.getOrPut(e.a, x);
        count(&e.edges, e.parent);
        count(&e.edges, slot.index);
        try e.refs.append(e.a, slot.index);
        return .{ .index = slot.index, .new = !slot.found_existing };
    }

    fn expression(e: *Encode, x: *const C.Expr, index: usize) Error!void {
        const parent = e.parent;
        defer e.parent = parent;
        e.parent = index + 1;
        if (x.kind == .binary) return e.binary(x, index);
        var node: Blake3 = .init(.{});
        try e.value(&node, x.*);
        e.seen.values()[index] = digest(&node);
    }

    /// Preserve the existing preorder of type and edge writes without using
    /// the process stack for a long operator spine. The node's own hash can
    /// wait: it contains two `expr` markers, not its children's hashes.
    fn binary(e: *Encode, root: *const C.Expr, first: usize) Error!void {
        const Turn = enum { lhs, rhs, finish };
        const Frame = struct { x: *const C.Expr, index: usize, turn: Turn = .lhs };
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(e.a);
        try frames.append(e.a, .{ .x = root, .index = first });
        while (frames.items.len != 0) {
            const top = &frames.items[frames.items.len - 1];
            const x = top.x;
            const op = x.kind.binary;
            e.parent = top.index + 1;
            const operand = switch (top.turn) {
                .lhs => lhs: {
                    var unused: Blake3 = .init(.{});
                    try e.ty(&unused, x.type);
                    top.turn = .rhs;
                    break :lhs op.lhs;
                },
                .rhs => rhs: {
                    top.turn = .finish;
                    break :rhs op.rhs;
                },
                .finish => {
                    var node: Blake3 = .init(.{});
                    bytes(&node, "type");
                    bytes(&node, "binary");
                    try e.value(&node, op.op);
                    bytes(&node, "expr");
                    bytes(&node, "expr");
                    try e.value(&node, op.loc);
                    const fields = @typeInfo(C.Expr).@"struct".field_names;
                    comptime std.debug.assert(std.mem.eql(u8, fields[0], "type") and std.mem.eql(u8, fields[1], "kind"));
                    inline for (fields[2..]) |field| try e.value(&node, @field(x, field));
                    e.seen.values()[top.index] = digest(&node);
                    _ = frames.pop();
                    continue;
                },
            };
            const child = try e.link(operand);
            if (!child.new) continue;
            if (operand.kind == .binary) {
                try frames.append(e.a, .{ .x = operand, .index = child.index });
            } else try e.expression(operand, child.index);
        }
    }

    fn value(e: *Encode, h: *Blake3, v: anytype) Error!void {
        const T = @TypeOf(v);
        if (T == C.Type) return e.ty(h, v);
        if (T == C.Expr and v.kind == .dyn) try e.erasure(h, v);
        if (T == C.Loc) {
            try fileRef(h, e.table, e.a, v.file);
            integer(h, v.line);
            integer(h, v.col);
            integer(h, @as(u8, @intFromBool(v.in_std)));
            return;
        }
        switch (@typeInfo(T)) {
            .bool => integer(h, @as(u8, @intFromBool(v))),
            .int => integer(h, v),
            .float => integer(h, @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(v))),
            .void => {},
            .@"enum" => |info| if (info.mode == .exhaustive) bytes(h, @tagName(v)) else integer(h, @backingInt(v)),
            .optional => {
                integer(h, @as(u8, @intFromBool(v != null)));
                if (v) |x| try e.value(h, x);
            },
            .array => for (v) |x| try e.value(h, x),
            .pointer => |p| switch (p.size) {
                .slice => if (p.child == u8) bytes(h, v) else {
                    count(h, v.len);
                    for (v) |x| try e.value(h, x);
                },
                .one => if (p.child == C.Expr) {
                    bytes(h, "expr");
                    const child = try e.link(v);
                    if (child.new) try e.expression(v, child.index);
                } else try e.value(h, v.*),
                else => @compileError("Unsupported receipt pointer: " ++ @typeName(T)),
            },
            .@"struct" => |info| inline for (info.field_names) |field| {
                if (comptime std.mem.eql(u8, field, "func") and (T == C.Call or T == C.Assign or T == @FieldType(C.Expr.Kind, "func"))) {
                    if (T == C.Call) {
                        if (v.through == null) try e.target(h, &e.types, v.func);
                    } else if (T == C.Assign) {
                        if (v.func) |i| try e.target(h, &e.types, i);
                    } else try e.target(h, &e.types, v.func);
                } else if (comptime T == @FieldType(C.Expr.Kind, "dyn") and std.mem.eql(u8, field, "table")) {
                    // The enclosing expression records the selected table symbolically.
                } else if (comptime T == C.Export.Param and std.mem.eql(u8, field, "at")) {
                    // In a callback ABI shape there is no declared parameter site.
                } else try e.value(h, @field(v, field));
            },
            .@"union" => switch (v) {
                inline else => |x, tag| {
                    bytes(h, @tagName(tag));
                    if (comptime T == @FieldType(F.Signature, "convention") and tag == .interface) {
                        try e.ty(h, .ofNamed(x));
                    } else try e.value(h, x);
                },
            },
            else => @compileError("Unsupported receipt value: " ++ @typeName(T)),
        }
    }
};
