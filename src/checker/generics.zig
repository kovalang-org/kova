//! Generics and what is compiled: `instantiate`, endless calls, attached functions, call sites,
//! type cycles.
//!
//! A generic body is checked once, with each type parameter a type of its own that has no
//! fields and no functions (see `Types`). An instance of a generic type, as `Pair<u32, u8>`,
//! is made the first time it is named, by a declaration or a body, and is a struct or an
//! enum like any other. A call of a generic function records its type arguments; once every
//! body is checked, `instantiate` validates each called specialization and copies the
//! body only for emission (see `instances.zig`).
//!
//! A type's own functions, its `==`, drop and clone, are compiled only when a compiled body
//! holds a value of it, or of a type that holds it (`C.TypeDecl.used`).

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const arena_backing = @import("../arena_backing.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const checked_walk = @import("../checked.zig").walk;
const instances = @import("../instances.zig");
const RootKey = @import("../checked.zig").facts.BodyKey.Root;
const Type = C.Type;
const Unit = @import("../checker.zig").Unit;
const Unchecked = @import("../checker.zig").Unchecked;
const report = @import("../checker.zig").report;
const Resolver = @import("declarations.zig").Resolver;
const Nearest = @import("helpers.zig").Nearest;
const stripParens = @import("helpers.zig").stripParens;
const valueName = @import("helpers.zig").valueName;
const StdIface = @import("interfaces.zig").StdIface;
const Numeric = @import("numeric.zig").Numeric;
const typeParams = @import("interfaces.zig").typeParams;
const Scoped = @import("tables.zig").Scoped;
const Signature = @import("tables.zig").Signature;
const Table = @import("tables.zig").Table;
const TypeFns = @import("tables.zig").TypeFns;
const sameModule = @import("tables.zig").sameModule;
const twins = @import("twins.zig");
const TypeInfo = @import("types.zig").TypeInfo;
const Types = @import("types.zig").Types;
const namedIn = @import("types.zig").namedIn;
const typeArgsText = @import("types.zig").typeArgsText;
const typeIndex = @import("types.zig").typeIndex;
const typeNameIn = @import("types.zig").typeNameIn;
const isBuiltinName = @import("written_types.zig").isBuiltinName;
const isPointerName = @import("written_types.zig").isPointerName;
const ownName = @import("written_types.zig").ownName;
const selfOwner = @import("written_types.zig").selfOwner;
const spelledIn = @import("written_types.zig").spelledIn;
const testOnlyType = @import("written_types.zig").testOnlyType;

/// Specialization may erase these calls entirely, including their operands.
pub fn privateCheck(sig: *const Signature) ?enum { heap, reader } {
    if (C.HeapCheck.of(sig.src.in_std, sig.src.name, sig.short) != null) return .heap;
    if (sig.src.in_std and std.mem.eql(u8, sig.src.name, "std/streams.kova") and std.mem.eql(u8, sig.short, "check_read_time")) return .reader;
    return null;
}

/// Signature index and inferred or written type arguments, before specialization.
pub const GenericUse = struct { callee: u32, args: []const Type, callback: bool = false };

const EndlessEdge = struct { from: u32, to: u32, caller: u32, callee: u32, arg: Type, grows: bool };

const EndlessGraph = struct {
    arena: Allocator,
    table: *const Table,
    /// The first node of each signature's type parameters; the last entry is the node count.
    first: []const u32,
    edges: std.ArrayList(EndlessEdge) = .empty,

    fn add(g: *EndlessGraph, caller: u32, use: GenericUse) !void {
        // A closed library has no edge back to a package declaration.
        if (use.callee < g.table.written.start) return;
        const sig = g.table.sigAt(use.callee).*;
        if (sig.kind != .declared or use.args.len != sig.type_params.len) return;
        const types = g.table.types();
        for (use.args, 0..) |arg, j| for (g.table.sigAt(caller).type_params, 0..) |p, i| {
            if (!holdsParam(types, arg, p)) continue;
            try g.edges.append(g.arena, .{ .from = g.first[caller] + @as(u32, @intCast(i)), .to = g.first[use.callee] + @as(u32, @intCast(j)), .caller = caller, .callee = use.callee, .arg = arg, .grows = arg != p });
        };
    }

    fn components(g: *EndlessGraph) !?struct { out: []const u32, comp: []const u32 } {
        const edges = g.edges.items;
        for (edges) |e| {
            if (e.grows) break;
        } else return null;
        const arena = g.arena;
        // The edges out of each node: `edges[out[n]..out[n + 1]]`, once sorted by where from.
        std.mem.sort(EndlessEdge, edges, {}, struct {
            pub fn lt(_: void, a: EndlessEdge, b: EndlessEdge) bool {
                return a.from < b.from;
            }
        }.lt);
        const nodes = g.first[g.first.len - 1];
        const out = try arena.alloc(u32, nodes + 1);
        @memset(out, 0);
        for (edges) |e| out[e.from + 1] += 1;
        for (0..nodes) |n| out[n + 1] += out[n];
        // The strongly connected components, by Tarjan's walk without recursion: an edge is on a
        // cycle when both its ends are in one. Each node's component is named by its root.
        const none = std.math.maxInt(u32);
        const index = try arena.alloc(u32, nodes);
        @memset(index, none);
        const low = try arena.alloc(u32, nodes);
        const comp = try arena.alloc(u32, nodes);
        @memset(comp, none);
        var open: std.ArrayList(u32) = .empty;
        var walk: std.ArrayList(struct { n: u32, next: u32 }) = .empty;
        var count: u32 = 0;
        for (0..nodes) |root| {
            if (index[root] != none) continue;
            index[root] = count;
            low[root] = count;
            count += 1;
            try open.append(arena, @intCast(root));
            try walk.append(arena, .{ .n = @intCast(root), .next = out[root] });
            while (walk.items.len > 0) {
                const top = &walk.items[walk.items.len - 1];
                const n = top.n;
                if (top.next < out[n + 1]) {
                    const to = edges[top.next].to;
                    top.next += 1;
                    if (index[to] == none) {
                        index[to] = count;
                        low[to] = count;
                        count += 1;
                        try open.append(arena, to);
                        try walk.append(arena, .{ .n = to, .next = out[to] });
                    } else if (comp[to] == none) low[n] = @min(low[n], index[to]);
                    continue;
                }
                _ = walk.pop();
                if (walk.items.len > 0) {
                    const up = walk.items[walk.items.len - 1].n;
                    low[up] = @min(low[up], low[n]);
                }
                if (low[n] == index[n]) while (open.pop()) |x| {
                    comp[x] = n;
                    if (x == n) break;
                };
            }
        }
        return .{ .out = out, .comp = comp };
    }

    /// A resolution can be discarded later (e.g. a good argument to a rejected call).
    /// For a possible cycle only, check the bodies that could be on it. Use checked-tree
    /// order, including anonymous bodies first, to retain the same witness and blame.
    const Confirm = struct {
        graph: *EndlessGraph,
        caller: u32,

        pub fn assignmentTarget(h: Confirm, c: C.Call) error{OutOfMemory}!u32 {
            try h.graph.add(h.caller, .{ .callee = c.func, .args = c.type_args });
            return c.func;
        }

        pub fn call(h: Confirm, walk: anytype, c: C.Call) error{OutOfMemory}!void {
            if (c.through == null) try h.graph.add(h.caller, .{ .callee = c.func, .args = c.type_args });
            try walk.callOperands(c, c.func);
        }

        pub fn funcValue(h: Confirm, f: @FieldType(C.Expr.Kind, "func"), _: Type) error{OutOfMemory}!void {
            try h.graph.add(h.caller, .{ .callee = f.func, .args = f.type_args });
        }
    };
};

/// Reports each generic function that calls itself, or a function that calls it, with a
/// type argument that holds one of its own type parameters and isn't that parameter, as
/// `nest<T>` calling `nest<Wrap<T>>`: each instance would call a bigger one, without end.
/// Found at the declarations, as Go's "instantiation cycle" is, so a `pub` function no
/// module calls has the error too. Over a graph of type parameters: a call that gives the
/// called function's parameter `q` a type argument that holds the caller's `p` is an edge
/// `p → q`, which grows unless the argument is `p` itself; the error is a growing edge on a
/// cycle. Edges come from body summaries, not from checking another body. A call through a
/// constraint names the type argument's function, unknown here: the endless instances it
/// would make are found as `instantiate` makes them (see `Types.max_size`). One in a
/// function no test reaches is marked `unreached`, as an error in its body is.
pub fn endlessCalls(arena: Allocator, table: *const Table, functions: *const C.Functions, uses: []const []const GenericUse, diags: *diag.List) !void {
    var scratch: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer scratch.deinit();
    const work = scratch.allocator();
    const first = try work.alloc(u32, table.sigCount() + 1);
    const start = table.written.start;
    first[start] = 0;
    for (table.localSigs(), start..) |sig, i| first[i + 1] = first[i] + @as(u32, @intCast(sig.type_params.len));
    const nodes = first[table.sigCount()];
    var g: EndlessGraph = .{ .arena = work, .table = table, .first = first };
    for (table.localSigs(), uses, start..) |sig, calls, i| {
        if (sig.kind != .declared or sig.type_params.len == 0) continue;
        for (calls) |use| try g.add(@intCast(i), use);
    }
    const possible = try g.components() orelse return;
    const suspect = try work.alloc(bool, nodes);
    @memset(suspect, false);
    var any = false;
    for (g.edges.items) |e| if (e.grows and possible.comp[e.from] == possible.comp[e.to]) {
        suspect[possible.comp[e.from]] = true;
        any = true;
    };
    if (!any) return;
    // Removing discarded resolutions can only split a component, not join two.
    g.edges.clearRetainingCapacity();
    for (table.localSigs(), C.functionRows(functions), start..) |sig, f, i| {
        if (sig.kind != .declared) continue;
        for (possible.comp[first[i]..first[i + 1]]) |root| if (suspect[root]) {
            const walk: checked_walk.Walk(EndlessGraph.Confirm, false) = .{ .hooks = .{ .graph = &g, .caller = @intCast(i) } };
            try walk.body(f.body, false);
            break;
        };
    }
    const exact = try g.components() orelse return;
    const edges = g.edges.items;
    const out = exact.out;
    const comp = exact.comp;
    // The edge each node was reached by, from the growing edge's end.
    const by = try arena.alloc(?u32, nodes);
    var queue: std.ArrayList(u32) = .empty;
    for (edges, 0..) |grow, edge_index| {
        if (!grow.grows or comp[grow.from] != comp[grow.to]) continue;
        const sig = table.sigAt(grow.caller).*;
        if (!try table.list.claim(sig.src, sig.name_start)) continue;
        try table.list.endless_fns.append(table.list.arena, grow.caller);
        @memset(by, null);
        queue.clearRetainingCapacity();
        try queue.append(arena, grow.to);
        by[grow.to] = @intCast(edge_index);
        var head: usize = 0;
        while (by[grow.from] == null) : (head += 1) {
            const n = queue.items[head];
            for (edges[out[n]..out[n + 1]], out[n]..) |e, k| if (by[e.to] == null) {
                by[e.to] = @intCast(k);
                try queue.append(arena, e.to);
            };
        }
        // The calls of the cycle after the growing one, walked back from where it started.
        var path: std.ArrayList(EndlessEdge) = .empty;
        var n = grow.from;
        while (n != grow.to) {
            const e = edges[by[n].?];
            try path.insert(arena, 0, e);
            n = e.from;
        }
        const types = table.list.typeSlice();
        // Each name as the file of the error writes it.
        const named = struct {
            fn named(t: *const Table, of: Signature, k: u32) []const u8 {
                return spelledIn(of.src, t.sigAt(k).src, t.sigAt(k).name);
            }
        }.named;
        const name = named(table, sig, grow.caller);
        const param = try typeNameIn(arena, types, sig.type_params[grow.from - first[grow.caller]], sig.src);
        const given = try typeNameIn(arena, types, grow.arg, sig.src);
        const target = try typeNameIn(arena, types, table.sigAt(grow.callee).type_params[grow.to - first[grow.callee]], sig.src);
        var text: std.ArrayList(u8) = .empty;
        if (grow.callee == grow.caller) {
            try text.print(arena, "`{s}` calls itself with `{s}` for `{s}`", .{ name, given, target });
        } else {
            try text.print(arena, "`{s}` calls `{s}` with `{s}` for `{s}`", .{ name, named(table, sig, grow.callee), given, target });
        }
        for (path.items, 0..) |e, k| {
            const sep = if (k + 1 < path.items.len) ", " else ", and ";
            if (e.callee == e.caller) {
                try text.print(arena, "{s}`{s}` calls itself", .{ sep, named(table, sig, e.caller) });
            } else {
                try text.print(arena, "{s}`{s}` calls `{s}`", .{ sep, named(table, sig, e.caller), named(table, sig, e.callee) });
            }
        }
        try text.print(arena, ", so each instance of `{s}` calls a bigger one, without end", .{name});
        const where = if (grow.callee == grow.caller) "itself" else try std.fmt.allocPrint(arena, "`{s}`", .{named(table, sig, grow.callee)});
        const fix = try diags.print("where `{s}` calls {s}, pass `{s}` itself for `{s}`, not `{s}`; for a value that nests deeper each call, declare a type that holds itself through an `indirect` field", .{ name, where, param, target, given });
        try diags.add(sig.src, sig.name_start, "endless-instance", text.items, fix);
        if (!C.functionRow(functions, grow.caller).reached) diags.items.items[diags.items.items.len - 1].unreached = name;
    }
}

/// Whether `t` holds the type parameter `p`, or is it.
fn holdsParam(types: Infos, t: Type, p: Type) bool {
    if (t == .err) return false;
    const b = t.base();
    if (b.isUnion()) return holdsParam(types, b.unionValue(), p) or holdsParam(types, b.unionError(), p);
    if (b == p) return true;
    const i = b.namedIndex() orelse return false;
    const info = infoAt(types, i).*;
    // A generic declaration's own arguments are its type parameters, not a function's.
    if (!info.open or info.param or info.generic == i) return false;
    for (info.args) |a| if (holdsParam(types, a, p)) return true;
    return false;
}

/// Whether `t` is `h`, or holds it in place: as an optional's item or a type argument.
fn holds(types: Infos, t: Type, h: Type) bool {
    if (t == .err) return false;
    if (t == h) return true;
    if (t.isOptional()) return holds(types, t.item(), h);
    if (t.isUnion()) return holds(types, t.unionValue(), h) or holds(types, t.unionError(), h);
    const i = t.namedIndex() orelse return false;
    for (infoAt(types, i).args) |a| if (holds(types, a, h)) return true;
    return false;
}

const MonoRoot = struct { loc: C.Loc, func: u32, args: []const Type, caller: ?[]const u8, from: ?u32 = null };
// `parent` indexes the enclosing specialization, including implicit calls
// through a type that specialization introduced.
const Made = struct { func: u32, args: []const Type, index: u32, parent: ?u32, via: ?Types.Route, root: ?MonoRoot };

/// Makes the instance of each generic function that a body calls, for its type arguments,
/// and makes each call name its instance (see `instances.zig`). The bodies of the functions
/// the tests and `main` reach and of the tests go first, so each instance one of them calls
/// is reached, and is compiled. So is each function a reached body calls without naming it:
/// of a table it passes a value through, of a constraint, or the `==`, `<`, hash, drop, clone or `format` of
/// a type it holds or formats. Each is reached as it is found, and its body is visited in
/// turn (`Mono.reach`), so a program compiles only the types and functions of
/// `std` it reaches. The bodies of the rest go last, for the errors of the instances they
/// call. With `every`, also make the operations only those bodies need, such as derived
/// `==`. Check them for errors without adding them to the set passed to lowering.
pub fn instantiate(arena: Allocator, table: *const Table, functions: *C.Functions, tests: []C.Test, every: bool, emit: bool, unchecked: *Unchecked, std_roots: ?*const C.StdRoots) !Instantiated {
    if (table.receipt != null) return instantiateMode(true, arena, table, functions, tests, every, emit, unchecked, std_roots);
    return instantiateMode(false, arena, table, functions, tests, every, emit, unchecked, std_roots);
}

const Instantiated = struct { tables: []const C.Table, fns: []const TypeFns, used: std.AutoHashMapUnmanaged(u32, void), thunks: []const C.Thunk, hashes: bool, instances: []const Made };

// Select the recording walk once. The normal walk has neither a recorder field
// nor a branch on it at each type substitution, call or nested body.
noinline fn instantiateMode(comptime observe: bool, arena: Allocator, table: *const Table, functions: *C.Functions, tests: []C.Test, every: bool, emit: bool, unchecked: *Unchecked, std_roots: ?*const C.StdRoots) !Instantiated {
    const Mono = struct {
        arena: Allocator,
        table: *const Table,
        rows: *C.Functions,
        /// Each instance made: the generic function, its type arguments, and its index.
        made: std.ArrayList(Made) = .empty,
        /// Each of `made`, by position there, by the generic function and type arguments
        /// (`by_args`) and by index (`by_index`): hashing keeps lookups at each call and
        /// instance visit from becoming quadratic in the number of instances.
        by_args: Types.InstanceKey.Map = .empty,
        by_index: std.AutoHashMapUnmanaged(u32, u32) = .empty,
        /// The instances whose bodies are still to visit, by index.
        queue: std.ArrayList(u32) = .empty,
        // A later visit as reached expects a separate resolution outcome.
        queued_receipts: if (observe) std.ArrayList(Admission) else void = if (observe) .empty else {},
        /// The type parameters of the body being visited, and the type argument of each.
        from: []const Type = &.{},
        to: []const Type = &.{},
        /// Whether a test or `main` reaches the body being visited.
        reached: bool = true,
        /// Whether what an unreached body's C would need is made too, for its errors, as
        /// in a release build: kept in `unreached_used` and `unreached_formats` until all
        /// that is reached is made, then made, as `checking`.
        every: bool,
        /// Whether the unreached bodies' needs are being made: every visit records
        /// what it holds and formats, and nothing made is reached.
        checking: bool = false,
        unreached_used: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
        unreached_formats: std.ArrayList(Type) = .empty,
        /// Only a body visited as unreached can be visited a second time.
        /// Preserve its source if emission replaces it on that first visit.
        visited: []bool,
        sources: std.AutoHashMapUnmanaged(u32, C.Body) = .empty,
        emit: bool,
        /// The declared functions found reached whose bodies are still to visit.
        later: std.ArrayList(u32) = .empty,
        /// The tables of the types borrowed as interfaces.
        tables: std.ArrayList(C.Table) = .empty,
        /// The types a visited body holds a value of, and those they hold (see
        /// `C.TypeDecl.used`); `pending` are those whose held types are still to add.
        used: std.AutoHashMapUnmanaged(u32, void) = .empty,
        pending: std.ArrayList(u32) = .empty,
        /// The types a compiled body formats, or passes as `std::Format`, whose `format` the
        /// C writes, and those they hold (see `instantiate`).
        formats: std.ArrayList(Type) = .empty,
        /// The thunks function values need (see `funcValue`).
        thunks: std.ArrayList(C.Thunk) = .empty,
        /// Whether the types of the body being visited are used: not those of a function
        /// of an interface, whose C passes its values to the table and holds none.
        recording: bool = true,
        /// Local reach edges, only collected when there is a wrapper mark to validate.
        marks: @import("c_reach.zig").Graph,
        validate_marks: bool,
        /// Whether a body compiled has a `.hash()` the compiler writes, which calls `std`'s
        /// hashes (`Table.hashing`).
        hashes: bool = false,
        /// The bodies of generic functions still to check before an instance is made, and
        /// which bodies were checked with an error.
        unchecked: *Unchecked,
        /// The instance whose body is being visited, null for a body that isn't generic.
        instance: ?Made = null,
        /// The function that isn't generic whose body is being visited, null for a test: its
        /// name, and its index.
        caller: ?[]const u8 = null,
        caller_index: ?u32 = null,
        /// The call whose arguments are being visited (see `Specialize.call`): a table made for a
        /// value passed there is made for that call (`Root`).
        args_of: ?C.Loc = null,
        resolution: if (observe) ?*Receipt.Resolution else void = if (observe) null else {},

        // Named calls are checked by endlessCalls. A cycle it cannot see
        // must return through a constraint, table or implicit operation.
        // Compare that operation's own arguments, not arbitrary types in
        // its body: a fixed recursive call can have very wide locals.
        fn growing(m: *const @This(), x: Made) bool {
            var parent = x.parent;
            var first: ?u32 = null;
            while (parent) |i| {
                const ancestor = m.made.items[i];
                if (ancestor.func == x.func) first = i;
                parent = ancestor.parent;
            }
            return m.table.list.grewTooFar(x.args, m.made.items[first orelse return false].args);
        }

        /// The call in a body that isn't generic that an instance is made for, through the
        /// instances between: `func` and `args` the instance it makes, `caller` the function
        /// it is in (null in a test). An error the instance gives is shown there, where its
        /// writer sees it and can change it, as a call that a body of `std` or a dependency
        /// makes can't be. Null for an instance made for no call written, as an `==`'s. An
        /// instance made for the table of a value passed to a call is made for that call.
        /// `from`: the index of the function the call is in.
        const Root = MonoRoot;

        pub fn ty(m: *@This(), t: Type) !Type {
            const out = try m.table.list.subst(t, m.from, m.to);
            if (m.recording) try m.use(out);
            if (if (observe) m.resolution else null) |r| try r.note(.{ .substitute = out });
            return out;
        }

        /// Whether what the body being visited holds, passes as an interface and formats is made: its C is
        /// written, or it is checked (`checking`).
        fn compiles(m: *const @This()) bool {
            return m.reached or m.checking;
        }

        /// Marks function `i` reached, so compiled: its body is visited as reached, a
        /// declared one's in `later`, an instance's in `queue`, again if it was visited as
        /// not reached, which recorded nothing its C needs, and what it calls is reached in
        /// turn.
        fn reach(m: *@This(), i: u32) !void {
            const f = try m.rows.edit(m.arena, i);
            if (f.reached or f.generic) return;
            f.reached = true;
            if (f.pack_flags != null) return;
            if (i >= m.visited.len) return m.enqueue(i);
            m.visited[i] = false;
            try m.later.append(m.arena, i);
        }

        fn visitDeclared(m: *@This(), i: u32) !void {
            const f = C.functionRow(m.rows, i);
            if (f.generic or m.visited[i]) return;
            if (m.unchecked.pending(i) and (!f.reached or (f.in_std and m.unchecked.errors_only))) return;
            try m.visitBody(i, f.reached);
        }

        /// A mark can demand a deferred callee even when no entry reaches it.
        /// Collect the same edges without making the callee or its instances live.
        pub fn visitBody(m: *@This(), i: u32, reached: bool) !void {
            if (m.unchecked.pending(i)) {
                const blame = m.table.list.blame;
                m.table.list.blame = null;
                _ = try m.unchecked.check(m.rows, i);
                m.table.list.blame = blame;
            }
            const f = C.functionRow(m.rows, i);
            if (f.generic) return; // The mark walk reads implicit operations as templates.
            if (f.pack_flags != null) {
                m.visited[i] = true;
                return;
            }
            const observation = try @import("../result_hashes.zig").watch(.{ .function = i }, "specialize");
            defer if (observation) |watcher| watcher.end();
            m.visited[i] = true;
            m.reached = reached;
            // The walk can grow the function table, invalidating `f`.
            const dispatch = f.dispatch;
            m.recording = !dispatch;
            m.caller = ownName(m.table.sigAt(i).*);
            m.caller_index = i;
            m.marks.active = m.validate_marks;
            const errors = m.table.list.diags.items.items.len;
            const source = m.sources.get(i) orelse C.functionRow(m.rows, i).body;
            // The checker can still mark the non-generic hash helpers reached after this pass.
            const root: RootKey = .{ .ordinal = @intCast(i) };
            const payload = observe and !dispatch and !m.unchecked.erred[i];
            const body = if (observe) try m.resolveBody(root, source, null, payload) else try m.declaredBody(root, source, {});
            m.recording = true;
            if (body == .copied) {
                if (!reached) try m.sources.put(m.arena, i, source);
                const dst = try m.rows.edit(m.arena, i);
                dst.body = if (observe) body.copied.body else body.copied;
                if (observe) try m.published(body.copied);
            }
            try m.needs(C.functionRow(m.rows, i).*, body.formats());
            try m.recordErrors(errors, false);
            try m.marks.finish(i);
            if (observe and body == .copied and payload) {
                try m.table.receipt.?.recordSpecialization(m.table, root, null, body.copied.body, if (reached) m.tables.items else null, m.table.list.diags.items.items[errors..]);
            }
            try m.drain();
        }

        /// Records what the C of function `f`, its body just visited, needs besides the types
        /// its body holds: the type it returns, and the `format` of each type it formats.
        fn needs(m: *@This(), f: C.Function, formats: []const Type) !void {
            if (!f.dispatch) if (f.ret) |r| try m.use(r);
            try m.marks.formats(formats);
            try m.addFormats(formats);
        }

        /// Records that the body being visited formats each of `ts` (see `compiles`).
        fn addFormats(m: *@This(), ts: []const Type) !void {
            const list = if (m.compiles()) &m.formats else if (m.every) &m.unreached_formats else return;
            for (ts) |x| if (std.mem.indexOfScalar(Type, list.items, x) == null) try list.append(m.arena, x);
        }

        /// Records that the body being visited holds a value of type `t` (see `compiles`).
        fn use(m: *@This(), t: Type) error{OutOfMemory}!void {
            if (t == .err) return;
            const b = t.base();
            if (b.isUnion()) {
                try m.use(b.unionValue());
                return m.use(b.unionError());
            }
            const i = b.namedIndex() orelse return;
            try m.marks.add(.{ .held = i });
            if (!m.compiles()) {
                if (m.every) try m.unreached_used.put(m.arena, i, {});
                return;
            }
            if ((try m.used.getOrPut(m.arena, i)).found_existing) return;
            try m.pending.append(m.arena, i);
        }

        /// Adds what each type used holds, in place or through a field: its fields, its
        /// variants' and its type arguments, as a list's items, but not a raw pointer's
        /// target, which holding the pointer never drops, clones or compares (what reads or
        /// frees it through `std::ptr` holds a value of it, in an instance of its own).
        /// An `indirect` field is owned, so follow it like an in-place field. `use` queues
        /// each type only once, including when a field leads back to it.
        fn holdAll(m: *@This()) error{OutOfMemory}!void {
            while (m.pending.pop()) |i| {
                const info = m.table.typeAt(i).*;
                if (info.open or info.param or info.pointer) continue;
                for (info.args) |a| try m.use(a);
                for (info.fields) |f| try m.use(f.type);
                for (info.variants orelse &.{}) |v| for (v.fields) |f| try m.use(f.type);
            }
        }

        pub fn omitCall(m: *@This(), c: C.Call) error{OutOfMemory}!bool {
            // Don't elide evaluation of nonlocal expressions, even for a no-op check.
            if (c.through != null or c.type_args.len != 1) return false;
            switch (privateCheck(m.table.sigAt(c.func)) orelse return false) {
                .heap => {
                    if (c.args.len != 1 or c.args[0].kind != .local) return false;
                    return m.omitted(c.func, !(try m.ty(c.type_args[0])).isFloat());
                },
                .reader => {
                    for (c.args) |arg| if (arg.kind != .local) return false;
                    return m.omitted(c.func, !m.buffersHttpBody(try m.ty(c.type_args[0])));
                },
            }
        }

        inline fn omitted(m: *@This(), target: u32, omit: bool) error{OutOfMemory}!bool {
            if (omit) if (if (observe) m.resolution else null) |r| try r.note(.{ .elided = target });
            return omit;
        }

        pub fn call(m: *@This(), c: C.Call) error{OutOfMemory}!u32 {
            const target = try m.callVia(c, null);
            try m.marks.add(.{ .function = target });
            if (if (observe) m.resolution else null) |r| try r.note(.{ .direct = target });
            return target;
        }

        pub fn observeIndirect(m: *@This()) error{OutOfMemory}!void {
            try m.marks.add(.unknown);
            if (if (observe) m.resolution else null) |r| try r.note(.indirect);
        }

        pub const finishBody = if (observe) endBody else null;

        inline fn endBody(m: *@This()) error{OutOfMemory}!void {
            if (m.resolution) |r| try r.note(.body);
        }

        pub inline fn replayed(m: *@This()) error{OutOfMemory}!void {
            if (if (observe) m.resolution else null) |r| try r.finish(m.table.receipt.?, .cached);
        }

        /// The private check in std's buffered reader, not a requirement of `Reader`.
        /// Only a response body needs the check, including under another buffered reader.
        fn buffersHttpBody(m: *const @This(), source: Type) bool {
            const types = m.table.types();
            var t = source;
            while (t.namedIndex()) |i| {
                const d = infoAt(types, infoAt(types, i).decl(i)).*;
                if (!d.src.in_std) break;
                if (std.mem.eql(u8, d.name, "http::Body")) return true;
                if (!std.mem.eql(u8, d.name, "std::BufferedReader") or infoAt(types, i).args.len != 1) break;
                t = infoAt(types, i).args[0];
            }
            return false;
        }

        /// `call`, of an instance called through `via` if it makes it.
        fn callVia(m: *@This(), c: C.Call, via: ?Types.Route) error{OutOfMemory}!u32 {
            const called = m.table.sigAt(c.func).*;
            // A function a constraint grants: the type argument's own.
            if (called.kind == .constraint) {
                const given = try m.ty(Type.ofNamed(called.owner.?));
                const on = given.namedIndex() orelse return m.builtinImplementation(given, called.short, c.func, .constraint);
                if (m.table.typeAt(on).param) return c.func;
                return m.implementation(on, called.short, c.func, .constraint);
            }
            if (c.type_args.len == 0) {
                if (m.reached) try m.reach(c.func);
                return c.func;
            }
            // One `endlessCalls` reported, or whose instances were found to nest without end:
            // an error where a test reaches it, so its instances would be compiled nowhere.
            // Made, each might make two bigger ones, up to 2^`Types.max_size`.
            if (std.mem.indexOfScalar(u32, m.table.list.endless_fns.items, c.func) != null or m.table.list.endlessFn(&called, m.reached)) return c.func;
            const args = try m.arena.alloc(Type, c.type_args.len);
            for (c.type_args, args) |a, *o| o.* = try m.ty(a);
            if (args.len == 1 and called.src.in_std and std.mem.eql(u8, called.src.name, "std/streams.kova") and
                std.mem.eql(u8, called.short, "check_reader_time") and m.buffersHttpBody(args[0]))
            {
                const check = try m.implementation(args[0].namedIndex().?, "check_read_time", c.func, .constraint);
                if (check != c.func) return check;
            }
            try m.maybeOfOptional(c, args);
            const root: ?Root = if (m.instance) |x| x.root else if (c.location() orelse m.args_of) |l| .{ .loc = l, .func = c.func, .args = args, .caller = m.caller, .from = m.caller_index } else null;
            try m.optionalOnWire(c, args, root);
            if (m.by_args.get(.{ .generic = c.func, .args = args })) |at| {
                const x = &m.made.items[at];
                // Made for a body no test reaches, and now reached: it is compiled, and so is
                // each instance it calls, so its body is visited again, its errors shown at
                // this call.
                if (m.reached and !C.functionRow(m.rows, x.index).reached) x.root = root;
                if (m.reached) try m.reach(x.index);
                return x.index;
            }
            const sig = m.table.sigAt(c.func).*;
            const types = m.table.list;
            const template = C.functionRow(m.rows, c.func);
            const identity = if (m.emit) try @import("body_identity.zig").instance(m.arena, types.typeSlice(), &types.packages, template.identity, args) else null;
            const record = if (m.unchecked.pack) |lib| if (sig.src.in_std and sig.operator == null) lib.function(identity) else null else null;
            if (record == null) {
                // Its body is checked as any is, blamed on no instance.
                const blame = types.blame;
                types.blame = null;
                _ = try m.unchecked.check(m.rows, c.func);
                types.blame = blame;
            }
            var f = C.functionRow(m.rows, c.func).*;
            f.identity = identity;
            f.generic = false;
            f.reached = m.reached;
            f.ret = if (sig.ret) |r| try types.subst(r, sig.type_params, args) else null;
            var parent = if (types.blame) |b| b.made_by else null;
            if (sig.owner_type) |o| {
                // `subst` may add an instance, which moves `types.typeSlice()`.
                const owner = try types.subst(o, sig.type_params, args);
                if (owner.namedIndex()) |k| {
                    if (m.emit) f.owner = types.typeAt(k).name;
                    // An implicit method specializes on its receiver alone.
                    // Follow the instance that made that type, not a body
                    // passing a fixed, already concrete type as an interface.
                    if (via != null) parent = types.typeAt(k).made_by;
                }
            }
            const index: u32 = @intCast(m.rows.count());
            if (record) |r| try m.unchecked.link(&f, r, c.func, args);
            const receipt_root: RootKey = .{ .ordinal = @intCast(c.func) };
            const admission = if (observe) seen: {
                const l = m.table.receipt.?;
                try l.instance(index, c.func, args);
                try l.expectBody(m.table, receipt_root, args, null);
                break :seen try l.admit(m.table, receipt_root, args, .discover);
            } else null;
            if (@import("../result_hashes.zig").active) |dump| {
                if (record != null) try dump.keys.?.linkedInstance(c.func) else try dump.keys.?.instance(c.func, args);
            }
            try m.rows.local.append(m.arena, f);
            const at: u32 = @intCast(m.made.items.len);
            try m.by_args.put(m.arena, .{ .generic = c.func, .args = args }, at);
            try m.by_index.put(m.arena, index, at);
            try m.made.append(m.arena, .{ .func = c.func, .args = args, .index = index, .parent = parent, .via = via, .root = root });
            if (record == null) try m.enqueue(index);
            if (observe) {
                const l = m.table.receipt.?;
                try l.observe(admission, if (record == null) .discovered else .linked, null);
                if (record != null) try l.status(m.table, receipt_root, args, .linked);
            }
            return index;
        }

        /// Reports `c`, a call in the body of an instance, of a function that hands out
        /// `?mut V` given `args` that make `V` an optional: `?mut ?u32` is not supported
        /// even when written directly (`calls.zig`). Shown at the call that
        /// makes the instance (`Root`), once, else at `c`.
        fn maybeOfOptional(m: *@This(), c: C.Call, args: []const Type) !void {
            const called = m.table.sigAt(c.func).*;
            const instance = m.instance orelse return;
            if (called.place != .maybe) return;
            const types = m.table.list;
            const ret = try types.subst(called.ret.?, called.type_params, args);
            if (ret == .err or ret.depth() <= 1) return;
            // Every call written has its `loc`; one the compiler makes hands out no place.
            const inner = c.location() orelse return;
            const at = if (instance.root) |r| r.loc else inner;
            const src = m.table.source(at.file) orelse return;
            const d = types.diags;
            const hands = try typeNameIn(m.arena, types.typeSlice(), called.ret.?, src);
            const in = try m.instanceName(instance.func, instance.args, src);
            const how = if (instance.root) |r| try d.print("`{s}`{s}, made by this call, calls it at {s}:{d}, where", .{ in, if (r.func == instance.func and std.mem.eql(Type, r.args, instance.args)) "" else try d.print(", reached from `{s}`", .{try m.instanceName(r.func, r.args, src)}), inner.file, inner.line }) else try d.print("in `{s}`", .{in});
            const message = try d.print("`{s}` hands out `?mut {s}`, and {s} it is `?mut {s}`: a place that may be absent and holds an optional is not built", .{ try namedIn(m.arena, types.typeSlice(), called, src), hands[1..], how, try typeNameIn(m.arena, types.typeSlice(), ret.item(), src) });
            try @import("../result_hashes.zig").noteDiagnostic();
            // Copied again once reached: one error, which is no longer `unreached`.
            for (d.items.items) |*x| if (x.line == at.line and x.col == at.col and std.mem.eql(u8, x.file, at.file) and std.mem.eql(u8, x.message, message)) {
                if (m.reached) x.unreached = null;
                return;
            };
            try d.add(src, src.line_starts[at.line - 1] + at.col - 1, "not-built", message, "keep values that aren't optional in the container, so the type argument isn't optional; or hand out the optional's place by a function that returns `mut V in m`, which the caller tests and sets");
            if (!m.reached) d.items.items[d.items.items.len - 1].unreached = if (instance.root) |r| r.caller orelse in else in;
        }

        /// Reports `c`, a call of the walk's reader or writer of an optional or of a
        /// `serde::Presence`, given `args`, which make its `T` an optional: a `??String` on
        /// the wire, or a `serde::Presence<?String>`, has no form there, where a null is one
        /// null, so the inner optional's null would read back as the outer's. The walk takes an
        /// optional through these helpers or ?T.serialize, so this
        /// one check covers a type's own code, the code the compiler writes for a generic
        /// type's `?T` field, and `?T`'s own functions, whatever instance gives `T` its
        /// optional; a `??T` a call names is refused before, by `?T`'s line
        /// (`Types.unmetLine`). Shown once, where the writer can change it (`wireSpot`).
        fn optionalOnWire(m: *@This(), c: C.Call, args: []const Type, root: ?Root) !void {
            const called = m.table.sigAt(c.func).*;
            if (called.kind != .declared or !called.src.in_std) return;
            const helper = std.mem.eql(u8, called.src.name, "std/serde/serde.kova");
            const write_presence = helper and std.mem.eql(u8, called.short, "write_presence");
            const presence = write_presence or (helper and std.mem.eql(u8, called.short, "presence"));
            const writes = write_presence or (std.mem.eql(u8, called.src.name, "std/builtin.kova") and
                std.mem.eql(u8, called.short, "serialize") and (called.owner_type orelse @as(Type, .err)).isOptional());
            if (!presence and !writes and !(helper and std.mem.eql(u8, called.short, "optional"))) return;
            if (args.len != 1 or args[0] == .err or !args[0].isOptional()) return;
            const spot = try m.wireSpot(c, root) orelse return;
            const src = spot.src;
            const types = m.table.list;
            const d = types.diags;
            const inner = try typeNameIn(m.arena, types.typeSlice(), args[0], src);
            const shown = if (presence) try d.print("serde::Presence<{s}>", .{inner}) else try d.print("?{s}", .{inner});
            const verb = if (writes) "writes" else "reads";
            const in = try m.instanceName(c.func, args, src);
            // Where it is made, and the instance whose body takes it there, when not the call.
            const through = through: {
                const x = m.instance orelse break :through "";
                if (x.func == c.func and std.mem.eql(Type, x.args, args)) break :through "";
                if (spot.root) |r| if (x.func == r.func and std.mem.eql(Type, x.args, r.args)) break :through "";
                break :through try d.print(" in `{s}`", .{try m.instanceName(x.func, x.args, src)});
            };
            // The root's instance, when it isn't the call's own.
            const made: ?[]const u8 = if (spot.root) |r| (if (r.func == c.func and std.mem.eql(Type, r.args, args)) null else try m.instanceName(r.func, r.args, src)) else null;
            const how = if (spot.field) |f|
                try d.print("`{s}` is {f}, whose {s} {s}", .{ f.name, diag.an(try typeNameIn(m.arena, types.typeSlice(), f.type, src)), if (spot.root) |r| try d.print("`{s}`", .{try m.instanceName(r.func, r.args, src)}) else "code", verb })
            else if (made) |r|
                try d.print("`{s}`, made by this call, {s}", .{ r, verb })
            else
                try d.print("`{s}` {s}", .{ in, verb });
            const message = if (presence)
                try d.print("{s} {f}{s}: a `serde::Presence` has a null of its own, `Null`, and on the wire a null is one null, so a value that is null would read back as `Null`", .{ how, diag.an(shown), through })
            else
                try d.print("{s} {f}{s}, an optional of an optional, which has no form on the wire: a null is one null there, so the inner optional's null would read back as the outer's", .{ how, diag.an(shown), through });
            const item = try typeNameIn(m.arena, types.typeSlice(), args[0].base(), src);
            // A struct holding `T` as a field, where `T` is an optional of an optional itself,
            // has the same hole: past two nulls, an enum.
            const fix = if (presence)
                try d.print("make it `serde::Presence<{s}>`, whose `Absent`, `Null` and value are told apart; for a state more, an enum of its own with a variant for each", .{item})
            else if (args[0].depth() == 1)
                try d.print("tell the two nulls apart in a type of its own: a struct holding the inner optional as a field (`value: {s}`), or an enum with a variant for each state; for a field whose key may be left out, `serde::Presence<{s}>` (absent, null or a value)", .{ inner, item })
            else
                "tell the nulls apart in a type of its own: an enum with a variant for each state";
            const lc = src.lineCol(spot.at);
            try @import("../result_hashes.zig").noteDiagnostic();
            // Copied again once reached: one error, which is no longer `unreached`; and one a
            // place, as of `serde::presence`, which reads its value by `serde::optional`.
            for (d.items.items) |*x| if (x.line == lc.line and x.col == lc.col and std.mem.eql(u8, x.file, src.name) and std.mem.eql(u8, x.name, "wire-type")) {
                if (m.reached) x.unreached = null;
                return;
            };
            try d.add(src, spot.at, "wire-type", message, fix);
            if (!m.reached) d.items.items[d.items.items.len - 1].unreached = if (root) |r| r.caller orelse in else in;
        }

        /// Where an error an instance's body gives is shown (see `optionalOnWire`): at the call
        /// that makes the instance (`Root`); where that call is in code the compiler wrote from
        /// a type's marks, at the type's field whose type holds what it calls; else at `c`, or
        /// the instance's name. Null where none is in a file of the build.
        fn wireSpot(m: *@This(), c: C.Call, root: ?Root) !?struct { src: *const diag.Source, at: u32, root: ?Root = null, field: ?TypeInfo.Field = null } {
            const written = @import("wire.zig").written_prefix;
            if (root) |r| {
                if (!std.mem.startsWith(u8, r.loc.file, written)) {
                    if (m.unitAt(r.loc)) |at| return .{ .src = at.src, .at = at.at, .root = r };
                } else if (if (r.from) |from| m.table.sigAt(from).owner else null) |k| {
                    const info = m.table.typeAt(k).*;
                    // What the written call names: its instance's type, and its type arguments.
                    var held: std.ArrayList(Type) = .empty;
                    const sig = m.table.sigAt(r.func).*;
                    if (sig.owner_type) |o| try held.append(m.arena, try m.table.list.subst(o, sig.type_params, r.args));
                    try held.appendSlice(m.arena, r.args);
                    var fields: std.ArrayList(TypeInfo.Field) = .empty;
                    try fields.appendSlice(m.arena, info.fields);
                    for (info.variants orelse &.{}) |v| try fields.appendSlice(m.arena, v.fields);
                    for (fields.items) |f| for (held.items) |h| if (holds(m.table.types(), f.type, h))
                        return .{ .src = info.src, .at = f.start, .root = r, .field = f };
                    return .{ .src = info.src, .at = info.name_start, .root = r };
                }
            }
            if (c.location()) |l| if (!std.mem.startsWith(u8, l.file, written)) if (m.unitAt(l)) |at| return .{ .src = at.src, .at = at.at };
            const x = m.instance orelse return null;
            const sig = m.table.sigAt(x.func).*;
            return .{ .src = sig.src, .at = sig.name_start };
        }

        /// The source of the build `l` is in, and its byte there.
        fn unitAt(m: *const @This(), l: C.Loc) ?struct { src: *const diag.Source, at: u32 } {
            const src = m.table.source(l.file) orelse return null;
            return .{ .src = src, .at = src.line_starts[l.line - 1] + l.col - 1 };
        }

        /// The name of the instance of function `func` for `args`, as `reader` writes it:
        /// `Slots<?u32>.find`, `fill<?u32>`.
        fn instanceName(m: *@This(), func: u32, args: []const Type, reader: *const diag.Source) ![]const u8 {
            const sig = m.table.sigAt(func).*;
            const types = m.table.list;
            const name = if (sig.owner_type) |o| name: {
                const owner = try types.subst(o, sig.type_params, args);
                break :name try types.diags.print("{s}.{s}", .{ try typeNameIn(m.arena, types.typeSlice(), owner, reader), sig.short });
            } else spelledIn(reader, sig.src, sig.name);
            const own_args = args[sig.owner_type_params..];
            if (own_args.len == 0) return name;
            return types.diags.print("{s}<{s}>", .{ name, try typeArgsText(m.arena, types.typeSlice(), own_args, reader) });
        }

        /// A body first reached here (for example through a witness) did not
        /// contribute its callback edges to the checker's initial reach walk.
        pub fn observeCAddress(m: *@This(), symbol: []const u8) error{OutOfMemory}!void {
            if (!m.reached) return;
            const types = m.table.list;
            for (types.files) |file| {
                const header = file.c orelse continue;
                for (header.callbacks.items) |cb| {
                    if (std.mem.eql(u8, cb.symbol, symbol)) return m.reach(cb.func);
                }
            }
            for (types.fn_entries.items) |entry| {
                if (entry.target == .kova and std.mem.eql(u8, entry.symbol, symbol)) return m.reach(entry.target.kova);
            }
        }

        /// The function a function value names, of type `t`: of a generic one, the instance
        /// for its type arguments, and of one a constraint grants, the type argument's own.
        /// Where `t` takes with `own` a value the function borrows, the value is the
        /// address of a thunk, which calls it and drops that value (see `C.Module.thunks`).
        /// So is one that takes with `own` what `t` borrows, plain data of a type argument's
        /// (see `Types.function`): C may pass the borrow by address, and the thunk a copy.
        pub fn funcValue(m: *@This(), x: @FieldType(C.Expr.Kind, "func"), t: Type) error{OutOfMemory}!u32 {
            const f = try m.call(.{ .func = x.func, .args = &.{}, .type_args = x.type_args });
            if (if (observe) m.resolution else null) |r| try r.note(.{ .value = f });
            const ft = m.table.list.funcOf(t).?;
            const sig = m.table.sigAt(x.func).*;
            if (m.instance) |instance| try m.checkCallbackValue(instance, sig, ft);
            if (!m.emit) return f;
            const locals = C.functionRow(m.rows, f).body.locals;
            const thunk = for (ft.modes, 0..) |mode, k| {
                if ((mode == .own) != locals[k].own and mode != .mut) break true;
            } else false;
            if (thunk) {
                const seen = for (m.thunks.items) |th| {
                    if (th.func == f and th.type == t) break true;
                } else false;
                if (!seen) try m.thunks.append(m.arena, .{ .func = f, .type = t });
            }
            return f;
        }

        /// A function value checked while its type was open can acquire a borrowed
        /// callback parameter after substitution. A bare type parameter must still
        /// hold a declared value: it may store it or pass it to `#c(blocks)` by name,
        /// even when this function itself isn't marked.
        fn checkCallbackValue(m: *@This(), instance: Made, sig: Signature, ft: Types.FuncType) !void {
            const types = m.table.list;
            const layoutChanges = @import("functions.zig").callbackLayoutChanges;
            for (sig.params, ft.params, ft.modes) |p, t, mode| {
                if (!layoutChanges(types, p, t, mode)) continue;
                const enclosing = m.table.sigAt(instance.func).*;
                var src = enclosing.src;
                var at = enclosing.name_start;
                if (instance.root) |r| if (m.unitAt(r.loc)) |site| {
                    src = site.src;
                    at = site.at;
                };
                const d = types.diags;
                const in = try m.instanceName(instance.func, instance.args, src);
                const name = try namedIn(m.arena, types.typeSlice(), sig, src);
                const callback = try typeNameIn(m.arena, types.typeSlice(), t, src);
                const message = if (sig.c_call_mark == .blocks)
                    try d.print("`{s}` uses `#c(blocks)` function `{s}` as a value whose parameter `{s}` borrows {f}, so an anonymous function could go to another thread", .{ in, name, p.name, diag.an(callback) })
                else
                    try d.print("`{s}` uses `{s}` as a value whose parameter `{s}` borrows {f} and may receive an anonymous function, but `{s}` takes only declared functions for that parameter", .{ in, name, p.name, diag.an(callback), name });
                const lc = src.lineCol(at);
                for (d.items.items) |*item| {
                    if (item.line == lc.line and item.col == lc.col and std.mem.eql(u8, item.file, src.name) and std.mem.eql(u8, item.message, message)) {
                        if (m.reached) item.unreached = null;
                        break;
                    }
                } else {
                    try d.add(src, at, "callback-value", message, try d.print("call `{s}` by name with a declared function for `{s}`, rather than using `{s}` as a function value", .{ name, p.name, name }));
                    if (!m.reached) d.items.items[d.items.items.len - 1].unreached = if (instance.root) |r| r.caller orelse in else in;
                }
                return;
            }
        }

        /// The function named `name` of struct or enum `i`, which gives it a function of an
        /// interface it implements: of a generic type, its instance for `i`'s type arguments.
        /// `missing` when it has none, which has had its error, so nothing is compiled.
        /// For a table slot or constraint, `missing` also gives the required signature.
        /// `via`: what calls it (see `Made`).
        fn implementation(m: *@This(), i: u32, name: []const u8, missing: u32, via: Types.Route) error{OutOfMemory}!u32 {
            const written = m.table.findAttached(i, name) orelse return missing;
            const want = m.table.sigAt(missing).*;
            const f = switch (want.kind) {
                .dispatch, .constraint, .required => twins.forMark(m.table.sigAt(written).*, written, want.arrow()),
                .declared => written,
            };
            return m.instantiateImplementation(i, f, missing, via);
        }

        fn instantiateImplementation(m: *@This(), i: u32, f: u32, missing: u32, via: Types.Route) error{OutOfMemory}!u32 {
            if (m.table.sigAt(f).type_params.len == 0) {
                if (m.reached) try m.reach(f);
                return f;
            }
            const args = m.table.typeAt(i).args;
            // A malformed implementation may declare type parameters the type does not
            // give. Its signature has had its error; do not instantiate it in recovery.
            if (m.table.sigAt(f).type_params.len != args.len) return missing;
            return m.callVia(.{ .func = f, .args = &.{}, .type_args = args }, via);
        }

        /// The function named `name` that built-in type `t` gives an interface its line names
        /// (see `Types.lineOf`): the one `std` attaches to `t`, or of `?T`'s, its instance for
        /// `t`'s item. `missing` when there is none, as `implementation`.
        fn builtinImplementation(m: *@This(), t: Type, name: []const u8, missing: u32, via: Types.Route) error{OutOfMemory}!u32 {
            const want = m.table.sigAt(missing).*;
            const optional = t.isOptional();
            const written = for (m.table.builtins) |k| {
                const sig = m.table.sigAt(k).*;
                if (!std.mem.eql(u8, sig.short, name)) continue;
                const o = sig.builtin().?;
                if (if (optional) o.isOptional() and sig.owner_type_params == 1 else o == t) break k;
            } else return missing;
            const f = switch (want.kind) {
                .dispatch, .constraint, .required => twins.forMark(m.table.sigAt(written).*, written, want.arrow()),
                .declared => written,
            };
            if (optional) return m.callVia(.{ .func = f, .args = &.{}, .type_args = &.{t.item()} }, via);
            if (m.reached) try m.reach(f);
            return f;
        }

        /// The table of `impl`, a struct or an enum, borrowed as interface `iface`, made the
        /// first time, after those of the interfaces `iface` extends. The functions it
        /// names are reached where a reached body passes it as `iface`. Every interface has `format`,
        /// which the table fills with the `format` the C writes for `impl`, its own or the
        /// compiler's, so only a type borrowed as an interface has it compiled. Of `std::Format`,
        /// which every type implements, `impl` may be any type, an interface included.
        /// `.err` for an instance too big to make, whose `endless-instance` error is reported:
        /// it has no table, and the body that passes it is not compiled. A body whose C isn't
        /// written passes a value through no table either, but the instances it would call are made,
        /// for their errors.
        pub fn tableOf(m: *@This(), impl: Type, iface: u32) error{OutOfMemory}!u32 {
            if (impl == .err) return m.resolvedWitness(impl, iface, .{ .unadmitted = &.{} });
            // A generic body can pass a `?T` as `Serialize` before it knows `T` is
            // optional. Don't cache that invalid table: each use must reach the
            // optional writer's check at the call that instantiated the body.
            const invalid_optional = m.table.invalidOptionalWitness(impl, iface);
            for (m.tables.items, 0..) |t, k| if (t.impl == impl and t.iface == iface) {
                if (m.reached or m.marks.active) try m.reachTable(@intCast(k));
                return m.resolvedWitness(impl, iface, .{ .selected = @intCast(k) });
            };
            const it = m.table.typeAt(iface).iface.?;
            const bases = try m.arena.alloc(u32, it.ancestors.len);
            for (it.ancestors, bases) |a, *b| b.* = try m.tableOf(impl, a);
            const fns = try m.arena.alloc(?u32, it.slots.len);
            // Every table holds what writes the type's literal form, and its text.
            try m.addFormats(&.{impl});
            for (it.slots, fns) |x, *f| {
                if (x.format) {
                    f.* = null;
                    continue;
                }
                f.* = if (impl.namedIndex()) |k|
                    try m.implementation(k, x.decl.name.text, x.sig, .table)
                else
                    try m.builtinImplementation(impl, x.decl.name.text, x.sig, .table);
                try m.marks.add(.{ .function = f.*.? });
            }
            if (invalid_optional or !m.compiles()) return m.resolvedWitness(impl, iface, .{ .unadmitted = fns });
            try m.tables.append(m.arena, .{ .iface = iface, .impl = impl, .fns = fns, .bases = bases });
            return m.resolvedWitness(impl, iface, .{ .selected = @intCast(m.tables.items.len - 1) });
        }

        inline fn resolvedWitness(m: *@This(), impl: Type, iface: u32, result: @import("body_receipt.zig").Resolution.Witness) error{OutOfMemory}!u32 {
            if (if (observe) m.resolution else null) |r| try r.note(.{ .witness = .{ .impl = impl, .iface = iface, .result = result, .tables = m.tables.items } });
            return switch (result) {
                .selected => |id| id,
                .unadmitted => 0,
            };
        }

        /// Reaches the functions table `k` names, and those of its bases.
        fn reachTable(m: *@This(), k: u32) !void {
            const t = m.tables.items[k];
            for (t.bases) |b| try m.reachTable(b);
            for (t.fns) |f| if (f) |i| {
                if (m.reached) try m.reach(i);
                try m.marks.add(.{ .function = i });
            };
        }

        pub inline fn hashed(m: *@This()) void {
            if (m.reached) m.hashes = true;
            if (if (observe) m.resolution else null) |r| r.hashed();
        }

        inline fn enqueue(m: *@This(), index: u32) error{OutOfMemory}!void {
            if (observe) {
                const l = m.table.receipt.?;
                const x = m.made.items[m.by_index.get(index).?];
                const admission = try l.admit(m.table, .{ .ordinal = @intCast(x.func) }, x.args, .resolve);
                try m.queued_receipts.append(l.a, admission);
            }
            try m.queue.append(m.arena, index);
        }

        /// Visits each instance made, and each it makes in turn.
        fn drain(m: *@This()) !void {
            var bindings: instances.DefaultBindings = .empty;
            defer bindings.deinit(m.table.list.arena);
            const was = m.reached;
            defer m.reached = was;
            while (m.queue.pop()) |index| {
                const admission = if (observe) m.queued_receipts.pop().? else {};
                const observation = try @import("../result_hashes.zig").watch(.{ .function = index }, "instance");
                defer if (observation) |watcher| watcher.end();
                const made = m.by_index.get(index).?;
                const x = m.made.items[made];
                const root: RootKey = .{ .ordinal = @intCast(x.func) };
                const f = C.functionRow(m.rows, index).*;
                const sig = m.table.sigAt(x.func).*;
                m.from = sig.type_params;
                m.to = x.args;
                m.reached = f.reached;
                m.table.list.blame = .{ .src = sig.src, .at = sig.name_start, .name = ownName(sig), .kind = .function, .made_by = made, .reached = f.reached, .via = x.via orelse .constraint };
                if (x.via != null and m.growing(x)) {
                    try m.table.list.reportGrowth(m.table.list.blame.?);
                    if (observe) {
                        const l = m.table.receipt.?;
                        try l.observe(admission, .refused, null);
                        try l.status(m.table, root, x.args, .refused);
                    }
                    continue;
                }
                m.instance = x;
                m.marks.active = m.validate_marks;
                const defaults = @import("field_defaults.zig");
                const uses = defaults.usesOf(m.table, x.func);
                const errors = m.table.list.diags.items.items.len;
                try defaults.resolveUses(m.table, uses, m.from, m.to, &bindings);
                const source = C.functionRow(m.rows, x.func).body;
                const payload = observe and (!m.unchecked.erred[x.func] or source.stmts.len != 0);
                const materialize = m.emit and f.reached;
                const body = if (observe) try m.resolveBody(root, source, .{ .defaults = &bindings, .materialize = materialize, .admission = admission }, payload) else try m.walkBody({}, source, materialize, &bindings, null, {});
                if (body == .copied) {
                    const dst = try m.rows.edit(m.arena, index);
                    dst.body = if (observe) body.copied.body else body.copied;
                    if (observe) try m.published(body.copied);
                }
                if (observe) {
                    const l = m.table.receipt.?;
                    const edits = m.table.list.diags.items.items[errors..];
                    if (payload and body == .copied) {
                        try l.recordSpecialization(m.table, root, x.args, body.copied.body, m.tables.items, edits);
                    } else try l.record(m.table, root, x.args, if (payload) .validated else .refused, null, edits, null);
                }
                try m.needs(C.functionRow(m.rows, index).*, body.formats());
                try m.recordErrors(errors, m.unchecked.erred[x.func]);
                try m.marks.finish(index);
            }
            m.from = &.{};
            m.to = &.{};
            m.table.list.blame = null;
            m.instance = null;
        }

        /// Where the body just visited, its errors in `diags` from `errors` on, or the body it
        /// is a copy of (`erred`) has an error, what it reaches is unknown (`Unchecked.erred`).
        fn recordErrors(m: *@This(), errors: usize, erred: bool) !void {
            if (erred or @import("tables.zig").hasError(m.table.list.diags.items.items[errors..])) try m.marks.add(.unknown);
        }

        const Receipt = @import("body_receipt.zig");
        const Admission = if (observe) ?Receipt.Lane.Admission else void;
        const Copied = if (observe) struct { body: C.Body, admission: Admission } else C.Body;
        const Walked = union(enum) {
            copied: Copied,
            validated: []const Type,

            fn formats(w: Walked) []const Type {
                return switch (w) {
                    .copied => |b| (if (observe) b.body else b).formats,
                    .validated => |ts| ts,
                };
            }
        };

        fn published(m: *@This(), b: Copied) error{OutOfMemory}!void {
            try m.table.receipt.?.observe(b.admission, .published, null);
        }

        const InstanceWalk = struct { defaults: *const instances.DefaultBindings, materialize: bool, admission: Admission };

        inline fn resolveBody(m: *@This(), root: RootKey, b: C.Body, inst: ?InstanceWalk, payload: bool) !Walked {
            if (observe) {
                const l = m.table.receipt.?;
                const admission = if (inst) |x| x.admission else try l.admit(m.table, root, null, .resolve);
                if (admission) |id| return m.resolveObserved(l, id, root, b, inst, payload);
            }
            return m.resolve(root, b, inst, payload);
        }

        // Keep the recorder and its hash scratch off the default stack path.
        noinline fn resolveObserved(m: *@This(), l: *Receipt.Lane, admission: Receipt.Lane.Admission, root: RootKey, b: C.Body, inst: ?InstanceWalk, payload: bool) !Walked {
            var scratch: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
            defer scratch.deinit();
            var resolution: Receipt.Resolution = .init(l, m.table, scratch.allocator(), admission);
            m.resolution = &resolution;
            defer m.resolution = null;
            return m.resolve(root, b, inst, payload);
        }

        inline fn resolve(m: *@This(), root: RootKey, b: C.Body, inst: ?InstanceWalk, payload: bool) !Walked {
            if (inst) |x| return m.walkBody(if (observe) root else {}, b, x.materialize, x.defaults, null, if (observe) payload else {});
            return m.declaredBody(root, b, if (observe) payload else {});
        }

        fn declaredBody(m: *@This(), root: RootKey, b: C.Body, payload: if (observe) bool else void) !Walked {
            if (@import("../result_hashes.zig").active) |state| if (state.cache) |cache| {
                if (try cache.replay(root, m)) return .{ .validated = b.formats };
                // A summary waiting for its specialization events takes them from this walk.
                if (m.emit) if (try cache.tee(root)) |events| {
                    const outer = m.args_of;
                    defer m.args_of = outer;
                    var tee: Tee = .{ .m = m, .events = events, .args_of = m.args_of };
                    const walked = try m.walkBody(if (observe) root else {}, b, true, &.empty, &tee, payload);
                    try cache.teed(events, &tee.recipes);
                    return walked;
                };
            };
            return m.walkBody(if (observe) root else {}, b, m.emit, &.empty, null, payload);
        }

        const Self = @This();

        /// The specialization walk, its callbacks also told to a summary's
        /// encoder, as a walk of the encoder alone would tell them, and its
        /// statements, expressions and direct calls to the summary's recipes.
        const Tee = struct {
            m: *Self,
            events: *@import("check_cache.zig").Encoder,
            args_of: ?C.Loc,
            recipes: @import("body_replay.zig").Recipes = .{},

            pub const finishBody = if (observe) endTeeBody else null;

            inline fn endTeeBody(t: *Tee) error{OutOfMemory}!void {
                try t.m.endBody();
            }

            pub fn enterStmt(t: *Tee, st: C.Stmt) error{OutOfMemory}!void {
                t.recipes.stmt(st);
            }
            pub fn enterExpr(t: *Tee, x: *const C.Expr) error{OutOfMemory}!void {
                try t.recipes.expression(t.events.scratch, x);
            }

            /// Once the summary can't be published (its recipes need the
            /// checked tree, or an event can't be encoded), the walk goes on alone.
            fn live(t: *const Tee) bool {
                return t.recipes.ok and !t.events.failed;
            }
            fn sync(t: *Tee) void {
                t.m.args_of = t.args_of;
                t.events.args_of = t.args_of;
            }
            pub fn ty(t: *Tee, x: Type) !Type {
                t.sync();
                if (t.live()) _ = try t.events.ty(x);
                return t.m.ty(x);
            }
            pub fn call(t: *Tee, c: C.Call) error{OutOfMemory}!u32 {
                t.sync();
                t.recipes.call();
                if (t.live()) _ = try t.events.call(c);
                return t.m.call(c);
            }
            pub fn funcValue(t: *Tee, x: @FieldType(C.Expr.Kind, "func"), ft: Type) error{OutOfMemory}!u32 {
                t.sync();
                if (t.live()) _ = try t.events.funcValue(x, ft);
                return t.m.funcValue(x, ft);
            }
            pub fn observeCAddress(t: *Tee, symbol: []const u8) error{OutOfMemory}!void {
                try t.events.observeCAddress(symbol);
                try t.m.observeCAddress(symbol);
            }
            pub fn tableOf(t: *Tee, impl: Type, iface: u32) error{OutOfMemory}!u32 {
                t.sync();
                if (t.live()) _ = try t.events.tableOf(impl, iface);
                return t.m.tableOf(impl, iface);
            }
            pub fn observeIndirect(t: *Tee) error{OutOfMemory}!void {
                t.sync();
                t.recipes.ok = false;
                return t.m.observeIndirect();
            }
            pub inline fn hashed(t: *Tee) void {
                if (t.live()) t.events.hashed();
                t.m.hashed();
            }
            /// The encoder's walk would visit the call and find it can't cache it.
            pub fn omitCall(t: *Tee, c: C.Call) error{OutOfMemory}!bool {
                t.sync();
                const omit = try t.m.omitCall(c);
                if (omit) t.events.failed = true;
                return omit;
            }
        };

        fn walkBody(m: *@This(), root: if (observe) RootKey else void, b: C.Body, materialize: bool, defaults: *const instances.DefaultBindings, tee: ?*Tee, payload: if (observe) bool else void) !Walked {
            if (materialize) {
                const publication = if (observe) admit: {
                    const l = m.table.receipt.?;
                    const args = if (m.instance) |x| x.args else null;
                    if (payload) try l.expectBody(m.table, root, args, b);
                    break :admit try l.admit(m.table, root, args, .publish);
                } else {};
                const instance = if (m.instance) |x| x.index else @import("../checked.zig").facts.BodyKey.template;
                const copier: instances.Copier(*@This()) = .{ .arena = m.arena, .ctx = m, .defaults = defaults, .instance = instance };
                const timer = @import("../facts_census.zig").cpuNow;
                const profile = m.table.facts_census;
                const start = if (profile != null) timer() else 0;
                const resolved = if (tee) |t| try (instances.Copier(*Tee){ .arena = m.arena, .ctx = t, .defaults = defaults, .instance = instance }).body(b) else try copier.body(b);
                if (profile) |counts| counts.profile.copy_cpu_ns += timer() - start;
                if (m.table.facts_census) |census| if (m.instance) |x| {
                    const key: @import("../checked.zig").facts.BodyKey = .{ .root = .{ .ordinal = @intCast(x.func) }, .instance = x.index };
                    if (!m.unchecked.erred[x.func]) try census.instance(b, resolved, key);
                };
                if (instances.census) |counts| counts.record(if (m.instance != null) .instance else if (m.caller_index != null) .declaration else .test_, b, resolved);
                if (if (observe) m.resolution else null) |r| try r.finish(m.table.receipt.?, .walked);
                return .{ .copied = if (observe) .{ .body = resolved, .admission = publication } else resolved };
            }
            const validator: instances.Validator(*@This()) = .{ .arena = m.arena, .ctx = m, .defaults = defaults };
            const formats = try validator.body(b);
            if (if (observe) m.resolution else null) |r| try r.finish(m.table.receipt.?, .walked);
            return .{ .validated = formats };
        }
    };
    const count = functions.count();
    // Packed std's marks were checked when it was built. The driver keeps
    // packages with marks on the full conservative reach path.
    const validate_marks = unchecked.pack == null and for (table.localSigs()) |sig| {
        if (sig.c_call_mark != null) break true;
    } else for (tests) |t| {
        if (t.c_call_mark != null) break true;
    } else false;
    var m: Mono = .{ .arena = arena, .table = table, .rows = functions, .every = every, .emit = emit, .visited = try arena.alloc(bool, count), .unchecked = unchecked, .marks = .{ .arena = arena }, .validate_marks = validate_marks };
    @memset(m.visited, false);
    // The functions the calls of the tests and `main` reach (see `check`), then the tests.
    // Visit in ID order, including only materialized library rows. Visits
    // can grow the overlay, so snapshot its keys, not its storage.
    const demanded = try arena.dupe(u32, functions.changed.keys());
    std.mem.sort(u32, demanded, {}, std.sort.asc(u32));
    for (demanded) |i| if (C.functionRow(functions, i).reached) try m.visitDeclared(i);
    for (table.written.start..count) |i| if (C.functionRow(functions, i).reached) try m.visitDeclared(@intCast(i));
    m.reached = true;
    m.caller = null;
    m.caller_index = null;
    if (std_roots) |demand| {
        for (demand.instances.items) |call| _ = try m.callVia(call, .constraint);
        for (demand.witnesses.items) |w| _ = try m.tableOf(w.impl, w.iface);
        for (demand.recipes.items) |recipe| {
            try m.use(recipe.ty.source);
            if (recipe.op == .literal or recipe.op == .text) try m.addFormats(&.{recipe.ty.source});
            if (recipe.op == .hash) m.hashed();
        }
        try m.drain();
    }
    const test_edges: [][]const @import("c_reach.zig").Node = if (validate_marks) try arena.alloc([]const @import("c_reach.zig").Node, tests.len) else &.{};
    for (tests, 0..) |*t, i| {
        const observation = try @import("../result_hashes.zig").watch(.{ .test_body = i }, "test");
        defer if (observation) |watcher| watcher.end();
        m.marks.active = t.c_call_mark != null;
        const errors = table.list.diags.items.items.len;
        const root: RootKey = .{ .ordinal = @intCast(i), .test_ = true };
        const payload = observe and !unchecked.test_erred[i];
        const body = if (observe) try m.resolveBody(root, t.body, null, payload) else try m.declaredBody(root, t.body, {});
        if (body == .copied) {
            t.body = if (observe) body.copied.body else body.copied;
            if (observe) try m.published(body.copied);
        }
        if (observe and body == .copied and payload) {
            try table.receipt.?.recordSpecialization(table, root, null, body.copied.body, m.tables.items, table.list.diags.items.items[errors..]);
        }
        try m.recordErrors(errors, unchecked.test_erred[i]);
        try m.marks.formats(body.formats());
        if (validate_marks) test_edges[i] = try m.marks.take();
        try m.addFormats(body.formats());
        try m.drain();
    }
    var fns: std.ArrayList(TypeFns) = .empty;
    // The types formatted, and those each holds, whose `format` the C writes: only those,
    // so a program that formats nothing compiles no `format`. A type that writes its own
    // has it made here, and the types its body formats join the list, as do those of the
    // instances it makes; the compiler's `format`, which writes the literal form of any
    // type, writes what it holds.
    var n: usize = 0;
    var done: std.AutoHashMapUnmanaged(u32, void) = .empty;
    // Whether the bodies no test reaches have been visited.
    var rest = false;
    // A type's own `format` may hold a value of a type, and its `==`, drop or clone may
    // format one or pass one as `std::Format`, and each reaches functions whose bodies may
    // do the same, so the three are made in turn until none adds any.
    // Save the reached set before `checking` adds diagnostic-only work.
    var live: struct { tables: usize = 0, fns: usize = 0, used: std.AutoHashMapUnmanaged(u32, void) = .empty } = .{};
    var need_hashes = table.prefix != null;
    while (true) {
        while (m.later.pop()) |i| try m.visitDeclared(i);
        m.reached = !m.checking;
        while (n < m.formats.items.len) : (n += 1) {
            const t = m.formats.items[n];
            var held: std.ArrayList(Type) = .empty;
            if (t.isOptional()) {
                try held.append(arena, t.item());
            } else if (t.isUnion()) {
                try held.append(arena, t.unionValue());
                try held.append(arena, t.unionError());
            } else if (t.namedIndex()) |k| {
                const info = table.typeAt(k).*;
                const d = table.typeAt(info.decl(k)).*;
                if (info.pointer or info.iface != null) {
                    // A raw pointer is written as `*`.
                } else {
                    // A type's own `format` gives its text, and the compiler's still writes
                    // its literal form, with what it holds, but for a type of `std` whose
                    // own writes both (see `Table.formatIsLiteral`).
                    const own = d.std_ifaces.contains(.format) and table.findAttached(k, "format") != null;
                    if (own) {
                        const instance = try m.implementation(k, "format", table.findAttached(k, "format").?, .format);
                        try m.drain();
                        try fns.append(arena, .{ .type = k, .format = instance });
                    }
                    if (own and table.formatIsLiteral(k)) {
                        // Its own `format` names what it writes.
                    } else if (table.list.listOf(t)) |l| {
                        try held.append(arena, l.item);
                    } else if (info.variants) |vs| {
                        for (vs) |v| for (v.fields) |f| try held.append(arena, f.type);
                    } else {
                        for (info.fields) |f| try held.append(arena, f.type);
                    }
                }
            }
            try m.addFormats(held.items);
        }
        // Instantiate the comparisons, hash, cleanup and clone of types whose values a
        // compiled body holds, even through fields. A type that is only named, as
        // `List<u8>` in the signature of a generic function of `std`, has none compiled.
        // One made may hold more types, or make more instances, so the types are read again
        // until none used is left.
        while (true) {
            try m.holdAll();
            var made = false;
            var k: u32 = 0;
            while (k < table.types().len) : (k += 1) {
                if (!m.used.contains(k) or done.contains(k)) continue;
                try done.put(arena, k, {});
                made = true;
                const info = table.typeAt(k).*;
                if (info.open or info.param or info.iface != null) continue;
                const d = table.typeAt(info.decl(k)).*;
                var found: TypeFns = .{ .type = k };
                for ([_]StdIface{ .eq, .ord, .hash }) |si| if (d.std_ifaces.contains(si)) {
                    // An instance whose fields don't compare, or don't hash, has neither.
                    if (si == .eq and table.list.unequal(Type.ofNamed(k)) != null) continue;
                    if (si == .hash and !table.list.hashed(Type.ofNamed(k))) continue;
                    if (si == .ord and !table.list.ordered(Type.ofNamed(k))) continue;
                    const f = (if (si.operator()) |op|
                        @import("declared_operators.zig").comparison(&table.operators, table.list, op, Type.ofNamed(k))
                    else
                        table.findAttached(k, si.function())) orelse continue;
                    const instance = try m.instantiateImplementation(k, f, f, switch (si) {
                        .eq => .eq,
                        .ord => .ord,
                        .hash => .hash,
                        .format, .any_thread, .clone => unreachable,
                    });
                    try m.drain();
                    switch (si) {
                        .eq => found.eq = instance,
                        .ord => found.lt = instance,
                        .hash => found.hash = instance,
                        .format, .any_thread, .clone => unreachable,
                    }
                };
                // A type that implements `std::Cleanup` is dropped by its own `cleanup`, and cloned by
                // its own `clone`, if it writes one.
                if (d.drops) for ([_][]const u8{ "cleanup", "clone" }) |name| {
                    const cleanup = std.mem.eql(u8, name, "cleanup");
                    if (!cleanup and table.list.uncloned(Type.ofNamed(k)) != null) continue;
                    const f = table.findAttached(k, name) orelse continue;
                    const instance = try m.implementation(k, name, f, if (cleanup) .drop else .clone);
                    try m.drain();
                    if (std.mem.eql(u8, name, "cleanup")) found.drop = instance else found.clone = instance;
                };
                if (found.eq != null or found.lt != null or found.hash != null or found.drop != null) try fns.append(arena, found);
            }
            if (!made) break;
        }
        // Source checks also validate unused library hashes for errors.
        // A checked library needs them only after a concrete use of hashing.
        if (need_hashes and m.hashes) {
            need_hashes = false;
            if (table.hashing) |h| for ([_]u32{ h.int, h.string, h.mix }) |i| try m.reach(i);
        }
        if (m.later.items.len > 0 or n < m.formats.items.len) continue;
        if (!rest) {
            // The bodies no test reaches, for the errors of the instances they call.
            rest = true;
            for (demanded) |i| try m.visitDeclared(i);
            for (table.written.start..count) |i| try m.visitDeclared(@intCast(i));
            continue;
        }
        if (m.checking or !m.every) break;
        // All that is reached is made. With `every`, also visit the unreached bodies' needs, such as derived `==`,
        // for diagnostics without making them reachable.
        live = .{ .tables = m.tables.items.len, .fns = fns.items.len, .used = try m.used.clone(arena) };
        m.checking = true;
        m.reached = false;
        for (m.unreached_used.keys()) |i| try m.use(Type.ofNamed(i));
        try m.addFormats(m.unreached_formats.items);
    }
    if (!m.checking) live = .{ .tables = m.tables.items.len, .fns = fns.items.len, .used = m.used };
    // A body checked with an error may leave out what it calls: a mark is judged where every
    // body its function reaches was checked clean (`Unchecked.unknown`), whatever is wrong elsewhere.
    if (validate_marks) {
        // Only the mark graph needs any further visits, not emission or the
        // release pass over the implicit operations of unreached types.
        m.emit = false;
        m.every = false;
        m.checking = false;
        try m.marks.validate(&m, tests, test_edges);
    }
    return .{ .tables = m.tables.items[0..live.tables], .fns = fns.items[0..live.fns], .used = live.used, .thunks = m.thunks.items, .hashes = m.hashes, .instances = m.made.items };
}

/// The parameters a type's use declares on an attachment or an operator operand.
pub fn operandTypeParams(arena: Allocator, src: *const diag.Source, o: ast.Name, lt: ?usize) ![]const ast.TypeParam {
    var names: std.ArrayList(ast.TypeParam) = .empty;
    if (lt) |k| {
        var it = std.mem.splitSequence(u8, o.text[k + 1 .. o.text.len - 1], ", ");
        var from = o.start;
        while (it.next()) |written| {
            const colon = std.mem.indexOf(u8, written, ": ");
            const n = written[0 .. colon orelse written.len];
            const at = nameIn(src.text, from, n);
            from = at + @as(u32, @intCast(n.len));
            var constraints: std.ArrayList(ast.Path) = .empty;
            if (colon) |c| {
                var cs = std.mem.splitSequence(u8, written[c + 2 ..], " & ");
                while (cs.next()) |text| {
                    const start = nameIn(src.text, from, text);
                    from = start + @as(u32, @intCast(text.len));
                    try constraints.append(arena, .{ .start = start, .text = text, .segments = @intCast(std.mem.count(u8, text, "::") + 1) });
                }
            }
            try names.append(arena, .{ .name = .{ .text = n, .start = at }, .constraints = constraints.items });
        }
    }
    return names.items;
}

pub fn inheritConstraints(arena: Allocator, diags: *diag.List, store: *Types, src: *const diag.Source, base: []const u8, scope: []const Scoped, params: []const Type, fresh: ?[]const ast.TypeParam) !void {
    const types = store.typeSlice();
    for (scope, params, 0..) |x, p, i| {
        const written_here = if (fresh) |names| names[i] else null;
        const mine = infoAt(types, x.type.namedIndex().?);
        const theirs = infoAt(types, p.namedIndex().?).*;
        mine.is_error = mine.is_error or theirs.is_error;
        if (written_here) |n| for (std.enums.values(Numeric)) |k| if (mine.numeric.contains(k) and theirs.numeric.contains(k)) {
            const at = for (n.constraints) |q| {
                if (std.mem.eql(u8, q.text, k.name())) break q.start;
            } else n.name.start;
            try report(diags, src, at, "inherited-constraint", try diags.print("`{s}` is constrained by `{s}` already, on `{s}`'s declaration, and a function attached to it has the type's constraints without repeating them", .{ n.name.text, k.name(), base }), try diags.print("remove `{s}` here; a constraint written here adds one the type doesn't have", .{k.name()}));
        };
        // What a numeric constraint written here extends is no constraint repeated.
        const implied = mine.numeric.count() > 0;
        mine.numeric.setUnion(theirs.numeric);
        if (written_here) |n| for (std.enums.values(StdIface)) |si| if (mine.std_ifaces.contains(si) and theirs.std_ifaces.contains(si) and !(implied and si != .any_thread)) {
            const written: ?u32 = for (n.constraints) |q| {
                if (std.mem.eql(u8, q.text, si.name())) break q.start;
            } else null;
            // `std::AnyThread` an interface written here extends, as `T: Job`: no
            // repeat of the type's own constraint.
            if (written == null and si == .any_thread and !implied) continue;
            const at = written orelse n.name.start;
            try report(diags, src, at, "inherited-constraint", try diags.print("`{s}` is constrained by `{s}` already, on `{s}`'s declaration, and a function attached to it has the type's constraints without repeating them", .{ n.name.text, si.name(), base }), try diags.print("remove `{s}` here; a constraint written here adds one the type doesn't have", .{si.name()}));
        };
        mine.std_ifaces.setUnion(theirs.std_ifaces);
        if (theirs.constraints.len == 0) continue;
        if (written_here) |n| for (mine.constraints) |c| for (theirs.constraints) |k| if (infoAt(types, k).iface.?.reaches(k, c)) {
            const at = for (n.constraints) |q| {
                if (std.mem.eql(u8, q.text, spelledIn(src, infoAt(types, c).src, infoAt(types, c).name))) break q.start;
            } else n.name.start;
            const via = if (k == c) "" else try diags.print(", which `{s}` extends", .{spelledIn(src, infoAt(types, k).src, infoAt(types, k).name)});
            try report(diags, src, at, "inherited-constraint", try diags.print("`{s}` is constrained by `{s}` already, on `{s}`'s declaration{s}, and a function attached to it has the type's constraints without repeating them", .{ n.name.text, spelledIn(src, infoAt(types, c).src, infoAt(types, c).name), base, via }), try diags.print("remove `{s}` here; a constraint written here adds one the type doesn't have", .{spelledIn(src, infoAt(types, c).src, infoAt(types, c).name)}));
            break;
        };
        var all: std.ArrayList(u32) = .empty;
        try all.appendSlice(arena, theirs.constraints);
        for (mine.constraints) |c| if (std.mem.indexOfScalar(u32, all.items, c) == null) try all.append(arena, c);
        mine.constraints = all.items;
        mine.inherited_constraints = @intCast(theirs.constraints.len);
    }
}

/// The struct a function is declared attached to, as `Point` in `fn Point.new()` and in
/// `fn (p: Point).len()`. Null after an error: it is not a struct of the module.
pub fn attachTo(arena: Allocator, diags: *diag.List, resolver: *Resolver, type_by_name: *const @import("tables.zig").Names, src: *const diag.Source, in_test_file: bool, f: ast.Fn) !?Attached {
    const o = f.owner.?;
    const base = ast.attachmentBase(o.text);
    const lt: ?usize = if (base.len < o.text.len) base.len else null;
    if (typeIndex(resolver.type_by_name, resolver.fileOf(src), base)) |s| {
        resolver.used[s] = true;
        const info = resolver.types.typeAt(s).*;
        if (info.in_test_file and !in_test_file) try testOnlyType(diags, src, .{ .text = base, .start = o.start }, info);
        if (info.alias != null) {
            try report(diags, src, o.start, "alias-attach", try diags.print("`{s}` is a type alias, not a type declaration: it has no functions of its own", .{base}), "attach the function to the original struct or enum in its module, or write a plain function");
            return null;
        }
        if (info.iface != null) {
            var plain = ast.FnHeader.of(f);
            plain.owner = null;
            plain.value = null;
            plain.params = f.params;
            const takes = for (f.params) |p| {
                if (std.mem.eql(u8, p.type_name.text, base)) break true;
            } else false;
            if (!takes) {
                const value: ast.Param = .{ .name = .{ .text = valueName("_", base), .start = 0 }, .mode = .{ .kind = .mut, .start = 0 }, .type_name = .{ .text = base, .start = 0 } };
                plain.params = try std.mem.concat(arena, ast.Param, &.{ &.{value}, f.params });
            }
            try report(diags, src, o.start, "interface-attach", try diags.print("`{s}` is an interface, and a function can't be attached to an interface: a call `x.{s}()` would be looked for in every interface the type of `x` implements", .{ base, f.name.text }), try diags.print("write a plain function that takes the interface as a parameter and calls its functions: `{f}`", .{plain}));
            return null;
        }
        // The names after the type, as `A` and `B` of `Pair<A, B>`, each with the
        // constraints the function adds, as `std::Order` in `List<T: std::Order>`.
        const names = try operandTypeParams(arena, src, o, lt);
        // A name that is no type yet is a type parameter; one that is a type names an
        // instance, as `u32` in `Pair<u32, B>`.
        var fresh: std.ArrayList(ast.TypeParam) = .empty;
        for (names) |n| {
            const t = n.name.text;
            const is_type = Type.fromName(t) != null or isBuiltinName(t) or std.mem.indexOfAny(u8, t, ":<>?()!") != null or typeIndex(type_by_name, resolver.fileOf(src), t) != null;
            if (!is_type) try fresh.append(arena, n);
        }
        // No extension functions: a type's functions are its own module's.
        if (!sameModule(info.src, src)) {
            // The constraints move to the function's type parameters: `fn f<T: std::Order>(xs:
            // List<T>)`. The header writes a type parameter's name alone.
            var written: std.ArrayList(ast.TypeParam) = .empty;
            var bare: std.ArrayList(u8) = .empty;
            for (names, 0..) |n, k| try bare.print(arena, "{s}{s}", .{ if (k == 0) "<" else ", ", n.name.text });
            if (lt != null) try bare.append(arena, '>');
            for (fresh.items) |x| {
                var text: std.ArrayList(u8) = .empty;
                try text.appendSlice(arena, x.name.text);
                for (x.constraints, 0..) |q, j| try text.print(arena, "{s}{s}", .{ if (j == 0) ": " else " & ", q.text });
                try written.append(arena, .{ .name = .{ .text = text.items, .start = 0 } });
            }
            // `std::List` is written bare, and this error, the one it has, says so.
            const shown = resolver.fileOf(src).stdBuiltin(base) orelse base;
            var plain = ast.FnHeader.of(f);
            plain.owner = null;
            plain.value = null;
            plain.params = f.params;
            if (f.on_value) {
                const params = try arena.dupe(ast.Param, f.params);
                params[0].type_name.text = try std.mem.concat(arena, u8, &.{ shown, bare.items });
                plain.params = params;
            }
            plain.type_params = try std.mem.concat(arena, ast.TypeParam, &.{ written.items, f.type_params });
            const module = if (info.src.in_std) "std" else info.src.module;
            try report(diags, src, o.start, "foreign-attach", try diags.print("`{s}` is a type of `{s}`, and only `{s}` attaches functions to it: `x.{s}()` resolves to the module that declares the type of `x`", .{ shown, module, module, f.name.text }), try diags.print("write a plain function: `{f}`", .{plain}));
            const scope = try typeParams(arena, diags, resolver.types, type_by_name, resolver.fileOf(src), fresh.items, &.{});
            try resolver.constrain(src, fresh.items, scope);
            return .{ .decl = s, .type = Type.ofNamed(s), .scope = scope, .foreign = true };
        }
        const params = if (info.generic != null) info.args else &.{};
        if (params.len == 0) {
            if (names.len > 0) try report(diags, src, o.start, "type-arguments", try diags.print("`{s}` is not generic, so a function attached to it names no type parameters after it", .{base}), try diags.print("write `{s}`", .{try attachedHeader(diags, f, base, "")}));
            return .{ .decl = s, .type = Type.ofNamed(s) };
        }
        // The type's own type parameters, which the body is checked with after an error.
        const own = try arena.alloc(Scoped, params.len);
        for (own, params) |*x, p| x.* = .{ .name = resolver.types.typeAt(p.namedIndex().?).name, .type = p };
        const fallback: Attached = .{ .decl = s, .type = Type.ofNamed(s), .scope = own };
        const own_names = try typeArgsText(arena, resolver.types.typeSlice(), params, src);
        const header = try attachedHeader(diags, f, base, own_names);
        if (names.len != params.len) {
            try report(diags, src, o.start, "type-arguments", try diags.print("`{s}` is generic, so a function attached to it names a type parameter for each of its {d} after it, as its declaration does", .{ base, params.len }), try diags.print("write `{s}`", .{header}));
            return fallback;
        }
        const scope = try typeParams(arena, diags, resolver.types, type_by_name, resolver.fileOf(src), fresh.items, &.{});
        if (fresh.items.len == names.len) {
            // The type's constraints come with its type parameters, and those written here
            // are added.
            try resolver.constrain(src, fresh.items, scope);
            try inheritConstraints(arena, diags, resolver.types, src, base, scope, params, fresh.items);
            const args = try arena.alloc(Type, scope.len);
            for (scope, args) |x, *a| a.* = x.type;
            return .{ .decl = s, .type = try resolver.types.instance(s, args), .scope = scope };
        }
        try report(diags, src, o.start, "specialisation", try diags.print("`{s}` names some instances of `{s}` only, and a function attached to a generic type is written once for every instance, with a type parameter for each of its own: there is no specialisation", .{ o.text, base }), try diags.print("attach it to every instance, `{s}`; or write a plain function that takes {f} as its first parameter", .{ header, diag.an(o.text) }));
        // Checked as written, so its body gets no errors of its own from this one.
        const outer = resolver.scope;
        defer resolver.scope = outer;
        resolver.scope = scope;
        const t = try resolver.resolve(src, in_test_file, o, null, .param);
        if (t == .err) return fallback;
        return .{ .decl = s, .type = t, .scope = scope };
    }
    // `std` attaches functions to the built-in types that are library code, as
    // `fn (s: String).trim()` and `fn u8.parse(text: String)` (`std/string.kova`).
    if (src.in_std) if (builtinType(o.text)) |t| return .{ .decl = null, .type = t };
    // And to `?T`, `T` the function's type parameter, with the constraints it adds, as a
    // generic type's function adds them: `fn (v: ?(T: serde::Serialize)).serialize(…)`
    // (design/generics.md, Interfaces and generics).
    if (src.in_std) if (optionalItem(o.text)) |item| {
        var constraints: std.ArrayList(ast.Path) = .empty;
        const at = nameIn(src.text, o.start, item.name);
        var from = at + @as(u32, @intCast(item.name.len));
        if (item.constraints.len > 0) {
            var cs = std.mem.splitSequence(u8, item.constraints, " & ");
            while (cs.next()) |text| {
                const start = nameIn(src.text, from, text);
                from = start + @as(u32, @intCast(text.len));
                try constraints.append(arena, .{ .start = start, .text = text, .segments = @intCast(std.mem.count(u8, text, "::") + 1) });
            }
        }
        const params = try arena.dupe(ast.TypeParam, &.{.{ .name = .{ .text = item.name, .start = at }, .constraints = constraints.items }});
        const scope = try typeParams(arena, diags, resolver.types, type_by_name, resolver.fileOf(src), params, &.{});
        try resolver.constrain(src, params, scope);
        return .{ .decl = null, .type = scope[0].type.optional(), .scope = scope };
    };
    // A type whose declaration failed to parse: that error is the function's.
    if (resolver.fileOf(src).erred(base)) return null;
    if (std.mem.eql(u8, base, "Self")) {
        try selfOwner(diags, src, f, returnedType(resolver, src, f));
        return null;
    }
    var plain = ast.FnHeader.of(f);
    plain.owner = null;
    plain.value = null;
    plain.params = f.params;
    // `fn (v: ?T).f()`: the plain function declares `T`, unless `T` is a type, as in
    // `fn (m: ?Meta).index()`, whose plain function takes the `?Meta` it names.
    if (optionalItem(o.text)) |item| if (typeIndex(type_by_name, resolver.fileOf(src), item.name) == null) {
        plain.type_params = try std.mem.concat(arena, ast.TypeParam, &.{ &.{.{ .name = .{ .text = item.name, .start = 0 } }}, f.type_params });
    };
    if (Type.fromName(o.text) != null or isBuiltinName(base) or isPointerName(base) or std.mem.indexOf(u8, o.text, "::") != null or o.text[0] == '?') {
        try report(diags, src, o.start, "extension", try diags.print("a function can be attached only to a struct declared in its module, and `{s}` is not one: there are no extension methods", .{o.text}), try diags.print("declare a plain function: `{f}`", .{plain}));
    } else if (f.on_value) {
        // A plain function would take the missing type too.
        var near: Nearest = .{ .name = o.text };
        for (resolver.types.allTypes().local, resolver.types.frozen.len..) |s, k| if (s.isDecl(@intCast(k)) and !s.src.in_std) near.add(spelledIn(src, s.src, s.name), spelledIn(src, s.src, s.name));
        const fix = try near.fix(diags.arena) orelse try diags.print("declare `struct {s} {{ … }}` in the module", .{o.text});
        try report(diags, src, o.start, "unknown-type", try diags.print("there is no struct `{s}` in this module to declare `{s}` on", .{ o.text, f.name.text }), fix);
    } else {
        try report(diags, src, o.start, "unknown-type", try diags.print("there is no struct `{s}` in this module to attach `{s}` to", .{ o.text, f.name.text }), try diags.print("declare `struct {s} {{ … }}` in the module, or a plain function: `{f}`", .{ o.text, plain }));
    }
    return null;
}

/// The type of this module `f`'s result names, as `Order` in `Order!E` or `?Order`: what
/// `fn Self.new()` outside an interface is attached to. A generic type, as `Page<T>`, only
/// with a type parameter for each of its own: `Page<u32>` names some instances only.
fn returnedType(resolver: *Resolver, src: *const diag.Source, f: ast.Fn) ?[]const u8 {
    const r = f.ret orelse return null;
    var text = r.text;
    if (std.mem.startsWith(u8, text, "?")) text = text[1..];
    text = text[0 .. std.mem.indexOfScalar(u8, text, '!') orelse text.len];
    const lt = std.mem.indexOfScalar(u8, text, '<');
    const base = text[0 .. lt orelse text.len];
    const file = resolver.fileOf(src);
    const s = typeIndex(resolver.type_by_name, file, base) orelse return null;
    const info = resolver.types.typeAt(s).*;
    if (info.iface != null or info.alias != null or !sameModule(info.src, src)) return null;
    const count = if (info.generic != null) info.args.len else 0;
    const at = lt orelse return if (count == 0) text else null;
    if (!std.mem.endsWith(u8, text, ">")) return null;
    var written: usize = 0;
    var it = std.mem.splitScalar(u8, text[at + 1 .. text.len - 1], ',');
    while (it.next()) |arg| : (written += 1) {
        const name = std.mem.trim(u8, arg, " ");
        const ident = name.len > 0 and std.ascii.isUpper(name[0]) and for (name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_') break false;
        } else true;
        if (!ident or Type.fromName(name) != null or isBuiltinName(name) or typeIndex(resolver.type_by_name, file, name) != null) return null;
    }
    return if (written == count) text else null;
}

/// The type a function is declared attached to (see `attachTo`).
pub const Attached = struct {
    /// The struct or enum, by its index; null for a built-in type `std` attaches functions
    /// to, `type` (see `Signature.builtin`).
    decl: ?u32,
    /// The type as the declaration writes it: of a generic one, the instance with the
    /// function's type parameters, as `Pair<A, B>`.
    type: Type,
    /// The function's type parameters: the type's, under the names the function gives them.
    scope: []const Scoped = &.{},
    /// The type is another module's, so the function is rejected, and its signature read
    /// with `scope` alone.
    foreign: bool = false,
};

/// The built-in type named `name` that `std` may attach functions to: `String`, the
/// number types, and the vectors and masks (`std/vectors/vectors.kova`).
pub fn builtinType(name: []const u8) ?Type {
    if (std.mem.eql(u8, name, "String")) return .string;
    const t = Type.fromName(name) orelse return null;
    return if (t.isNumber() or t.isLanes() or t == .bool) t else null;
}

/// Of `?T` or `?(T: A & B)`, the owner of a function `std` attaches to the optionals, the
/// type parameter `T` and the constraints written on it, `A & B`; null for any other type.
pub fn optionalItem(owner: []const u8) ?struct { name: []const u8, constraints: []const u8 } {
    if (owner.len < 2 or owner[0] != '?') return null;
    var inner = owner[1..];
    if (inner[0] == '(') {
        if (inner[inner.len - 1] != ')') return null;
        inner = inner[1 .. inner.len - 1];
    }
    const colon = std.mem.indexOf(u8, inner, ": ");
    const name = inner[0 .. colon orelse inner.len];
    if (name.len == 0 or !std.ascii.isUpper(name[0]) or std.mem.indexOfAny(u8, name, "?<>[]():!* ") != null) return null;
    if (isBuiltinName(name) or Type.fromName(name) != null) return null;
    return .{ .name = name, .constraints = if (colon) |k| inner[k + 2 ..] else "" };
}

/// The header of `f`, attached to `base` with the type parameters `params`, for a fix:
/// `fn Pair<A, B>.new(…)` or `fn (p: Pair<A, B>).first(…)`.
fn attachedHeader(diags: *diag.List, f: ast.Fn, base: []const u8, params: []const u8) ![]const u8 {
    const owner = if (params.len == 0) base else try diags.print("{s}<{s}>", .{ base, params });
    var h = ast.FnHeader.of(f);
    h.elide = true;
    h.ret = null;
    if (h.value) |*v| {
        v.type_name = .{ .text = owner, .start = v.type_name.start };
    } else h.owner = owner;
    return diags.print("{f}", .{h});
}

/// The offset of the first `name` in `text` from `from`, as a word of its own.
pub fn nameIn(text: []const u8, from: u32, name: []const u8) u32 {
    var i: usize = from;
    while (std.mem.indexOfPos(u8, text, i, name)) |k| : (i = k + 1) {
        const end = k + name.len;
        if (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) continue;
        if (k > 0 and (std.ascii.isAlphanumeric(text[k - 1]) or text[k - 1] == '_')) continue;
        return @intCast(k);
    }
    return from;
}

/// Reports a function whose first parameter is a struct of the module, which is not
/// declared on that value: a plain one, or one declared on the type. The fix declares it on
/// the value, writes each call on the value of its first argument and names it on its type
/// where it is a value, `Lru.put`, in whichever file of the package each is: one edit, but
/// where the header holds a comment or type parameters (`headerSpan`), or a file that may
/// call it wasn't read (`CallsFound.partial`). Where it returns `result`, another struct or
/// enum of the module, the fix also says, in words, the declaration on that type, which
/// reads better where the function builds it, as a constructor does; where it is computed
/// from the value, as `fn (s: Shape).bounds() Rect`, the value's reads better, so that is the edit.
pub fn mustAttach(arena: Allocator, diags: *diag.List, units: []const Unit, src: *const diag.Source, f: ast.Fn, type_name: []const u8, receiver: []const u8, result: ?[]const u8) !void {
    var value = f.params[0];
    value.type_name.text = receiver;
    const decl: ast.FnHeader = .{ .value = value, .name = f.name.text, .params = f.params[1..], .ret = if (f.ret) |r| r.text else null, .view = if (f.view) |v| v.text else null, .place = f.place, .iterator = f.iterator };
    const calls = try callsOf(arena, units, .{ .name = f.name.text, .owner = if (f.owner) |o| o.text else null, .public = f.public, .arity = f.params.len, .src = src });
    var pieces: std.ArrayList(diag.Piece) = .empty;
    var held = false;
    if (headerSpan(src.text, f)) |span| {
        try pieces.append(arena, .{ .start = span[0], .end = span[1], .text = try diags.print("{f}", .{decl}) });
    } else held = true;
    var lines: std.ArrayList(u8) = .empty;
    for (calls.list.items) |call| {
        const text = try onValue(arena, call, f.name.text, f.params[0].isMut());
        try lines.print(arena, "    {s}:{d}: {s}\n", .{ call.src.name, call.src.lineCol(call.e.start).line, text });
        try onValuePieces(arena, &pieces, call, if (call.src == src) null else call.src.name, f.name.text, f.params[0].isMut());
    }
    // A generic type's function, which no edit declares anew, is named on an instance.
    const bare = type_name[0 .. std.mem.indexOfScalar(u8, type_name, '<') orelse type_name.len];
    for (calls.values.items) |v| {
        const text = try diags.print("{s}{s}{s}{s}.{s}", .{ v.prefix, if (v.prefix.len > 0) "::" else "", bare, if (f.type_params.len > 0) "<…>" else "", f.name.text });
        try lines.print(arena, "    {s}:{d}: {s}\n", .{ v.src.name, v.src.lineCol(v.e.start).line, text });
        try pieces.append(arena, .{ .start = v.e.start, .end = v.e.end, .text = text, .file = if (v.src == src) null else v.src.name });
    }
    const public = if (f.public) "pub " else "";
    if (result) |r| {
        const on_type: ast.FnHeader = .{ .owner = r, .name = f.name.text, .params = f.params, .ret = if (f.ret) |t| t.text else null };
        const owner = r[0 .. std.mem.indexOfScalar(u8, r, '<') orelse r.len];
        try lines.print(arena, "  or, where it builds the `{s}`, declare it on that type, `{s}{f}`, called `{s}{s}.{s}(…)`\n", .{ r, public, on_type, owner, if (owner.len < r.len) "<…>" else "", f.name.text });
    }
    const message = if (f.owner) |o|
        try diags.print("`{s}.{s}` takes {f} first, so it is declared on that value and called on it, not on the type", .{ o.text, f.name.text, diag.an(type_name) })
    else
        try diags.print("`{s}` takes {f} first, so it is declared on that value and called on it", .{ f.name.text, diag.an(type_name) });
    const has_calls = calls.list.items.len > 0;
    const has_values = calls.values.items.len > 0;
    const then = if (has_calls and has_values)
        ", write each call on the value, and name it on its type where it is a value:"
    else if (has_calls)
        ", and write each call on the value:"
    else if (has_values)
        ", and name it on its type where it is a value:"
    else
        "";
    try diags.addDetail(src, f.name.start, "attach", message, try diags.print("declare it `{s}{f}`{s}", .{ public, decl, then }), if (lines.items.len == 0) null else lines.items);
    if (!held and !calls.partial) diags.items.items[diags.items.items.len - 1].edit = pieces.items;
}

/// The span of `f`'s header in `text` that a fix declaring it anew replaces: from `fn` to
/// the end of what comes before the body's `{`. Null where the header holds a comment, which
/// the fix would drop, or type parameters, which a function declared on a value takes from
/// the value's type alone.
fn headerSpan(text: []const u8, f: ast.Fn) ?[2]u32 {
    if (f.type_params.len > 0) return null;
    const brace = std.mem.indexOfScalarPos(u8, text, f.name.start, '{') orelse return null;
    const header = std.mem.trimEnd(u8, text[f.start..brace], " \t\r\n");
    if (std.mem.indexOf(u8, header, "//") != null) return null;
    return .{ f.start, @intCast(f.start + header.len) };
}

/// The value `call` is written on, the first argument less the `mut` that borrows it, and
/// whether `.` takes it in parentheses: it binds tighter than any operator, so an operand
/// with one needs them, `own p` too, `(own p).f()`.
fn valueOf(call: Call) struct { *const ast.Expr, bool } {
    // A value borrowed with `mut` is borrowed with `->` in its place.
    const first = if (call.args[0].kind == .borrow_mut) call.args[0].kind.borrow_mut else call.args[0];
    const wrap = switch (first.kind) {
        .unary, .binary, .@"if", .match, .int, .float, .@"try", .give => true,
        else => false,
    };
    return .{ first, wrap };
}

/// `call` of the function `name` written on the value of its first argument: `p.len()`, or
/// with `arrow`, where the function takes that value as `mut`, `p->reset()`.
fn onValue(arena: Allocator, call: Call, name: []const u8, arrow: bool) ![]const u8 {
    const text = call.src.text;
    const args = call.args;
    const first, const wrap = valueOf(call);
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}{s}{s}{s}{s}(", .{ if (wrap) "(" else "", text[first.start..first.end], if (wrap) ")" else "", if (arrow) "->" else ".", name });
    for (args[1..], 0..) |a, k| try out.print(arena, "{s}{s}", .{ if (k > 0) ", " else "", text[a.start..a.end] });
    try out.append(arena, ')');
    return out.items;
}

/// The pieces that write `call` as `onValue` does, around the arguments rather than over
/// them, so a call inside an argument, itself rewritten, doesn't overlap; of `file`, where
/// it isn't the diagnostic's. A call whose arguments stand one a line keeps them so.
fn onValuePieces(arena: Allocator, pieces: *std.ArrayList(diag.Piece), call: Call, file: ?[]const u8, name: []const u8, arrow: bool) !void {
    const first, const wrap = valueOf(call);
    const dot = try std.fmt.allocPrint(arena, "{s}{s}{s}(", .{ if (wrap) ")" else "", if (arrow) "->" else ".", name });
    try pieces.append(arena, .{ .start = call.e.start, .end = first.start, .text = if (wrap) "(" else "", .file = file });
    if (call.args.len == 1)
        try pieces.append(arena, .{ .start = first.end, .end = call.e.end, .text = try std.fmt.allocPrint(arena, "{s})", .{dot}), .file = file })
    else {
        const gap = call.src.text[first.end..call.args[1].start];
        const line = if (std.mem.indexOfScalar(u8, gap, '\n')) |k| gap[k..] else "";
        try pieces.append(arena, .{ .start = first.end, .end = call.args[1].start, .text = try std.fmt.allocPrint(arena, "{s}{s}", .{ dot, line }), .file = file });
    }
}

/// A function whose calls a fix finds (see `callsOf`).
pub const Callee = struct {
    /// As declared: `greet`, or `new` of `fn Point.new()`.
    name: []const u8,
    /// The type it is declared on, as written: `Point` in `fn Point.new()`, `Box<T>`.
    owner: ?[]const u8 = null,
    /// Declared on a value, so called on one, whose type a call doesn't show.
    on_value: bool = false,
    public: bool,
    /// The arguments a call passes, the value it is called on aside: a call that passes
    /// other has its own error, and is not found.
    arity: usize,
    /// The file that declares it.
    src: *const diag.Source,
};

/// A call of a function in the file `src`: `e`, with `args`, the value it is called on aside,
/// in the body of `in`, within an anonymous function there where `anon`. `try_at` is where
/// a `try` before it goes: before its `spawn`, where it is spawned.
pub const Call = struct { src: *const diag.Source, e: *const ast.Expr, args: []const *ast.Expr, in: Caller, anon: bool, try_at: u32 };

/// The declaration whose body holds a call.
pub const Caller = union(enum) { func: *const ast.Fn, @"test": *const ast.Test };

/// The calls `callsOf` finds, in the order the files and their code are walked.
pub const CallsFound = struct {
    list: std.ArrayList(Call) = .empty,
    /// Where the function is named as a value, whose type a change to its header changes
    /// too: `greet`, or `util::greet` in a file whose `prefix` is `util`.
    values: std.ArrayList(struct { src: *const diag.Source, e: *const ast.Expr, prefix: []const u8 }) = .empty,
    /// A file that may hold a call wasn't read, as a module's tests in a check of one
    /// command: an edit of the calls found may leave one unchanged.
    partial: bool = false,
};

/// The calls of `f`, for a fix that changes its header and so each of them: in its module,
/// and where it is `pub`, in each module of its package that imports that module, called
/// after the name the import binds, `util::greet()`. A call of a function declared on a value
/// is any call of its name on a value (`Signature`s tell them apart, as `missingCapability`
/// does).
pub fn callsOf(arena: Allocator, units: []const Unit, f: Callee) !CallsFound {
    var walk: CallWalk = .{ .arena = arena, .f = f };
    walk.calls.partial = if (f.public) f.src.partial_package else f.src.partial_module;
    for (units) |unit| if (unit.src.in_std == f.src.in_std) {
        if (std.mem.eql(u8, unit.src.module, f.src.module)) {
            walk.prefix = "";
        } else if (f.public) {
            walk.prefix = for (unit.file.imports) |i| {
                if (std.mem.eql(u8, i.path, f.src.module)) break i.binds();
            } else continue;
        } else continue;
        walk.src = unit.src;
        for (unit.file.decls) |*d| switch (d.*) {
            .@"struct", .@"enum", .interface, .alias, .@"const", .builtin => {},
            .func => |*g| if (!g.synthetic_twin) {
                walk.in = .{ .func = g };
                try ast.walk(g.body, &walk);
            },
            .@"test" => |*t| {
                walk.in = .{ .@"test" = t };
                try ast.walk(t.body, &walk);
            },
        };
    };
    return walk.calls;
}

/// The walk of `callsOf` through one file's syntax trees.
const CallWalk = struct {
    arena: Allocator,
    f: Callee,
    src: *const diag.Source = undefined,
    /// What the file walked writes before `::` and a name of the function's module: empty
    /// in that module, `util` in one that imports `app::util`.
    prefix: []const u8 = "",
    calls: CallsFound = .{},
    /// The declaration walked, and how many anonymous functions in it the walk is in.
    in: Caller = undefined,
    anon: u32 = 0,
    /// The call the innermost `spawn` walked runs, and where that `spawn` starts.
    spawned: ?*const ast.Expr = null,
    spawn_at: u32 = 0,

    pub fn expr(w: *CallWalk, e: *const ast.Expr) error{OutOfMemory}!void {
        const plain = !w.f.on_value and w.f.owner == null;
        switch (e.kind) {
            .name => |n| if (plain and w.names(n, w.f.name)) try w.value(e),
            .call => |call| if (plain and w.names(call.callee.text, w.f.name)) try w.add(e, call.args),
            .path_call => |call| if (plain and w.prefix.len > 0 and std.mem.eql(u8, call.module.text, w.prefix) and std.mem.eql(u8, call.name.text, w.f.name)) {
                if (call.value) try w.value(e) else try w.add(e, call.args);
            },
            .method_call => |call| if (std.mem.eql(u8, call.name.text, w.f.name)) {
                const object = stripParens(call.object);
                // A generic type's is called on an instance: `Box<u32>.of(1)` for `fn Box<T>.of`.
                const on_type = if (w.f.owner) |o| object.kind == .name and w.names(unargued(object.kind.name), unargued(o)) else false;
                if (on_type or w.f.on_value) try w.add(e, call.args);
            },
            else => {},
        }
        if (e.kind == .spawn) {
            w.spawned = e.kind.spawn;
            w.spawn_at = e.start;
        }
        if (e.kind == .anon) w.anon += 1;
        defer if (e.kind == .anon) {
            w.anon -= 1;
        };
        try e.children(w);
    }

    fn value(w: *CallWalk, e: *const ast.Expr) !void {
        try w.calls.values.append(w.arena, .{ .src = w.src, .e = e, .prefix = w.prefix });
    }

    fn add(w: *CallWalk, e: *const ast.Expr, args: []const *ast.Expr) !void {
        if (args.len == w.f.arity) try w.calls.list.append(w.arena, .{ .src = w.src, .e = e, .args = args, .in = w.in, .anon = w.anon > 0, .try_at = if (w.spawned == e) w.spawn_at else e.start });
    }

    /// Whether `written` names `bare`, a name the function's module declares, in the file walked.
    fn names(w: *const CallWalk, written: []const u8, bare: []const u8) bool {
        if (w.prefix.len == 0) return std.mem.eql(u8, written, bare);
        return written.len == w.prefix.len + 2 + bare.len and std.mem.startsWith(u8, written, w.prefix) and
            std.mem.eql(u8, written[w.prefix.len..][0..2], "::") and std.mem.endsWith(u8, written, bare);
    }

    /// A type's name without its type arguments.
    fn unargued(t: []const u8) []const u8 {
        return t[0 .. std.mem.indexOfScalar(u8, t, '<') orelse t.len];
    }
};

/// Reports each struct or enum that holds itself by value, directly or through other
/// types: it would have no end. Each cycle is reported once, at the first field on it,
/// and the type of its last field becomes `.err`.
pub fn checkCycles(arena: Allocator, diags: *diag.List, types: Infos, first_type: u32) !void {
    const state = try arena.alloc(enum { new, open, done }, types.len);
    @memset(state[0..first_type], .done);
    @memset(state[first_type..], .new);
    // A field of type `s`, or of its variant `variant`.
    const Edge = struct {
        s: u32,
        variant: ?u32,
        field: u32,

        pub fn of(e: @This(), list: Infos) *TypeInfo.Field {
            const t = infoAt(list, e.s).*;
            return if (e.variant) |v| &t.variants.?[v].fields[e.field] else &t.fields[e.field];
        }

        /// As a message in the file `reader` writes it: `Line.from`, or `Expr.Neg.arg`.
        pub fn owner(e: @This(), a: Allocator, list: Infos, reader: *const diag.Source) ![]const u8 {
            const t = infoAt(list, e.s).*;
            return namedIn(a, list, if (e.variant) |v| t.variantRecord(v) else t.record(), reader);
        }
    };
    var path: std.ArrayList(Edge) = .empty;
    const Walk = struct {
        arena: Allocator,
        diags: *diag.List,
        types: Infos,
        state: @TypeOf(state),
        path: *std.ArrayList(Edge),

        pub fn visit(w: *@This(), s: u32) error{OutOfMemory}!void {
            w.state[s] = .open;
            if (infoAt(w.types, s).variants) |variants| {
                for (variants, 0..) |v, n| try w.fields(s, @intCast(n), v.fields);
            } else try w.fields(s, null, infoAt(w.types, s).fields);
            w.state[s] = .done;
        }

        pub fn fields(w: *@This(), s: u32, variant: ?u32, list: []const TypeInfo.Field) !void {
            for (list, 0..) |f, k| {
                const t = f.inPlaceIndex() orelse continue;
                try w.path.append(w.arena, .{ .s = s, .variant = variant, .field = @intCast(k) });
                switch (w.state[t]) {
                    .open => try w.cycle(t),
                    .new => try w.visit(t),
                    .done => {},
                }
                _ = w.path.pop();
            }
        }

        /// Reports the cycle that ends at the last edge of the path and starts at `t`.
        fn cycle(w: *@This(), t: u32) !void {
            var start = w.path.items.len - 1;
            while (w.path.items[start].s != t) start -= 1;
            const edges = w.path.items[start..];
            // The error is reported in the file of the first type of the cycle.
            const reader = infoAt(w.types, edges[0].s).src;
            var how: std.ArrayList(u8) = .empty;
            for (edges, 0..) |e, k| {
                const f = e.of(w.types);
                const sep = if (k == 0) "" else if (k + 1 == edges.len) ", and " else ", ";
                if (infoAt(w.types, e.s).array != null) {
                    try how.print(w.arena, "{s}`{s}` holds `{s}`s in place", .{ sep, try e.owner(w.arena, w.types, reader), try typeNameIn(w.arena, w.types, f.type, reader) });
                    continue;
                }
                try how.print(w.arena, "{s}`{s}.{s}` is {f}", .{ sep, try e.owner(w.arena, w.types, reader), f.name, diag.an(try typeNameIn(w.arena, w.types, f.type, reader)) });
            }
            const message = try w.diags.print("`{s}` holds itself, so it would have no end: {s}", .{ spelledIn(reader, reader, infoAt(w.types, edges[0].s).name), how.items });
            try w.reportCycle(edges, message);
            // The field that closes the cycle has had its error, and has no type from here
            // on, so a walk of the fields ends.
            edges[edges.len - 1].of(w.types).type = .err;
        }

        fn reportCycle(w: *@This(), edges: []const Edge, message: []const u8) !void {
            const first = edges[0];
            const reader = infoAt(w.types, first.s).src;
            const at = first.of(w.types).start;
            const code = "recursive-type";
            // C reads an export struct by value. Breaking a cycle at another edge
            // cannot make a non-C-layout field fit into that struct either.
            for (edges) |e| if (infoAt(w.types, e.s).exported) {
                return w.diags.add(reader, at, code, message, @import("exports.zig").finiteLayoutFix);
            };
            // Prefer to keep the field types as written. Otherwise a list can replace an
            // array (even an optional one), or an enum can hold an optional record elsewhere.
            const Repair = enum { indirect, list, tail };
            var best: ?struct { repair: Repair, edge: Edge, target: u32 } = null;
            for (edges) |e| {
                // Only written fields can change. Inspect the declaration, not an instance
                // whose field type might stand for a parameter in the source.
                var decl = e;
                decl.s = infoAt(w.types, e.s).generic orelse e.s;
                const owner = infoAt(w.types, decl.s);
                if (owner.array != null or owner.c_record != null) continue;
                const ty = decl.of(w.types).type;
                const i = ty.base().namedIndex() orelse continue;
                const target = infoAt(w.types, i);
                const repair: Repair = if (target.array != null and target.generic != i)
                    .list
                else if (!target.canHoldIndirect())
                    continue
                else if (ty.isOptional())
                    .tail
                else
                    .indirect;
                if (best == null or @backingInt(repair) < @backingInt(best.?.repair)) best = .{ .repair = repair, .edge = decl, .target = i };
                if (repair == .indirect) break;
            }
            const chosen = best orelse return w.diags.add(reader, at, code, message, "change a field on the cycle to hold its values elsewhere, for example in a `List`");
            const e = chosen.edge;
            const owner = infoAt(w.types, e.s);
            const f = e.of(w.types);
            const here = reader == owner.src and at == f.start;
            const fix = switch (chosen.repair) {
                .list => blk: {
                    const item = infoAt(w.types, chosen.target).args[0];
                    const replacement = try w.diags.print("List<{s}>", .{try typeNameIn(w.arena, w.types, item, owner.src)});
                    const where = if (here) "" else try w.diags.print("for `{s}.{s}`, ", .{ try e.owner(w.arena, w.types, reader), f.name });
                    const null_note = if (f.type.isOptional()) ", and an empty list stands for `null`" else "";
                    // Changing the type may also require changing its uses, such as a
                    // literal that gives this field `null` or initializes the array.
                    break :blk try w.diags.print("{s}hold the items elsewhere with `{s}: {s}`; a list has no fixed length{s}", .{ where, f.name, replacement, null_note });
                },
                .indirect => blk: {
                    const type_name = try typeNameIn(w.arena, w.types, f.type, owner.src);
                    if (here) break :blk try w.diags.print("mark the field `indirect`, so it holds its value elsewhere and the cycle ends: `{s}: indirect {s}`", .{ f.name, type_name });
                    break :blk try w.diags.print("mark `{s}.{s}` `indirect`, so it holds its value elsewhere and the cycle ends: `{s}: indirect {s}`", .{ try e.owner(w.arena, w.types, reader), f.name, f.name, type_name });
                },
                .tail => blk: {
                    const item = try typeNameIn(w.arena, w.types, f.type.base(), owner.src);
                    // Of a generic type, the enum takes its type parameters: `Tail<T>`.
                    const tail = if (owner.generic == e.s) try w.diags.print("Tail<{s}>", .{try typeArgsText(w.arena, w.types, owner.args, owner.src)}) else "Tail";
                    break :blk try w.diags.print("an optional `indirect` field is not built yet; give the absence a variant of an enum, held in place, as in `{s}: {s}` with `enum {s} {{ End, More {{ {s}: indirect {s} }} }}`", .{ f.name, tail, tail, f.name, item });
                },
            };
            try w.diags.add(reader, at, code, message, fix);
        }
    };
    var w: Walk = .{ .arena = arena, .diags = diags, .types = types, .state = state, .path = &path };
    for (first_type..types.len) |s| {
        if (state[s] == .new) try w.visit(@intCast(s));
    }
}
