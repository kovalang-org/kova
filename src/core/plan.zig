//! Read-only image closure and the scalar coverage matrix. No body emission here.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const Opt = @import("opt_policy.zig");
const C = @import("../checked.zig");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");
const host_os = @import("os.zig");
const Intrinsic = @import("intrinsic.zig");
const Transport = @import("transport.zig");
const V = @import("values.zig");
const Prototype = @import("callable.zig").Prototype;
const Parts = @import("parts.zig");
const D = @import("descriptor.zig");
const Text = @import("text.zig");
const Display = @import("display.zig");
const Drop = @import("drop.zig");
const Clone = @import("clone.zig");
const ValueWalk = @import("walk.zig");
const Foreign = @import("foreign.zig");
const abi = @import("abi.zig");
const Cursor = @import("occurrence.zig").Cursor;
const image = @import("../image/image.zig");
const W = @import("witness.zig");
const Task = @import("task_record.zig");
const channel = @import("channel.zig");
const runtime = @import("../image/symbols.zig").runtime;
const Error = std.mem.Allocator.Error;
const Symbolic = @typeInfo(@TypeOf(F.layout)).@"fn".return_type.?;

/// `run(record, site)`: the record holds the wrapper's input lanes, then its result.
pub const handoff_run_shape: G.Shape = .{ .params = &.{.ptr}, .result = null };

pub const entry_name: image.Name = .init("core entry", "main");
pub const startup_name: image.Name = .init("C", "main");
/// A test image's (plain, simulated) entry pair per root.
pub const tests_table_name: image.Name = .init("core entry", "tests");

const Key = struct { operation: V.KeyKind, ty: C.Type };
pub const KeyRecipe = struct { body: ?V.KeyBody = null, name: image.Name, ty: C.Type };
pub const CloneRecipe = struct { body: ?Clone.Body = null, name: image.Name };
pub const Order = struct {
    function: u32,
    reversed: bool,
    negate: bool,

    pub fn inputs(o: Order, pair: anytype) @TypeOf(pair) {
        return if (o.reversed) .{ pair[1], pair[0] } else pair;
    }
};

pub const Entry = struct {
    function: u32,
    dev_operator: bool = false,
    name: image.Name,
    summary: ?*const C.Replay.Summary = null,
    shape: ?G.Shape = null,
    yielded: ?F.ValueTypeId = null,
    result: F.ValueTypeId = .{ .source = .void },
    result_home: bool = false,
    code_params: []const G.Value = &.{},
    covered: bool = true,
    os: ?G.Runtime = null,
    dispatch_slot: ?usize = null,
    /// A `format` dispatch: the table word of the text display entry.
    display_word: ?usize = null,
    checked_math: ?G.Arithmetic = null,
    heap_check: ?@import("heap_check.zig").Recipe = null,
    intrinsic: ?Intrinsic.Recipe = null,
    handoff: ?Handoff = null,
    /// Direct calls to it in the bodies the plan scanned, one per call site.
    calls: u32 = 0,
    /// Reached some other way too: a root, an address, a hook, a recipe.
    referenced: bool = false,

    /// Whether the body takes its hidden result home as a lane once its
    /// transported homes are lanes (`transport.zig`).
    pub fn homeLane(e: Entry) bool {
        const t = if (e.shape) |s| s.transport else null;
        return e.result_home and (t == null or t.?.result == null);
    }
};

/// A `#c(blocks)` function in an image that can run on epoll workers. Kova
/// callers reach the wrapper at the function's own entry; C entries reach the
/// body directly, so C starts it on the invoking thread.
pub const Handoff = union(enum) {
    wrapper: struct { body: G.Entry, run: G.Entry },
    /// `run(record, site)` runs the body on the pool thread.
    run: G.Entry,
    body,

    pub const scope = "core blocking";
};
const CPrototype = @import("../c_header_table.zig").FnType;
const Extern = struct { decl: C.Extern, std_module: ?[]const u8 };
pub const Imported = struct { key: []const u8, name: image.Name, shape: G.Shape };
/// A private C entry whose address code takes, with the C prototype `proto`:
/// an adapter to a Kova function, or a distinct forwarder to a C import.
pub const Callback = struct {
    key: []const u8,
    name: image.Name,
    proto: G.Shape,
    target: union(enum) { kova: struct { function: u32, recipe: ?Inbound.Recipe = null }, forward: G.Import },
};
/// The code a C function address names: a planned entry or the C symbol itself.
pub const CAddress = union(enum) { entry: G.Callback, symbol: G.Import };
pub const Pass = struct {
    function: u32,
    /// The scoped closure whose body holds the loop, if any; its facts and
    /// result replace the function's.
    lexical: ?G.Closure = null,
    /// The closure's lexical path, which keys the pass in the census.
    path: ?[]const u8 = null,
    name: image.Name,
    facts: F.IteratorPass,
    shape: G.Shape,
    stmts: []const C.Stmt,
    /// The item binding in the loop header and the body's closing brace.
    item_loc: C.Loc,
    end: ?*const C.Loc,
};
pub const PassSite = struct { function: u32, lexical: ?G.Closure, site: F.OccId };
pub fn passKey(function: u32, site: F.OccId) u64 {
    return (@as(u64, function) << 32) | @backingInt(site);
}

pub const LexicalSite = struct { function: u32, parent: ?G.Closure, index: u32 };
/// A spawn's record recipe: its occurrence in the function's body, or in the
/// anonymous function's own body, whose occurrences are numbered apart.
pub const TaskSite = struct { function: u32, lexical: ?G.Closure, site: F.OccId };
/// An occurrence in a function's body, or in an anonymous function's own body.
pub const BodySite = struct { function: u32, lexical: ?G.Closure, site: F.OccId };
pub const NamedSite = struct { function: u32, source: C.Type, scoped: bool };
pub const Address = union(enum) { direct, adapter: G.Closure };
pub const NamedAdapter = struct {
    function: u32,
    /// The function value's type.
    source: C.Type,
    scoped: bool,
    arguments: []const Argument,

    pub const Argument = struct {
        input: F.ValueTypeId,
        formal: F.ValueTypeId,
        adapt: union(enum) { identity, read_home, borrow_owner, callback: G.Closure },
    };
};
pub const Closure = struct {
    name: image.Name,
    proto: Prototype,
    binding: union(enum) {
        /// `index`: of the anonymous function in the body of `parent`, else of `function`.
        lexical: struct { function: u32, parent: ?G.Closure, index: u32, anon: C.Anon, captures: []const F.Capture },
        named: NamedAdapter,
        /// The callback's type.
        dynamic: C.Type,
    },
};

/// `entry` is the admitted C entry, set before emission.
pub const Public = struct { function: u32, name: image.Name, entry: ?CEntry = null };
/// A Kova function's C entry: its C prototype and how its lanes reach the private formals.
pub const CEntry = struct { shape: G.Shape, recipe: Inbound.Recipe };
const Inbound = @import("c_entry.zig");
/// What core can't build yet. `function`: the body it is in, where known. A reason that names a limit of the target, not of core, is
/// one of `target_limits`.
pub const Gap = struct {
    entry: []const u8,
    occurrence: ?F.OccId,
    reason: []const u8,
    function: ?u32 = null,
    /// In an anonymous function of `function`.
    anonymous: bool = false,
    /// Of `disputed_record`: the record, and the call or function address it crosses at.
    record: ?C.Type = null,
    at: ?C.Loc = null,
    /// Of `disputed_record`: the Kova function passed to C whose signature has the record,
    /// and whether it is its result.
    passed: ?u32 = null,
    returned: bool = false,
};

/// A C record by value that the target's C compilers pass differently (`Foreign.disputed`):
/// a refusal no later compiler lifts, which names the record (`Gap.record`).
pub const disputed_record = "C record its compilers pass differently";

/// A value too large for the target's displacements: no layout for it.
pub const value_limit = "value past the x86-64 32-bit displacement limit";
/// A body whose frame is past the target's displacements, found once its slots are laid out.
pub const frame_limit = "stack frame past the x86-64 32-bit displacement limit";
/// What a target's partial back end doesn't build, after this prefix, in the writer's words.
pub const target_gap = "not built for the target: ";
/// Optional declaration-read observation. No observer is needed to reuse a summary.
pub const ReadObserver = struct {
    context: *anyopaque,
    begin: *const fn (*anyopaque, Subject, []const u8) std.mem.Allocator.Error!?Scope,

    pub const Subject = union(enum) { function: usize, display: C.Type };

    pub const Scope = struct {
        context: *anyopaque,
        finish: *const fn (*anyopaque) void,

        pub fn end(s: Scope) void {
            s.finish(s.context);
        }
    };
};

pub const Inputs = struct {
    summaries: ?*const C.Replay.Summaries = null,
    observation: ?ReadObserver = null,
};

pub const Plan = struct {
    building_pack: bool = false,
    pack_seed: bool = false,
    a: std.mem.Allocator,
    module: C.Module,
    /// The target's C convention, which admits each C record by value (`Foreign.recordValue`).
    convention: abi.Convention,
    roots: []const u32,
    entries: std.ArrayList(Entry) = .empty,
    /// The direct calls of each scanned body, as (caller, callee) entries:
    /// release builds its callees before it from them.
    call_edges: std.ArrayList([2]u32) = .empty,
    /// The entry whose body discovery is scanning.
    scanning: ?u32 = null,
    operators: std.ArrayList(G.Entry) = .empty,
    index: std.AutoHashMapUnmanaged(u32, G.Entry) = .empty,
    gaps: std.ArrayList(Gap) = .empty,
    covered: usize = 0,
    unresolved: std.ArrayList(Gap) = .empty,
    complete: bool = true,
    checked_heap: bool,
    system_link: bool,
    root_args: ?F.ValueTypeId = null,
    root_io: ?F.ValueTypeId = null,
    /// Main returns an error union: start-up writes the error as `${err}`
    /// does, then drops it.
    root_error: bool = false,
    tests: bool = false,
    /// A hosted test would see the helper's file as its own executable. A
    /// test closure reaching such a binding plans a written test image instead.
    written_tests: bool = false,
    /// Package raw-pointer operations can observe or change process memory without a call.
    test_raw_pointers: bool = false,
    /// The closure reaches a binding that reads the program's own executable file.
    own_file: bool = false,
    /// `kova run` loads the program in memory through the hosted helper, as
    /// hosted tests are; the route sets it after the scan.
    hosted_program: bool = false,
    test_input: []const TestInput = &.{},
    display_index: Display.Index = .empty,
    display_book: ValueWalk.Book = .{},
    display_entries: std.ArrayList(DisplayEntry) = .empty,
    sanitizer: G.Sanitizer = .none,
    /// Development tier: user functions keep named trace frames.
    trace: bool = false,
    /// Release tier: bodies get full register allocation.
    release: bool = false,
    /// False for a release program built with `checks = false` (`G.Graph.checks`).
    checks: bool = true,
    /// The optimiser passes each body runs before selection; no default, so
    /// every plan names `release` or `development`.
    optimise: Opt.Config,
    tasks: std.ArrayList(Task.Record) = .empty,
    task_index: std.AutoHashMapUnmanaged(TaskSite, usize) = .empty,
    /// Interface arguments of a spawn whose receiver is a materialized copy:
    /// the record holds that copy (keyed by the `dyn` occurrence).
    task_detached: std.AutoHashMapUnmanaged(TaskSite, void) = .empty,
    /// String literals, whose bytes are static, and the `bytes` views of a
    /// whole String: an `own []u8` operand that views a literal or a fresh
    /// temporary text needs no snapshot (`Translate.borrowsText`).
    text_sites: std.AutoHashMapUnmanaged(BodySite, void) = .empty,
    loop_text: std.AutoHashMapUnmanaged(BodySite, std.ArrayList(F.OccId)) = .empty,
    /// Each constant array's storage as a type holds it, laid out at its first read,
    /// or null when it has no static layout: every read of it names the same bytes.
    constants: std.AutoHashMapUnmanaged(ConstantRead, ?G.Static) = .empty,
    passes: std.ArrayList(Pass) = .empty,
    closures: std.ArrayList(Closure) = .empty,
    closure_index: std.AutoHashMapUnmanaged(LexicalSite, G.Closure) = .empty,
    named_addresses: std.AutoHashMapUnmanaged(NamedSite, ?Address) = .empty,
    dynamic_callbacks: std.AutoHashMapUnmanaged(C.Type, G.Closure) = .empty,
    callable_prototypes: std.AutoHashMapUnmanaged(C.Type, ?Prototype) = .empty,
    checked_thunks: std.AutoHashMapUnmanaged(struct { function: u32, source: C.Type }, void) = .empty,
    indexed_thunks: bool = false,
    pass_index: std.AutoHashMapUnmanaged(PassSite, G.Outline) = .empty,
    library: bool = false,
    imports: std.ArrayList(Imported) = .empty,
    callbacks: std.ArrayList(Callback) = .empty,
    exports: std.ArrayList(Public) = .empty,
    pointer_prototypes: ?std.StringHashMapUnmanaged(*const CPrototype) = null,
    externs: ?std.StringHashMapUnmanaged(?Extern) = null,
    import_keys: std.StringHashMapUnmanaged(G.Import) = .empty,
    c_addresses: std.StringHashMapUnmanaged(CAddress) = .empty,
    key_recipes: std.ArrayList(KeyRecipe) = .empty,
    key_index: std.AutoHashMapUnmanaged(Key, ?V.KeyOp) = .empty,
    key_book: ValueWalk.Book = .{},
    visits: std.ArrayList(struct { name: image.Name, operation: ValueWalk.Kind, id: u32 }) = .empty,
    cleanup: Drop.Book = .{},
    partial: std.AutoHashMapUnmanaged(Parts.Key, *const Parts.Tree) = .empty,
    witness_tables: std.ArrayList(W.Table) = .empty,
    witness_index: std.AutoHashMapUnmanaged(u32, G.Witness) = .empty,
    /// Checked functions and the names derived from them and their types.
    internal_names: image.NameMap(void) = .empty,
    clones: std.AutoHashMapUnmanaged(C.Type, void) = .empty,
    clone_index: std.AutoHashMapUnmanaged(C.Type, ?Clone.Op) = .empty,
    clone_recipes: std.ArrayList(CloneRecipe) = .empty,
    clone_book: ValueWalk.Book = .{},
    discovery_recipes: std.StringArrayHashMapUnmanaged(void) = .empty,
    discovered_formats: std.AutoHashMapUnmanaged(struct { ty: C.Type, literal: bool }, void) = .empty,
    discovered_keys: std.AutoHashMapUnmanaged(Key, void) = .empty,
    discovered_drops: std.AutoHashMapUnmanaged(F.ValueTypeId, void) = .empty,
    handoff_entries: usize = 0,
    inputs: Inputs = .{},

    pub inline fn watch(p: *const Plan, subject: ReadObserver.Subject, phase: []const u8) !?ReadObserver.Scope {
        const observer = p.inputs.observation orelse return null;
        return observer.begin(observer.context, subject, phase);
    }

    /// The body and its pool-thread runner follow every checked entry.
    pub fn planCHandoff(p: *Plan, eligible: bool) !void {
        if (!eligible) return;
        const checked = p.entries.items.len;
        for (0..checked) |i| {
            const e = p.entries.items[i];
            if (p.module.functionAt(e.function).c_call_mark != .blocks or e.shape == null) continue;
            const body: G.Entry = @fromBackingInt(@intCast(p.entries.items.len));
            const run: G.Entry = @fromBackingInt(@backingInt(body) + 1);
            // Only the body can replay the declaration. The wrapper and runner
            // are synthesized even when the checker reused a summary.
            var copy = e;
            copy.handoff = .body;
            copy.name = try p.internalName(Handoff.scope, "b{s}", .{e.name.spelling});
            try p.entries.append(p.a, copy);
            try p.entries.append(p.a, .{
                .function = e.function,
                .name = try p.internalName(Handoff.scope, "r{s}", .{e.name.spelling}),
                .shape = handoff_run_shape,
                .handoff = .{ .run = body },
            });
            p.entries.items[i].summary = null;
            p.entries.items[i].handoff = .{ .wrapper = .{ .body = body, .run = run } };
            p.handoff_entries += 2;
        }
    }

    /// The entry a C caller starts on its own thread.
    pub fn cCallee(p: *const Plan, function: u32) G.Entry {
        const entry = p.index.get(function).?;
        const h = p.entries.items[@backingInt(entry)].handoff orelse return entry;
        return h.wrapper.body;
    }

    /// Entries the checked closure requested, without the generated handoff bodies after them.
    pub fn checkedEntries(p: *const Plan) []const Entry {
        return p.entries.items[0 .. p.entries.items.len - p.handoff_entries];
    }

    pub fn hostedTests(p: *const Plan) bool {
        return p.tests and !p.system_link and !p.written_tests;
    }

    /// A test image of its own, written or system-linked: C's `main` selects a root from its table.
    pub fn testImage(p: *const Plan) bool {
        return p.tests and !p.hostedTests();
    }

    /// The image the hosted helper loads in memory: no C `main`, runtime
    /// bindings resolved through the hosted runtime.
    pub fn hosted(p: *const Plan) bool {
        return p.hostedTests() or p.hosted_program;
    }

    pub fn stdPack(p: *const Plan) ?@import("../std_pack.zig").Pack {
        const lib = p.module.pack orelse return null;
        std.debug.assert(!p.system_link and !p.library and !p.release);
        return lib.packs.get(if (p.hosted()) .hosted else .written).?;
    }

    pub fn packedName(p: *const Plan, name: image.Name) bool {
        const pack = p.stdPack() orelse return false;
        return pack.lookup(name) != null;
    }

    /// How the main adapter's result becomes the exit status.
    pub fn mainStatus(p: *const Plan) image.ExitStatus {
        return if (p.entries.items[0].shape.?.result != null or p.root_error) .returned_u8 else .zero;
    }

    pub fn startCheckedHeap(p: *const Plan) bool {
        // System-linked runtimes start with checking enabled, including during C constructors.
        return p.checked_heap and !p.system_link;
    }

    pub fn taskOutline(p: *const Plan, index: usize, role: Task.Callback) G.Outline {
        return @fromBackingInt(@intCast(p.passes.items.len + 4 * index + @backingInt(role)));
    }

    pub fn cleanupCount(p: *const Plan) usize {
        return if (p.cleanup.jobs.items.len == 0) 0 else 2 + p.cleanup.steps.items.len;
    }

    pub fn dropName(p: *Plan, role: []const u8, ty: ?F.ValueTypeId) Error!image.Name {
        const t = ty orelse return p.internalName("core cleanup", "{s}", .{role});
        return p.internalName("core cleanup", "{s}.{s}.{f}", .{ role, @tagName(t.mode), p.typeSpelling(t.source) });
    }

    pub fn drop(p: *const Plan, g: *G.Graph, ty: F.ValueTypeId, address: G.Value) Error!void {
        const plain_tables = p.release and !p.trace and p.sanitizer == .none and p.optimise.passes.contains(.@"inline");
        try p.cleanup.emit(g, p.module.typeDecls(), p.cleanupEntry(0), ty, address, null, plain_tables);
    }

    pub fn dropSuffix(p: *const Plan, g: *G.Graph, ty: F.ValueTypeId, address: G.Value, start: G.Value) Error!void {
        std.debug.assert(ty.mode == .item_run);
        try p.cleanup.emit(g, p.module.typeDecls(), p.cleanupEntry(0), ty, address, start, false);
    }

    pub fn cleanupEntry(p: *const Plan, ordinal: u32) G.Entry {
        return @fromBackingInt(@as(u32, @intCast(p.entries.items.len)) + ordinal);
    }

    pub fn gap(p: *Plan, entry: []const u8, occurrence: ?F.OccId, reason: []const u8) !void {
        try p.gaps.append(p.a, .{ .entry = entry, .occurrence = occurrence, .reason = reason });
    }

    /// `gap`, of a C call or entry whose records are `typed`'s: `disputed_record` where
    /// one of them is.
    fn cGap(p: *Plan, gap_: Gap, typed: Typed) !void {
        var g = gap_;
        if (try Foreign.disputed(p.a, p.module.typeDecls(), p.convention, typed.result, typed.params)) |t| {
            g.reason = disputed_record;
            g.record = t;
            g.returned = typed.result == t;
        }
        try p.gaps.append(p.a, g);
    }

    /// Discovery could not enumerate this edge. Keep it independently of
    /// capability gaps: gapped operations may still have known dependencies.
    pub fn unresolvedEdge(p: *Plan, entry: []const u8, occurrence: ?F.OccId, reason: []const u8) Error!void {
        p.complete = false;
        try p.unresolved.append(p.a, .{ .entry = entry, .occurrence = occurrence, .reason = reason });
    }

    const DisplayEntry = struct { key: Display.Key, step: ?Display.Step = null, name: @FieldType(Entry, "name") };

    pub fn displayBase(p: *const Plan) usize {
        return p.cloneBase() + p.clone_recipes.items.len;
    }

    /// One runner per operation with a recursive recipe, after the display entries.
    pub fn walks(p: *const Plan, kind: ValueWalk.Kind) bool {
        return p.walkBook(kind).anyRecursive(kind);
    }

    pub fn walkBook(p: *const Plan, kind: ValueWalk.Kind) *const ValueWalk.Book {
        return switch (kind) {
            .display => &p.display_book,
            .equal, .hash => &p.key_book,
            .clone => &p.clone_book,
        };
    }

    /// Only recursive recipes need a second entry, their visit on a shared stack.
    fn addVisits(p: *Plan, book: *ValueWalk.Book, recipes: anytype) Error!void {
        for (book.nodes.items, recipes, 0..) |*node, recipe, i| {
            if (!node.recursive) continue;
            node.ordinal = @intCast(p.visits.items.len);
            const name = try p.internalName("core visit", "{s}.{s}", .{ @tagName(node.operation), recipe.name.spelling });
            try p.visits.append(p.a, .{ .name = name, .operation = node.operation, .id = @intCast(i) });
        }
    }

    pub fn walkEntry(p: *const Plan, kind: ValueWalk.Kind) G.Entry {
        var n = p.displayBase() + p.display_entries.items.len;
        for (std.enums.values(ValueWalk.Kind)) |k| {
            if (k == kind) break;
            n += @intFromBool(p.walks(k));
        }
        return @fromBackingInt(@as(u32, @intCast(n)));
    }

    pub fn visitBase(p: *const Plan) usize {
        return p.displayBase() + p.display_entries.items.len + p.walkCount() - p.visits.items.len;
    }

    pub fn walkCount(p: *const Plan) usize {
        var n: usize = p.visits.items.len;
        for (std.enums.values(ValueWalk.Kind)) |k| n += @intFromBool(p.walks(k));
        return n;
    }

    pub fn display(p: *const Plan) Display.Emitter {
        return .{ .types = p.module.typeDecls(), .index = &p.display_index, .base = p.displayBase() };
    }

    /// A use site's display: planned, with everything it reaches planned too.
    fn requireDisplay(p: *Plan, key: Display.Key) Error!?u32 {
        const id = try p.internDisplay(key);
        return if (try p.display_book.settle(p.a, id)) id else null;
    }

    fn internDisplay(p: *Plan, key: Display.Key) Error!u32 {
        if (p.display_index.get(key)) |id| return id;
        // Reserve before planning children: a recursive child names this entry.
        const id = try p.display_book.reserve(p.a, .display);
        std.debug.assert(id == p.display_entries.items.len);
        try p.display_index.put(p.a, key, id);
        const name = try p.internalName("core display", "{s}.{s}.{f}", .{ if (key.literal) "literal" else "text", @tagName(key.ty.mode), p.typeSpelling(key.ty.source) });
        try p.display_entries.append(p.a, .{ .key = key, .name = name });
        const step = try p.planDisplay(key);
        var children: []const u32 = &.{};
        if (step) |planned| {
            const keys = try planned.dependencies(p.a);
            const ids = try p.a.alloc(u32, keys.len);
            for (ids, keys) |*child, k| child.* = try p.internDisplay(k);
            children = ids;
        }
        p.display_entries.items[id].step = step;
        p.display_book.define(id, children, step != null);
        return id;
    }

    fn planDisplay(p: *Plan, key: Display.Key) Error!?Display.Step {
        const types = p.module.typeDecls();
        const how = Text.recipe(types, key.ty, .{ .literal = key.literal }, false) orelse return null;
        if (how != .custom) return Display.Step.plan(p.a, types, key, how);
        const f = how.custom;
        try p.request(f);
        const facts = p.module.functionAt(f).body.facts orelse return null;
        const formal = facts.binding(facts.formal(0)).type;
        const out = facts.binding(facts.formal(1)).type;
        if (!V.readArgumentCovered(types, formal, key.ty, true) or !Text.isOutput(out)) return null;
        return .{ .custom = .{ .callee = p.index.get(f).?, .formal = formal } };
    }

    pub fn request(p: *Plan, function: u32) !void {
        const e = try p.requestEntry(function);
        p.entries.items[e].referenced = true;
    }

    /// A direct call in the body being scanned.
    fn requestCall(p: *Plan, function: u32) !void {
        const caller = p.scanning orelse return p.request(function);
        const e = try p.requestEntry(function);
        p.entries.items[e].calls +|= 1;
        try p.call_edges.append(p.a, .{ caller, e });
    }

    fn requestEntry(p: *Plan, function: u32) !u32 {
        const slot = try p.index.getOrPut(p.a, function);
        if (slot.found_existing) return @backingInt(slot.value_ptr.*);
        slot.value_ptr.* = @fromBackingInt(@intCast(p.entries.items.len));
        const f = p.module.functionAt(function);
        const operator = p.optimise.dev_operators and f.declared_operator;
        if (operator) try p.operators.append(p.a, slot.value_ptr.*);
        const identity = f.identity orelse std.debug.panic("core: missing identity for function {s}", .{f.name});
        try p.entries.append(p.a, .{
            .function = function,
            .dev_operator = operator,
            .name = try p.registerName("kova", try p.a.dupeSentinel(u8, identity, 0)),
        });
        return @intCast(p.entries.items.len - 1);
    }

    /// The requested function's checker identity, stable across unrelated edits.
    pub fn linkSpelling(p: *const Plan, function: u32) [:0]const u8 {
        return p.entries.items[@backingInt(p.index.get(function).?)].name.spelling;
    }

    pub fn keyBase(p: *const Plan) usize {
        return p.entries.items.len + p.cleanupCount();
    }

    // No discovery or index entry for primitive comparisons, including
    // string matches. Translation can derive the same operation directly.
    fn primitiveEquality(ty: C.Type) ?V.KeyOp {
        if (ty == .string) return .bytes;
        if (V.scalar(ty)) |lane| return .{ .lane = lane };
        return null;
    }

    pub fn keyOp(p: *const Plan, kind: V.KeyKind, ty: C.Type) V.KeyOp {
        if (kind == .equal) if (primitiveEquality(ty)) |op| return op;
        return p.key_index.get(.{ .operation = kind, .ty = ty }).?.?;
    }

    /// A use site's key operation: planned, with every generated recipe it
    /// reaches planned too.
    fn requireKey(p: *Plan, kind: V.KeyKind, ty: C.Type) Error!?V.KeyOp {
        const op = try p.internKey(kind, ty) orelse return null;
        if (op == .generated and !try p.key_book.settle(p.a, @intCast(op.generated.index))) return null;
        return op;
    }

    fn internKey(p: *Plan, kind: V.KeyKind, ty: C.Type) Error!?V.KeyOp {
        if (kind == .equal) if (primitiveEquality(ty)) |op| return op;
        const key: Key = .{ .operation = kind, .ty = ty };
        const row = try p.key_index.getOrPut(p.a, key);
        if (row.found_existing) return row.value_ptr.*;
        row.value_ptr.* = null;
        const op = try p.planKey(key);
        p.key_index.getPtr(key).?.* = op;
        if (op == null) try p.discoverKey(key);
        return op;
    }

    pub fn stringOrder(p: *const Plan, op: C.BinOp, ty: F.ValueTypeId) ?G.Comparison {
        if (F.layout(p.module.typeDecls(), ty) != .string) return null;
        return switch (op) {
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            else => null,
        };
    }

    /// An order on a type parameter stays a binary occurrence through specialization:
    /// its instance can have a built-in comparison or call the declared operator.
    pub fn writtenOrder(p: *const Plan, op: C.BinOp, ty: F.ValueTypeId) ?Order {
        const form = @import("../ast.zig").Operator.comparison(op) orelse return null;
        if (form.base != .lt) return null;
        const function = p.module.typeAt(ty.source.namedIndex() orelse return null).lt orelse return null;
        return .{ .function = function, .reversed = form.reversed, .negate = form.negate };
    }

    fn userKey(p: *const Plan, kind: V.KeyKind, ty: C.Type) ?u32 {
        const decl = p.module.typeAt(ty.namedIndex() orelse return null).*;
        return if (kind == .equal) decl.eq else decl.hash;
    }

    fn planKey(p: *Plan, key: Key) Error!?V.KeyOp {
        const types = p.module.typeDecls();
        const ty: F.ValueTypeId = .{ .source = key.ty };
        if (key.operation == .equal) {
            if (key.ty == .void) return .unit;
            if (V.cPointer(types, ty) == .lane) return .{ .lane = .ptr };
            if (V.byteSlice(types, ty) or D.byteList(types, ty)) return .bytes;
        } else {
            const h = p.module.hashing orelse return null;
            if (key.ty == .string or key.ty.isInt() or key.ty == .bool) {
                const string = key.ty == .string;
                const fun = if (string) h.string else h.int;
                try p.request(fun);
                return .{ .hash_builtin = .{ .entry = p.index.get(fun).?, .lane = if (string) .ptr else V.scalar(key.ty).? } };
            }
        }
        // A List compares as its run of items, as a slice does (the same
        // result as its `==`), so a type nested through one is a recipe the
        // walk reaches instead of a call per level.
        const list = key.operation == .equal and V.list(types, ty) != null;
        if (!list) if (p.userKey(key.operation, key.ty)) |function| {
            try p.request(function);
            const decl = p.module.functionAt(function).*;
            const facts = decl.body.facts orelse return null;
            const signature = facts.signature(decl.ret orelse .void);
            const arity: usize = if (key.operation == .equal) 2 else 1;
            const result: C.Type = if (key.operation == .equal) .bool else .u64;
            if (signature.convention != .kova or signature.formals.len != arity or signature.result.source != result) return null;
            const formal = facts.binding(facts.formal(0)).type;
            if (formal.source != key.ty or (formal.mode != .read_view and formal.mode != .read_place and formal.mode != .copy)) return null;
            if (arity == 2 and !std.meta.eql(formal, facts.binding(facts.formal(1)).type)) return null;
            if (V.layout(types, formal) == null) return null;
            return .{ .written = .{ .entry = p.index.get(function).?, .formal = formal } };
        };
        const stored = V.layout(types, ty) orelse return null;
        if (!stored.isHome()) return null;
        const symbolic = F.layout(types, ty);
        const tagged = symbolic == .optional or (symbolic == .result and key.operation == .equal);
        const slice = (symbolic == .slice and key.operation == .equal) or list;
        const decl = if (tagged) null else declAt(types, key.ty.namedIndex() orelse return null).*;
        if (decl) |d| {
            if (d.c_record != null or (!slice and (if (key.operation == .equal) !d.equality else !d.derived_hash))) return null;
            if (d.variants) |arms| {
                if (arms.len == 0) return null;
                // A derived Kova enum with no fields stores only its tag, at
                // offset zero. Imported C enums already compare as integers.
                if (key.operation == .equal and !d.hasPayload()) return .{ .lane = V.enum_tag };
            }
        }
        const index = p.key_recipes.items.len;
        const node = try p.key_book.reserve(p.a, key.operation.walk());
        std.debug.assert(node == index);
        const operation: V.KeyOp = .{ .generated = .{ .index = index, .stored = ty } };
        try p.key_recipes.append(p.a, .{ .ty = key.ty, .name = try p.internalName("core key", "{s}.{f}", .{ @tagName(key.operation), p.typeSpelling(key.ty) }) });
        // Indirect fields can return to this entry. An unplannable child still
        // propagates a gap to every use that reaches this recipe.
        p.key_index.getPtr(key).?.* = operation;
        const body = try p.keyBody(key, ty, stored, symbolic, slice, decl);
        p.key_book.define(@intCast(index), if (body) |b| try b.children(p.a) else &.{}, body != null);
        p.key_recipes.items[index].body = body;
        if (body == null) try p.discoverKey(key);
        return operation;
    }

    fn keyBody(p: *Plan, key: Key, ty: F.ValueTypeId, stored: V.Layout, symbolic: Symbolic, slice: bool, decl: ?C.TypeDecl) Error!?V.KeyBody {
        const types = p.module.typeDecls();
        var body: V.KeyBody = .{ .operation = key.operation, .stored = ty, .structure = undefined };
        body.structure = if (symbolic == .optional)
            .{ .optional = (try p.internKey(key.operation, symbolic.optional.payload.source)) orelse return null }
        else if (symbolic == .result)
            .{ .result = .{
                .ok = (try p.internKey(.equal, symbolic.result.ok.source)) orelse return null,
                .err = (try p.internKey(.equal, symbolic.result.err.source)) orelse return null,
            } }
        else if (stored == .array) blk: {
            const array = stored.array;
            const item: F.ValueTypeId = .{ .source = decl.?.fields[0].type };
            if (array.count == 0) break :blk .{ .fields = &.{} };
            if (key.operation == .hash and p.packedHashArray(key.ty))
                break :blk .{ .packed_array = .{ .bytes = stored.bytes().size, .hash = (try p.internKey(.hash, .string)).? } };
            break :blk .{ .run = .{ .length = .{ .fixed = array.count }, .stride = array.item.size, .item = item, .op = (try p.internKey(key.operation, item.source)) orelse return null } };
        } else if (slice) blk: {
            const run = D.layout(types, ty) orelse return null;
            // An item's comparison runs under `[]T == []T`, and under `List<T> == List<T>` too for a List.
            break :blk .{ .run = .{ .length = .{ .descriptor = .{ .items = run.backing.descriptor.items, .count = run.backing.descriptor.count } }, .stride = run.stride orelse return null, .item = run.item, .op = (try p.internKey(.equal, run.item.source)) orelse return null, .std_frames = if (symbolic == .slice) 1 else 2 } };
        } else if (decl.?.variants) |variants| blk: {
            const arms = try p.a.alloc([]const V.KeyMember, variants.len);
            for (arms, variants) |*arm, variant| arm.* = (try p.keyFields(key.operation, variant.fields)) orelse return null;
            break :blk .{ .variants = arms };
        } else .{ .fields = (try p.keyFields(key.operation, decl.?.fields)) orelse return null };
        if (key.operation == .hash) {
            const h = p.module.hashing.?;
            if (body.structure == .variants) {
                try p.request(h.int);
                body.hash_int = p.index.get(h.int).?;
            }
            const mixing = switch (body.structure) {
                .fields => |fields| fields.len != 0,
                .variants => |arms| mixing: {
                    for (arms) |arm| if (arm.len != 0) break :mixing true;
                    break :mixing false;
                },
                .run => true,
                else => false,
            };
            if (mixing) {
                try p.request(h.mix);
                body.hash_mix = p.index.get(h.mix).?;
            }
        }
        return body;
    }

    fn keyFields(p: *Plan, kind: V.KeyKind, fields: []const C.TypeDecl.Field) Error!?[]const V.KeyMember {
        const members = try p.a.alloc(V.KeyMember, fields.len);
        var cursor: V.MemberCursor = .{};
        for (fields, members) |field, *member| {
            const ty: F.ValueTypeId = .{ .source = field.type };
            if (V.layout(p.module.typeDecls(), ty) == null) return null;
            member.* = .{ .field = cursor.next(p.module.typeDecls(), field), .op = (try p.internKey(kind, field.type)) orelse return null };
        }
        return members;
    }

    /// Walk the checked operation, not its layout. A failed member layout
    /// cannot hide later members, and indirect members use the same typed key.
    fn discoverKey(p: *Plan, key: Key) Error!void {
        if ((try p.discovered_keys.getOrPut(p.a, key)).found_existing) return;
        const ty = key.ty;
        const types = p.module.typeDecls();
        const hashes = p.module.hashing;
        if (key.operation == .hash) {
            const hash = hashes orelse return p.unresolvedEdge(try p.typeKey(ty), null, "std hash bindings absent");
            if (ty == .string or ty.isInt() or ty == .bool) {
                return p.request(if (ty == .string) hash.string else hash.int);
            }
        }
        if (key.operation == .equal and (ty == .void or ty.isNumber() or ty == .bool or ty == .string)) return;
        if (ty.isOptional() or (ty.isUnion() and key.operation == .equal)) {
            try p.discoveryRecipe("key:{s}:{s}", .{ @tagName(key.operation), try p.typeKey(ty) });
            if (ty.isOptional()) return p.discoverKey(.{ .operation = key.operation, .ty = ty.item() });
            try p.discoverKey(.{ .operation = .equal, .ty = ty.unionValue() });
            return p.discoverKey(.{ .operation = .equal, .ty = ty.unionError() });
        }
        if (p.userKey(key.operation, ty)) |fun| return p.request(fun);
        const decl = declAt(types, ty.namedIndex() orelse return).*;
        if (key.operation == .equal) {
            // Pointers compare addresses; byte runs compare bytes. Neither
            // operation enters the declaration of the referenced object.
            if (decl.slice) |item| return p.discoverKey(.{ .operation = .equal, .ty = item });
            if (!decl.equality or decl.pointee != null or decl.c_record != null or decl.list != null or decl.func != null or decl.export_fn != null) return;
        } else if (!decl.derived_hash) return;
        try p.discoveryRecipe("key:{s}:{s}", .{ @tagName(key.operation), try p.typeKey(ty) });
        if (decl.array == 0) return;
        if (key.operation == .hash and decl.array != null and p.packedHashArray(ty)) return p.request(hashes.?.string);
        if (decl.variants) |arms| {
            if (key.operation == .hash and arms.len != 0) try p.request(hashes.?.int);
            for (arms) |arm| try p.discoverKeyFields(key.operation, arm.fields);
        } else try p.discoverKeyFields(key.operation, decl.fields);
    }

    fn discoverKeyFields(p: *Plan, kind: V.KeyKind, fields: []const C.TypeDecl.Field) Error!void {
        if (kind == .hash and fields.len != 0) try p.request(p.module.hashing.?.mix);
        for (fields) |field| try p.discoverKey(.{ .operation = kind, .ty = field.type });
    }

    fn packedHashArray(p: *const Plan, ty: C.Type) bool {
        var item = ty;
        while (item.namedIndex()) |i| {
            const decl = p.module.typeAt(i).*;
            if (decl.array == null or decl.fields.len == 0) return false;
            item = decl.fields[0].type;
        }
        return item.isInt() or item == .bool;
    }

    fn prototype(p: *Plan, source: C.Type) Error!?Prototype {
        const slot = try p.callable_prototypes.getOrPut(p.a, source);
        if (!slot.found_existing) slot.value_ptr.* = try Prototype.init(p.a, p.module.typeDecls(), source);
        return slot.value_ptr.*;
    }

    /// A closure, named by what it is for (`internalName`): an anonymous function by its
    /// place in the function that holds it, `c` and its index in its parent's body before
    /// its parent's name, which ends in the function's link spelling; an adapter to a named
    /// function by `a`, or `s` for a scoped one, the function value's type and the
    /// function's link spelling; a dynamic callback by `d` and its type.
    fn addClosure(p: *Plan, proto: Prototype, target: @FieldType(Closure, "binding")) Error!G.Closure {
        const id: G.Closure = @fromBackingInt(@intCast(p.closures.items.len));
        const scope = "core closure";
        const name = switch (target) {
            .lexical => |l| if (l.parent) |parent|
                try p.internalName(scope, "c{d}.{s}", .{ l.index, p.closures.items[@backingInt(parent)].name.spelling })
            else
                try p.internalName(scope, "c{d}.{s}", .{ l.index, p.linkSpelling(l.function) }),
            .named => |n| try p.internalName(scope, "{s}{f}.{s}", .{ if (n.scoped) "s" else "a", p.typeSpelling(n.source), p.linkSpelling(n.function) }),
            .dynamic => |source| try p.internalName(scope, "d{f}", .{p.typeSpelling(source)}),
        };
        try p.closures.append(p.a, .{ .name = name, .proto = proto, .binding = target });
        return id;
    }

    fn namedAddress(p: *Plan, key: NamedSite) Error!?Address {
        const slot = try p.named_addresses.getOrPut(p.a, key);
        if (!slot.found_existing) slot.value_ptr.* = try p.planNamedAddress(key);
        return slot.value_ptr.*;
    }

    fn planNamedAddress(p: *Plan, key: NamedSite) Error!?Address {
        if (!p.indexed_thunks) {
            for (p.module.thunks) |thunk| try p.checked_thunks.put(p.a, .{ .function = thunk.func, .source = thunk.type }, {});
            p.indexed_thunks = true;
        }
        const thunk = p.checked_thunks.contains(.{ .function = key.function, .source = key.source });
        const decl = p.module.functionAt(key.function).*;
        if (thunk) try p.discoverAdapter(.{ .func = key.function, .type = key.source });
        const proto = (try p.prototype(key.source)) orelse return null;
        // An interface method's dispatch entry has a checked signature but no body.
        const sig = decl.dispatch_signature;
        const facts = decl.body.facts;
        if (sig == null and facts == null) return null;
        const result = if (sig) |x| x.result else facts.?.signature(decl.ret orelse .void).result;
        const formals = if (sig) |x| x.formals.len else facts.?.template.signature.formals.len;
        const types = p.module.typeDecls();
        if (decl.iterator or proto.formals.len != formals or
            result.source != proto.result.source or !V.sameRepr(types, result, proto.result)) return null;
        const arguments = try p.a.alloc(NamedAdapter.Argument, proto.formals.len);
        const signature = declAt(types, key.source.namedIndex().?).func.?;
        var adapted = false;
        for (proto.formals, signature.params, arguments, 0..) |param, written, *arg, i| {
            const formal = formalType(decl, @intCast(i)).?;
            const input = V.layout(types, param).?;
            const dest = V.layout(types, formal) orelse return null;
            if (formal.source != param.source) return null;
            arg.* = .{ .input = param, .formal = formal, .adapt = .identity };
            if (written.mode == .own and input == .lane and dest == .callback) {
                const callback = (try p.prototype(param.source)) orelse return null;
                try p.dynamicCallback(param.source, callback);
                arg.adapt = .{ .callback = p.dynamic_callbacks.get(param.source).? };
            } else if (thunk and written.mode == .own and param.needsDrop(types) and !formal.needsDrop(types)) {
                // The checked adaptation holds the incoming owner across the
                // borrow and drops it on normal return, including error values.
                if (param.mode == .item_run or !input.isHome() or !(dest == .address or V.installs(types, formal, param))) return null;
                if (!try p.requireDrop(param)) return null;
                arg.adapt = .borrow_owner;
            } else if (V.offeredFormal(types, formal, param)) |adapt| {
                if (adapt == .read_home) arg.adapt = .read_home;
            } else {
                // The same transport home can back a borrow of offered plain data.
                if (!thunk or written.mode != .own or !input.isHome() or dest != .address) return null;
            }
            adapted = adapted or arg.adapt != .identity;
        }
        // A transported entry is called directly, never through its bare address.
        if (!adapted and !key.scoped and !try transports(p, decl)) return .direct;
        if (key.scoped) try p.discoveryRecipe("named callback:{s}:{s}", .{ decl.identity orelse decl.name, try p.typeKey(key.source) }) else if (!thunk)
            try p.discoveryRecipe("function adapter:{s}:{s}", .{ decl.identity orelse decl.name, try p.typeKey(key.source) });
        return .{ .adapter = try p.addClosure(proto, .{ .named = .{ .function = key.function, .source = key.source, .scoped = key.scoped, .arguments = arguments } }) };
    }

    fn formalsMatch(p: *const Plan, proto: Prototype, facts: *const F.Body) bool {
        if (proto.formals.len != facts.template.signature.formals.len) return false;
        for (proto.formals, 0..) |param, i| {
            const actual = facts.binding(facts.formal(@intCast(i))).type;
            if (V.layout(p.module.typeDecls(), actual) == null or V.offeredFormal(p.module.typeDecls(), actual, param) == null) return false;
        }
        return true;
    }

    fn dynamicCallback(p: *Plan, source: C.Type, proto: Prototype) Error!void {
        const s = try p.dynamic_callbacks.getOrPut(p.a, source);
        if (!s.found_existing) {
            try p.discoveryRecipe("dynamic callback:{s}", .{try p.typeKey(source)});
            s.value_ptr.* = try p.addClosure(proto, .{ .dynamic = source });
        }
    }

    fn discoverAdapter(p: *Plan, thunk: C.Thunk) Error!void {
        const f = p.module.functionAt(thunk.func).*;
        const signature = p.module.typeAt(thunk.type.namedIndex().?).func.?;
        try p.discoveryRecipe("function adapter:{s}:{s}", .{ f.identity orelse f.name, try p.typeKey(thunk.type) });
        const facts = f.body.facts orelse return p.unresolvedEdge(f.identity orelse f.name, null, "function adapter formal facts absent");
        for (signature.params, 0..) |param, i| {
            if (param.mode != .own) continue;
            const formal = facts.binding(facts.formal(@intCast(i))).type;
            if (!formal.needsDrop(p.module.typeDecls())) try p.discoverDrop(.{ .source = param.type });
        }
    }

    fn discoveryRecipe(p: *Plan, comptime fmt: []const u8, args: anytype) Error!void {
        try p.discovery_recipes.put(p.a, try std.fmt.allocPrint(p.a, fmt, args), {});
    }

    /// A private entry, by its declared symbol: never a public export.
    fn cEntry(p: *Plan, symbol: []const u8, proto: G.Shape, target: @FieldType(Callback, "target")) Error!void {
        switch (target) {
            .kova => |kova| {
                try p.request(kova.function);
                const f = p.module.functionAt(kova.function).*;
                try p.discoveryRecipe("export:{s}", .{f.identity orelse f.name});
            },
            .forward => {},
        }
        const id: G.Callback = @fromBackingInt(@intCast(p.callbacks.items.len));
        try p.c_addresses.put(p.a, symbol, .{ .entry = id });
        try p.callbacks.append(p.a, .{ .key = symbol, .proto = proto, .target = target, .name = .init("core C callback", try p.a.dupeSentinel(u8, symbol, 0)) });
    }

    pub fn typeKey(p: *const Plan, ty: C.Type) Error![]const u8 {
        if (ty.isOptional()) return std.fmt.allocPrint(p.a, "?{s}", .{try p.typeKey(ty.item())});
        if (ty.isUnion()) return std.fmt.allocPrint(p.a, "!{s}:{s}", .{ try p.typeKey(ty.unionValue()), try p.typeKey(ty.unionError()) });
        if (ty.namedIndex()) |i| {
            const decl = p.module.typeAt(i).*;
            return decl.identity orelse decl.name;
        }
        return @tagName(ty);
    }

    /// `ty` in an internal name: from its checker identity, not its index, which a type
    /// declared or instantiated elsewhere changes, with the bytes of every test that reaches a
    /// recipe named by it (`driver/test_cache.zig`). No spelling is the start of another, so
    /// one followed by more text is read back one way: `?` and an optional's item, `!` and a
    /// result's value and error, `B` and a built-in's length-prefixed tag, or a declared
    /// type's length-prefixed identity.
    fn writeType(p: *const Plan, w: *std.Io.Writer, ty: C.Type) std.Io.Writer.Error!void {
        if (ty.isOptional()) {
            try w.writeByte('?');
            return p.writeType(w, ty.item());
        }
        if (ty.isUnion()) {
            try w.writeByte('!');
            try p.writeType(w, ty.unionValue());
            return p.writeType(w, ty.unionError());
        }
        const i = ty.namedIndex() orelse {
            const tag = @tagName(ty);
            return w.print("B{d}:{s}", .{ tag.len, tag });
        };
        const decl = p.module.typeAt(i);
        const identity = decl.identity orelse std.debug.panic("core: missing identity for type {s}", .{decl.name});
        try w.print("{d}:{s}", .{ identity.len, identity });
    }

    /// An internal definition's name: `spelling`, made of fixed-form parts (numbers, tags,
    /// `writeType`'s spellings) and ended by at most one identity of another kind (a
    /// function's link spelling), so no two keys give one spelling.
    fn internalName(p: *Plan, scope: []const u8, comptime fmt: []const u8, args: anytype) Error!image.Name {
        var text: std.Io.Writer.Allocating = .init(p.a);
        text.writer.print(fmt, args) catch return error.OutOfMemory;
        return p.registerName(scope, text.toOwnedSliceSentinel(0) catch return error.OutOfMemory);
    }

    fn registerName(p: *Plan, scope: []const u8, spelling: [:0]const u8) Error!image.Name {
        const name: image.Name = .init(scope, spelling);
        if ((try p.internal_names.getOrPut(p.a, name)).found_existing)
            std.debug.panic("core: two internal definitions named {s}|{s}", .{ scope, spelling });
        return name;
    }

    const TypeSpelling = struct {
        p: *const Plan,
        ty: C.Type,
        pub fn format(t: TypeSpelling, w: *std.Io.Writer) std.Io.Writer.Error!void {
            return t.p.writeType(w, t.ty);
        }
    };

    fn typeSpelling(p: *const Plan, ty: C.Type) TypeSpelling {
        return .{ .p = p, .ty = ty };
    }

    fn listItem(p: *const Plan, decl: C.TypeDecl) ?C.Type {
        const list = decl.list orelse return null;
        return p.module.typeAt(decl.fields[list.items].type.namedIndex() orelse return null).pointee;
    }

    /// The semantic formatter request does not need offsets, registers or an
    /// admitted output buffer. Witness adapters request text and literal forms.
    fn discoverFormat(p: *Plan, ty: C.Type, literal: bool) Error!void {
        if ((try p.discovered_formats.getOrPut(p.a, .{ .ty = ty, .literal = literal })).found_existing) return;
        try p.discoveryRecipe("{s}:{s}", .{ if (literal) "literal" else "format", try p.typeKey(ty) });
        if (ty.isOptional()) return p.discoverFormat(ty.item(), literal);
        if (ty.isUnion()) {
            try p.discoverFormat(ty.unionError(), true);
            return p.discoverFormat(ty.unionValue(), true);
        }
        const decl = p.module.typeAt(ty.namedIndex() orelse return).*;
        if (decl.format) |hook| if (!literal or decl.format_literal) return p.request(hook);
        // Interface formatters use the operand's existing witness, whose
        // targets are requested where that witness is materialized.
        if (decl.interface != null or decl.pointee != null or decl.func != null or decl.mutex or decl.c_record != null or decl.array == 0) return;
        if (p.listItem(decl)) |item| return p.discoverFormat(item, true);
        if (decl.variants) |arms| {
            for (arms) |arm| for (arm.fields) |field| try p.discoverFormat(field.type, true);
        } else for (decl.fields) |field| try p.discoverFormat(field.type, true);
    }

    pub fn cloneBase(p: *const Plan) usize {
        return p.keyBase() + p.key_recipes.items.len;
    }

    pub fn cloneOp(p: *const Plan, ty: C.Type) Clone.Op {
        return p.clone_index.get(ty).?.?;
    }

    /// A use site's clone: planned, with every generated recipe it reaches
    /// planned too.
    fn requireClone(p: *Plan, ty: C.Type) Error!?Clone.Op {
        const op = try p.internClone(ty) orelse return null;
        if (op == .generated and !try p.clone_book.settle(p.a, @intCast(op.generated))) return null;
        return op;
    }

    fn internClone(p: *Plan, ty: C.Type) Error!?Clone.Op {
        const row = try p.clone_index.getOrPut(p.a, ty);
        if (row.found_existing) return row.value_ptr.*;
        row.value_ptr.* = null;
        const op = try p.planClone(ty);
        p.clone_index.getPtr(ty).?.* = op;
        if (op == null) try p.discoverClone(ty);
        return op;
    }

    fn planClone(p: *Plan, source: C.Type) Error!?Clone.Op {
        const types = p.module.typeDecls();
        const ty: F.ValueTypeId = .{ .source = source };
        const stored = V.layout(types, ty) orelse return null;
        if (source == .string) return .text;
        if (!ty.needsDrop(types)) return .{ .copy = stored.bytes() };
        const decl = if (source.namedIndex()) |i| declAt(types, i).* else null;
        // A List clones its items in order (the same result as its `clone`)
        // in a generated recipe, so a type nested through one is a recipe
        // the walk reaches instead of a call per level.
        const list = V.list(types, ty);
        if (decl) |d| if (list == null) {
            if (d.clone) |function| {
                try p.request(function);
                const f = p.module.functionAt(function).*;
                const facts = f.body.facts orelse return null;
                const sig = facts.signature(f.ret orelse .void);
                if (sig.convention != .kova or sig.formals.len != 1 or !std.meta.eql(ty, sig.result) or !stored.isHome()) return null;
                const formal = facts.binding(facts.formal(0)).type;
                if (formal.source != source or (formal.mode != .read_view and formal.mode != .read_place and formal.mode != .copy) or V.layout(types, formal) == null) return null;
                return .{ .written = .{ .entry = p.index.get(function).?, .formal = formal } };
            }
            if (d.drops or d.handle or d.c_record != null) return null;
            if (d.variants) |arms| if (arms.len == 0) return null;
        };
        const symbolic = F.layout(types, ty);
        const index = p.clone_recipes.items.len;
        try p.clone_recipes.append(p.a, .{ .name = try p.internalName("core clone", "t{f}", .{p.typeSpelling(source)}) });
        const op: Clone.Op = .{ .generated = index };
        const node = try p.clone_book.reserve(p.a, .clone);
        std.debug.assert(node == index);
        p.clone_index.getPtr(source).?.* = op;
        const body = if (list) |l| try p.cloneList(ty, l) else try p.cloneBody(ty, stored, symbolic, decl);
        p.clone_book.define(@intCast(index), if (body) |b| try b.children(p.a) else &.{}, body != null);
        p.clone_recipes.items[index].body = body;
        if (body == null) try p.discoverClone(source);
        return op;
    }

    fn cloneBody(p: *Plan, ty: F.ValueTypeId, stored: V.Layout, symbolic: Symbolic, decl: ?C.TypeDecl) Error!?Clone.Body {
        return .{ .stored = ty, .structure = if (symbolic == .optional)
            .{ .optional = (try p.internClone(symbolic.optional.payload.source)) orelse return null }
        else if (symbolic == .result)
            .{ .result = .{
                .ok = (try p.internClone(symbolic.result.ok.source)) orelse return null,
                .err = (try p.internClone(symbolic.result.err.source)) orelse return null,
            } }
        else if (stored == .array) blk: {
            const array = stored.array;
            if (array.count == 0) break :blk .{ .fields = &.{} };
            const item: F.ValueTypeId = .{ .source = decl.?.fields[0].type };
            break :blk .{ .array = .{ .count = array.count, .stride = array.item.size, .item = item, .op = (try p.internClone(item.source)) orelse return null } };
        } else if (decl.?.variants) |variants| blk: {
            const arms = try p.a.alloc([]const Clone.Member, variants.len);
            for (variants, arms) |variant, *arm| arm.* = (try p.cloneFields(variant.fields)) orelse return null;
            break :blk .{ .variants = arms };
        } else .{ .fields = (try p.cloneFields(decl.?.fields)) orelse return null } };
    }

    fn cloneList(p: *Plan, ty: F.ValueTypeId, l: V.List) Error!?Clone.Body {
        const item = V.layout(p.module.typeDecls(), l.item) orelse return null;
        const header: Clone.Body.Header = .{ .items = l.items.offset, .count = l.count.offset, .capacity = V.field(p.module.typeDecls(), ty, V.namedField(p.module.typeDecls(), ty, "capacity") orelse return null).offset, .gap = l.gap.offset };
        return .{ .stored = ty, .structure = .{ .list = .{ .header = header, .stride = item.bytes().size, .item = l.item, .op = (try p.internClone(l.item.source)) orelse return null, .std_frames = 2 } } };
    }

    fn cloneFields(p: *Plan, fields: []const C.TypeDecl.Field) Error!?[]const Clone.Member {
        const members = try p.a.alloc(Clone.Member, fields.len);
        var cursor: V.MemberCursor = .{};
        for (fields, members) |field, *member| {
            const ty: F.ValueTypeId = .{ .source = field.type };
            const stored = V.layout(p.module.typeDecls(), ty) orelse return null;
            member.* = .{ .field = cursor.next(p.module.typeDecls(), field), .extent = stored.bytes(), .op = (try p.internClone(field.type)) orelse return null };
        }
        return members;
    }

    // A generated clone follows the active sum arm or copied owner fields.
    // A written hook supplies its own dependencies through its checked body.
    fn discoverClone(p: *Plan, ty: C.Type) Error!void {
        const types = p.module.typeDecls();
        if (ty == .string or !(F.ValueTypeId{ .source = ty }).needsDrop(types)) return;
        if ((try p.clones.getOrPut(p.a, ty)).found_existing) return;
        if (ty.isOptional()) return p.discoverClone(ty.item());
        if (ty.isUnion()) {
            try p.discoverClone(ty.unionValue());
            return p.discoverClone(ty.unionError());
        }
        const decl = declAt(types, ty.namedIndex() orelse unreachable).*;
        if (decl.clone) |hook| return p.request(hook);
        if (!decl.drops and !decl.handle) {
            if (decl.array == 0) return;
            if (decl.variants) |arms| {
                for (arms) |arm| for (arm.fields) |field| try p.discoverClone(field.type);
            } else for (decl.fields) |field| try p.discoverClone(field.type);
        } else {
            const entry = try std.fmt.allocPrint(p.a, "clone:{s}", .{decl.identity orelse decl.name});
            try p.unresolvedEdge(entry, null, try std.fmt.allocPrint(p.a, "clone of {s}: no checked hook", .{decl.name}));
        }
    }

    /// Enumerate the semantic cleanup when the emitting recipe cannot plan
    /// it. Only the typed ownership, active arms and declarations select children.
    fn discoverDrop(p: *Plan, ty: F.ValueTypeId) Error!void {
        const types = p.module.typeDecls();
        if (!ty.needsDrop(types) or (try p.discovered_drops.getOrPut(p.a, ty)).found_existing) return;
        const entry = try std.fmt.allocPrint(p.a, "drop:{s}:{s}", .{ @tagName(ty.mode), try p.typeKey(ty.source) });
        try p.discovery_recipes.put(p.a, entry, {});
        switch (ty.unpack(types)) {
            .optional => |inner| try p.discoverDrop(inner),
            .result => |r| {
                try p.discoverDrop(r.ok);
                try p.discoverDrop(r.err);
            },
            .item_run => |item| try p.discoverDrop(.{ .source = item }),
            .data => |data| {
                if (data.source == .string) return;
                const decl = declAt(types, data.source.namedIndex() orelse unreachable).*;
                if (decl.list != null and decl.slice == null) {
                    if (p.listItem(decl)) |item| return p.discoverDrop(.{ .source = item });
                    return p.unresolvedEdge(entry, null, "list cleanup has no declared item type");
                }
                if (decl.array == 0) return;
                // Maps and handle maps describe their storage as owning List
                // fields; the live-slot policy changes guards, not the element
                // cleanup targets. Other owners call the declared cleanup.
                if (decl.drops and decl.drop_storage != .table_entries and decl.drop_storage != .handle_slots) {
                    if (decl.drop) |hook| {
                        try p.request(hook);
                    } else try p.unresolvedEdge(entry, null, try std.fmt.allocPrint(p.a, "cleanup of {s}: no checked hook", .{decl.name}));
                }
                if (decl.variants) |arms| {
                    for (arms) |arm| for (arm.fields) |field| try p.discoverDrop(.{ .source = field.type });
                } else for (decl.fields) |field| try p.discoverDrop(.{ .source = field.type });
            },
            else => unreachable, // Non-owning values have no cleanup.
        }
    }

    pub fn requireDrop(p: *Plan, ty: F.ValueTypeId) Error!bool {
        const admitted = try p.cleanup.require(p.a, p.module.typeDecls(), ty, p);
        if (!admitted) try p.discoverDrop(ty);
        return admitted;
    }

    fn requirePartial(p: *Plan, key: Parts.Key, ty: F.ValueTypeId) Error!bool {
        if (p.partial.contains(key)) return true;
        const tracked = key.body.partPaths(key.root);
        const paths = if (key.body.replacementAt(key.site)) |r| blk: {
            const descendants = r.descendants.slice(key.body.template.replacement_parts);
            var depth: usize = 0;
            var at = r.target;
            while (key.body.place(at) == .projected) {
                const projection = key.body.place(at).projected;
                if (projection.step == .field or projection.step == .variant_field) depth += 1;
                at = projection.base.place;
            }
            const paths = try p.a.alloc(Parts.Path, descendants.len);
            for (paths, descendants) |*path, ordinal| path.* = .{ .steps = tracked[ordinal][depth..], .ordinal = ordinal };
            break :blk paths;
        } else blk: {
            const paths = try p.a.alloc(Parts.Path, tracked.len);
            for (paths, tracked, 0..) |*path, steps, i| path.* = .{ .steps = steps, .ordinal = @intCast(i) };
            break :blk paths;
        };
        if (paths.len == 0) return p.requireDrop(ty);
        const tree = try Parts.Tree.plan(p, ty, paths) orelse {
            // Each tracked part may still be live. The typed whole-value
            // recipe enumerates those children even when the split lacks layout.
            try p.discoverDrop(ty);
            return false;
        };
        try p.partial.put(p.a, key, tree);
        return true;
    }

    /// The name printed when a declaration's frame is visible.
    pub fn traceName(p: *const Plan, f: C.Function) ![:0]const u8 {
        const owner = f.owner orelse return try p.a.dupeSentinel(u8, f.name, 0);
        return try std.fmt.allocPrintSentinel(p.a, "{s}.{s}{s}", .{ owner, f.name, f.traceSuffix() }, 0);
    }

    /// A read of a constant is keyed by its folded items, which all its reads
    /// share. An empty run has no items to identify it and an arbitrary
    /// address, so every empty run of a type is one key (null): its storage
    /// depends on the type alone.
    pub const ConstantRead = struct {
        items: ?[*]const *C.Expr,
        type: F.ValueTypeId,

        fn of(ty: F.ValueTypeId, items: []const *C.Expr) ConstantRead {
            return .{ .items = if (items.len == 0) null else items.ptr, .type = ty };
        }
    };

    fn layOutConstant(p: *Plan, ty: F.ValueTypeId, items: []const *C.Expr, x: *const C.Expr) Error!?G.Static {
        const slot = try p.constants.getOrPut(p.a, .of(ty, items));
        if (!slot.found_existing) {
            const types = p.module.typeDecls();
            const stored = V.layout(types, ty);
            slot.value_ptr.* = if (stored) |l| try @import("constant.zig").object(p.a, types, if (l == .address) l.address else ty, x) else null;
            if (@import("graph_receipt.zig").active) |receipt| receipt.constant(ty, slot.value_ptr.*, types);
        }
        return slot.value_ptr.*;
    }

    /// The storage of a constant read the plan admitted, of folded `items`.
    pub fn constant(p: *const Plan, ty: F.ValueTypeId, items: []const *C.Expr) G.Static {
        return p.constants.get(.of(ty, items)).?.?;
    }

    pub fn binding(p: *const Plan, n: image.Name, copies: []const image.Name) bool {
        if (std.mem.eql(u8, n.scope, Opt.specialise_scope)) {
            for (copies) |name| if (std.mem.eql(u8, name.spelling, n.spelling)) return true;
            return false;
        }
        if (p.internal_names.contains(n)) return true;
        // The image lays out each read-only object a body names.
        if (std.mem.eql(u8, n.scope, @import("constant.zig").Pool.scope)) return true;
        if (std.mem.eql(u8, n.scope, ValueWalk.scope)) return p.walks(std.meta.stringToEnum(ValueWalk.Kind, n.spelling) orelse return false);
        const eq: image.NameContext = .{};
        if (p.testImage()) {
            if (eq.eql(tests_table_name, n)) return true;
            const prefix = "kova_native_test_";
            if (std.mem.eql(u8, n.scope, "runtime") and std.mem.startsWith(u8, n.spelling, prefix)) {
                const i = std.fmt.parseInt(usize, n.spelling[prefix.len..], 10) catch return false;
                var buf: [prefix.len + 20]u8 = undefined;
                return i < p.roots.len and std.mem.eql(u8, n.spelling, std.fmt.bufPrint(&buf, prefix ++ "{d}", .{i}) catch return false);
            }
        }
        if (p.trace and eq.eql(runtime("kova_inline_panic"), n)) return true;
        const hooks: []const [:0]const u8 = switch (p.sanitizer) {
            .none => &.{},
            .address => &.{ "kova_asan_read", "kova_asan_write", "kova_asan_frame_enter", "kova_asan_frame_leave", "kova_asan_lifetime" },
            .thread => &.{ "kova_tsan_read", "kova_tsan_write", "kova_tsan_enter", "kova_tsan_exit" },
        };
        for (hooks) |symbol| if (eq.eql(runtime(symbol), n)) return true;
        if (p.cleanupCount() != 0 and (eq.eql(Drop.runner_name, n) or eq.eql(Drop.push_name, n))) return true;
        const fixed = [_]image.Name{
            entry_name,                    runtime("kova_panic"),
            runtime("kova_index_fail"),    runtime("kova_native_slice_fail"),
            runtime("kova_endian_length"),
        };
        if (!p.library and eq.eql(@import("runtime.zig").seed, n)) return true;
        for (fixed) |name| if (eq.eql(name, n)) return true;
        const runtime_names = if (p.hosted()) &hosted_runtime_names else &written_runtime_names;
        if (std.sort.binarySearch(image.Name, runtime_names, n, bindingOrder) != null) return true;
        for (p.passes.items) |r| if (eq.eql(r.name, n)) return true;
        for (p.tasks.items) |task| for (task.names, std.enums.values(Task.Callback)) |name, role| {
            if (eq.eql(name, n) and task.hasCallback(role, p.module.typeDecls())) return true;
        };
        for (p.imports.items) |r| if (eq.eql(r.name, n)) return true;
        for (p.callbacks.items) |r| if (eq.eql(r.name, n)) return true;
        return false;
    }
};

// Verify the exact scope and spelling from the same binding table the
// emitter uses, without enumerating runtime operations for each new symbol.
const hosted_runtime_names = runtimeNames(true);
const written_runtime_names = runtimeNames(false);

fn runtimeNames(comptime hosted: bool) [std.enums.values(G.Runtime).len]image.Name {
    @setEvalBranchQuota(100_000);
    var names: [std.enums.values(G.Runtime).len]image.Name = undefined;
    for (std.enums.values(G.Runtime), &names) |op, *name| name.* = @import("runtime.zig").name(op, hosted);
    std.sort.heap(image.Name, &names, {}, struct {
        fn less(_: void, a: image.Name, b: image.Name) bool {
            return bindingOrder(a, b) == .lt;
        }
    }.less);
    return names;
}

fn bindingOrder(a: image.Name, b: image.Name) std.math.Order {
    const scope = std.mem.order(u8, a.scope, b.scope);
    return if (scope == .eq) std.mem.order(u8, a.spelling, b.spelling) else scope;
}

/// Entry shape uses only checked formal/result declarations, never argument values.
/// `transported`: an image whose small homes travel as lanes (`transport.zig`);
/// `code` then names physical lanes, which the optimiser sees.
fn shape(a: std.mem.Allocator, types: C.Decls, decl: C.Function, facts: *const F.Body, code: ?*[]const G.Value, transported: bool) !?G.Shape {
    const signature = facts.signature(decl.ret orelse .void);
    const producer = signature.result_role == .yielded;
    const result_layout = V.layout(types, signature.result) orelse return null;
    const shifted: usize = @intFromBool(result_layout.isHome() and !producer);
    var args: std.ArrayList(G.Ty) = .empty;
    var lanes: std.ArrayList(G.Value) = .empty;
    var homes: std.ArrayList(?G.Leaves) = .empty;
    if (signature.convention != .kova) return null;
    if (shifted != 0) {
        try args.append(a, .ptr);
        try homes.append(a, null);
    }
    for (0..signature.formals.len) |i| {
        const ty = facts.binding(facts.formal(@intCast(i))).type;
        if (code != null and (ty.mode == .callback or (ty.mode == .value and if (ty.source.namedIndex()) |type_index| declAt(types, type_index).func != null else false)))
            try lanes.append(a, @fromBackingInt(@intCast(args.items.len)));
        const before = args.items.len;
        if (!try appendFormal(a, types, &args, ty)) return null;
        for (before..args.items.len) |_| try homes.append(a, if (args.items.len == before + 1) Transport.leaves(types, ty) else null);
    }
    if (producer) {
        if (code != null) try lanes.append(a, @fromBackingInt(@intCast(args.items.len)));
        try args.appendSlice(a, &.{ .ptr, .ptr });
    }
    const result = result_layout.laneFor();
    var out: G.Shape = .{ .params = args.items, .result = if (producer) G.status else if (shifted == 0) result else null };
    if (transported and !producer) if (try transportOf(a, types, signature.result, shifted != 0, homes.items)) |t| {
        out.transport = t;
        for (lanes.items) |*lane| lane.* = @fromBackingInt(@intCast(t.physicalIndex(@backingInt(lane.*))));
    };
    if (code) |out_code| out_code.* = lanes.items;
    return out;
}

/// The plan of a prototype whose homes (`homes`, by logical parameter) may
/// travel as lanes, or null where none does.
fn transportOf(a: std.mem.Allocator, types: C.Decls, result: F.ValueTypeId, home: bool, homes: []?G.Leaves) !?*const G.Transport {
    const r = if (home) Transport.leaves(types, result) else null;
    var any = r != null;
    for (homes) |h| any = any or h != null;
    if (!any) return null;
    const t = try a.create(G.Transport);
    t.* = .{ .result = r, .params = homes };
    return t;
}

/// Whether a private entry of this declaration takes some home as lanes.
fn transports(p: *const Plan, decl: C.Function) !bool {
    if (!p.optimise.transport) return false;
    const facts = decl.body.facts orelse return false;
    if (decl.dispatch_signature != null or decl.iterator) return false;
    const s = (try shape(p.a, p.module.typeDecls(), decl, facts, null, true)) orelse return false;
    return s.transport != null;
}

pub fn formalType(f: C.Function, ordinal: u32) ?F.ValueTypeId {
    if (f.dispatch_signature) |sig| return sig.formals[ordinal];
    const body = f.body.facts orelse return null;
    return body.binding(body.formal(ordinal)).type;
}

fn appendFormal(a: std.mem.Allocator, types: V.Types, args: *std.ArrayList(G.Ty), ty: F.ValueTypeId) !bool {
    const l = V.layout(types, ty) orelse return false;
    if (l == .callback) {
        try args.appendSlice(a, &.{ .ptr, .ptr });
    } else try args.append(a, l.laneFor() orelse return false);
    return true;
}

fn dispatchShape(a: std.mem.Allocator, types: V.Types, sig: C.Function.DispatchSignature) !?G.Shape {
    const result = V.layout(types, sig.result) orelse return null;
    var args: std.ArrayList(G.Ty) = .empty;
    if (result.isHome()) try args.append(a, .ptr);
    for (sig.formals) |ty| if (!try appendFormal(a, types, &args, ty)) return null;
    return .{ .params = args.items, .result = if (result.isHome()) null else result.laneFor() };
}

/// The table word of the text display entry, when the dispatch entry has the
/// display entry's lanes: the receiver pair and the writable String.
fn formatDispatch(a: std.mem.Allocator, types: V.Types, sig: C.Function.DispatchSignature) !?usize {
    if (sig.formals.len != 2 or sig.result.source != .void or !Text.isOutput(sig.formals[1])) return null;
    const proto = (try dispatchShape(a, types, sig)) orelse return null;
    if (proto.result != null or proto.params.len != 2 or proto.params[0] != .ptr or proto.params[1] != .ptr) return null;
    return Display.tableWord(interfaceOf(types, sig.formals[0]).?, false);
}

fn interfaceOf(types: V.Types, ty: F.ValueTypeId) ?C.TypeDecl.Interface {
    return declAt(types, ty.source.namedIndex() orelse return null).interface;
}

fn dispatchSlot(types: V.Types, sig: C.Function.DispatchSignature, func: u32) ?usize {
    const iface = interfaceOf(types, sig.formals[0]) orelse return null;
    return std.mem.indexOfScalar(u32, iface.slots, func);
}

pub fn witnessBase(types: V.Types, from: F.ValueTypeId, to: F.ValueTypeId) ?usize {
    const iface = interfaceOf(types, from) orelse return null;
    const at = std.mem.indexOfScalar(u32, iface.ancestors, to.source.namedIndex() orelse return null) orelse return null;
    return iface.slots.len + at;
}

fn readerShape(types: V.Types, facts: *const F.Body, ret: F.ValueTypeId) bool {
    if (facts.signature(ret.source).formals.len != 3) return false;
    const buf = facts.binding(facts.formal(1)).type;
    const input = D.layout(types, buf) orelse return false;
    const out = F.layout(types, ret);
    if (buf.mode != .write_view or input.backing != .descriptor or input.item.source != .u8 or out != .result) return false;
    const ok = F.layout(types, out.result.ok);
    return ok == .optional and ok.optional.niche == .none and ok.optional.payload.source == buf.source and
        F.layout(types, ok.optional.payload) == .slice;
}

fn rootIo(types: C.Decls, ty: F.ValueTypeId) bool {
    const decl = declAt(types, ty.source.namedIndex() orelse return false).*;
    return std.mem.eql(u8, decl.name, "std::Io") and decl.fields.len == 2 and V.layout(types, ty) != null;
}

fn mainInputs(p: *Plan, main: C.Function) !void {
    if (main.body.facts) |facts| {
        for (0..facts.template.signature.formals.len) |i| {
            const ty = facts.binding(facts.formal(@intCast(i))).type;
            if (i == 0 and F.layout(p.module.typeDecls(), ty) == .slice and
                p.module.typeAt(ty.source.namedIndex().?).slice == .string)
            {
                p.root_args = ty;
            } else if (i == @as(usize, @intFromBool(p.root_args != null)) and rootIo(p.module.typeDecls(), ty)) {
                p.root_io = ty;
            } else try p.gap(main.name, null, "startup parameter");
        }
    }
}

/// What std's prebuilt development fragments are optimised with: a plain
/// development build's configuration (`route.zig`), so a body taken from the
/// pack is the bytes the program would compile.
pub const pack_optimise = Opt.Config.development(true).image(false, false);

/// A library of private definitions: no startup, test or export adapters.
pub fn standard(a: std.mem.Allocator, module: C.Module, inputs: Inputs, convention: abi.Convention, roots: *const C.StdRoots, hosted: bool) !Plan {
    var p: Plan = .{ .a = a, .inputs = inputs, .module = module, .convention = convention, .roots = &.{}, .system_link = false, .checked_heap = false, .trace = true, .building_pack = true, .hosted_program = hosted, .optimise = pack_optimise };
    for (module.localFunctions(), module.firstLocal()..) |f, i| if (f.reached and !f.generic and !f.dispatch) try p.request(@intCast(i));
    for (0..module.tables.len) |i| try Scan.witnessTable(&p, @intCast(i));
    for (roots.recipes.items) |r| switch (r.op) {
        .drop => _ = try p.requireDrop(r.ty),
        .clone => _ = try p.requireClone(r.ty.source),
        .equal, .hash => _ = try p.requireKey(if (r.op == .equal) .equal else .hash, r.ty.source),
        .literal, .text => _ = try p.requireDisplay(.{ .ty = r.ty, .literal = r.op == .literal }),
    };
    try discover(&p);
    try checkCEntries(&p);
    return p;
}

pub const ProgramAdmission = enum { allowed, unsupported_image };

pub fn scan(a: std.mem.Allocator, module: C.Module, inputs: Inputs, convention: abi.Convention, roots: []const u32, admission: ProgramAdmission, system_link: bool, checked_heap: bool, sanitizer: G.Sanitizer, optimise: Opt.Config) !Plan {
    var p: Plan = .{ .a = a, .inputs = inputs, .module = module, .convention = convention, .roots = roots, .system_link = system_link, .checked_heap = checked_heap, .sanitizer = sanitizer, .optimise = optimise };
    if (admission != .allowed) try p.gap("image", null, "image entry or link form");
    if (roots.len != 1 or module.main != roots[0]) {
        if (admission == .allowed) try p.gap("image", null, "root entry");
        try p.unresolvedEdge("image", null, "missing main root");
        return p;
    }
    const main = module.functionAt(roots[0]).*;
    try mainInputs(&p, main);
    try p.request(roots[0]);
    if (system_link) for (module.localFunctions(), module.firstLocal()..) |f, i| {
        if (!f.in_std and f.reached and f.exported != null and f.exported.?.header)
            try addExport(&p, @intCast(i));
    };
    if (main.ret) |ret| if (ret != .u8) {
        if (ret.isUnion() and (ret.unionValue() == .void or ret.unionValue() == .u8)) {
            const err: F.ValueTypeId = .{ .source = ret.unionError() };
            const displayed = try p.requireDisplay(.{ .ty = err, .literal = false }) != null;
            if (!displayed) try p.discoverFormat(err.source, false);
            p.root_error = displayed and try p.requireDrop(err);
        }
        if (!p.root_error) try p.gap(main.name, null, "startup error display");
    };
    try discover(&p);
    try checkCEntries(&p);
    return p;
}

pub const TestInput = union(enum) {
    none,
    real: F.ValueTypeId,
    simulated: @import("roots.zig").SimWorld,
};

/// Tests loaded in `kova`'s process (`allowed`), written as one executable that runs
/// elsewhere (`written`: a target this host doesn't load), or a gap (`target`: no code for it).
pub const TestAdmission = enum { allowed, written, target };

pub fn scanTests(a: std.mem.Allocator, module: C.Module, inputs: Inputs, convention: abi.Convention, admission: TestAdmission, system_link: bool, checked_heap: bool, sanitizer: G.Sanitizer, optimise: Opt.Config) !Plan {
    const roots = try a.alloc(u32, module.tests.len);
    const local = module.localFunctions();
    const functions = try a.alloc(C.Function, local.len + roots.len);
    @memcpy(functions[0..local.len], local);
    var input = module;
    input.functions.local = .fromOwnedSlice(functions);
    const test_input = try a.alloc(TestInput, roots.len);
    @memset(test_input, .none);
    var p: Plan = .{ .a = a, .inputs = inputs, .module = input, .convention = convention, .roots = roots, .system_link = system_link, .checked_heap = checked_heap, .tests = true, .test_input = test_input, .sanitizer = sanitizer, .optimise = optimise };
    switch (admission) {
        .allowed => {},
        .written => p.written_tests = !system_link,
        .target => try p.gap("tests", null, if (system_link) target_gap ++ "tests with C of their own" else target_gap ++ "tests"),
    }
    for (module.tests, roots, functions[local.len..], 0..) |t, *root, *f, i| {
        root.* = @intCast(module.functionCount() + i);
        f.* = .{ .identity = t.identity, .owner = null, .name = t.name, .file = t.file, .params = @intFromBool(t.io != .none), .ret = null, .loc = t.loc, .body = t.body, .c_call_mark = t.c_call_mark, .c_mark_site = t.c_mark_site };
        if (t.io != .none) {
            if (t.body.facts) |facts| {
                const ty = facts.binding(facts.formal(0)).type;
                switch (t.io) {
                    .none => unreachable,
                    .real => if (rootIo(module.typeDecls(), ty)) {
                        test_input[i] = .{ .real = ty };
                    },
                    .simulated => if (@import("roots.zig").SimWorld.plan(module.typeDecls(), ty)) |world| {
                        test_input[i] = .{ .simulated = world };
                    },
                }
            }
            if (test_input[i] == .none) try p.gap(t.name, null, switch (t.io) {
                .none => unreachable,
                .real => "real Io test entry layout",
                .simulated => "simulated test entry capability",
            });
        }
        try p.request(root.*);
    }
    // Linked C can call an export before any test adapter runs.
    if (system_link) for (module.localFunctions(), module.firstLocal()..) |f, i| {
        if (!f.in_std and f.reached and f.exported != null and f.exported.?.header)
            try addExport(&p, @intCast(i));
    };
    try discover(&p);
    try checkCEntries(&p);
    return p;
}

/// The name of test `ordinal`'s hosted root: its body's, in a scope of its own. Not its
/// ordinal, which every test added before it would change, with the bytes its process is sent
/// and so its cached pass (`driver/test_cache.zig`).
pub fn testName(p: *const Plan, ordinal: usize) image.Name {
    return .init("core test", p.linkSpelling(p.roots[ordinal]));
}

pub fn scanLibrary(a: std.mem.Allocator, module: C.Module, inputs: Inputs, convention: abi.Convention, admitted_link: bool, checked_heap: bool, sanitizer: G.Sanitizer, optimise: Opt.Config) !Plan {
    var roots: std.ArrayList(u32) = .empty;
    for (module.localFunctions(), module.firstLocal()..) |f, i| if (f.reached and f.exported != null and f.exported.?.header) {
        try roots.append(a, @intCast(i));
    };
    var p: Plan = .{ .a = a, .inputs = inputs, .module = module, .convention = convention, .roots = roots.items, .system_link = true, .checked_heap = checked_heap, .library = true, .sanitizer = sanitizer, .optimise = optimise };
    if (!admitted_link or roots.items.len == 0) try p.gap("image", null, "library target");
    for (roots.items) |root| try addExport(&p, root);
    try discover(&p);
    try checkCEntries(&p);
    return p;
}

fn addExport(p: *Plan, root: u32) !void {
    try p.request(root);
    try p.exports.append(p.a, .{ .function = root, .name = .init("C", try p.a.dupeSentinel(u8, p.module.functionAt(root).name, 0)) });
}

fn checkCEntries(p: *Plan) !void {
    const module = p.module;
    for (p.exports.items) |*exported| {
        const observation = try p.watch(.{ .function = exported.function }, "export");
        defer if (observation) |watcher| watcher.end();
        const f = module.functionAt(exported.function).*;
        const entry = p.entries.items[@backingInt(p.index.get(exported.function).?)];
        const private = entry.shape orelse continue;
        const r = if (f.in_std) null else try Inbound.recipe(p.a, module.typeDecls(), p.convention, f, private, entry.result_home);
        const c_shape = if (r) |x| try Foreign.exportShape(p.a, module.typeDecls(), p.convention, f, private, entry.result_home, x.operands) else null;
        if (c_shape) |s| exported.entry = .{ .shape = s, .recipe = r.? } else try p.cGap(.{ .entry = f.name, .occurrence = null, .reason = "C export signature" }, try functionTypes(p.a, f));
    }
    for (p.callbacks.items) |*callback| {
        const kova = switch (callback.target) {
            .kova => |*kova| kova,
            .forward => continue,
        };
        const observation = try p.watch(.{ .function = kova.function }, "callback");
        defer if (observation) |watcher| watcher.end();
        const f = module.functionAt(kova.function).*;
        const entry = p.entries.items[@backingInt(p.index.get(kova.function).?)];
        const private = entry.shape orelse continue;
        // C's prototype keeps its own integer signedness; a record result is
        // classified from the function's own result type, as is the prototype's.
        const r = try Inbound.recipe(p.a, module.typeDecls(), p.convention, f, private, entry.result_home);
        kova.recipe = if (r) |x| try Inbound.adopt(x, p.a, callback.proto) else null;
        const record = callback.proto.recordResult();
        const result_ok = if (entry.result_home)
            record != null and Foreign.sameRecord(record, try Foreign.recordValue(p.a, module.typeDecls(), p.convention, f.ret.?))
        else if (callback.proto.result) |c|
            record == null and private.result != null and Inbound.sameWidth(c, private.result.?) != null
        else
            private.result == null;
        if (kova.recipe == null or !result_ok or callback.proto.variadic) try p.cGap(.{ .entry = f.name, .occurrence = null, .reason = "C callback signature" }, try functionTypes(p.a, f));
    }
}

/// The Kova types holding a C prototype's records: `params` in declared
/// order, null where an operand is not one; `result`, the call's.
pub const Typed = struct { result: ?C.Type = null, params: []const ?C.Type = &.{} };

/// A call's checked operand types, a counted operand being two C operands.
pub fn callTypes(a: std.mem.Allocator, body: *const F.Body, id: F.OccId, args: []const C.CArg) !Typed {
    var params: std.ArrayList(?C.Type) = .empty;
    for (args, 0..) |arg, i| {
        if (arg == .counted) {
            try params.appendSlice(a, &.{ null, null });
            continue;
        }
        const row = body.boundaryAt(id, @intCast(i));
        try params.append(a, if (row == null or row.?.input == .root) null else if (body.value(row.?.input)) |v| v.type.source else null);
    }
    return .{ .result = body.value(id).?.type.source, .params = params.items };
}

fn signatureTypes(a: std.mem.Allocator, sig: *const C.ExportFn) !Typed {
    return .{ .result = sig.ret, .params = try Foreign.signatureTypes(a, sig) };
}

/// A Kova function's result and parameter types, as C passes them to its entry.
fn functionTypes(a: std.mem.Allocator, f: C.Function) !Typed {
    const params = try a.alloc(?C.Type, f.params);
    for (params, f.body.locals[0..f.params]) |*t, local| t.* = local.type;
    return .{ .result = f.ret, .params = params };
}

/// The prototype of a call through a C function pointer: a header's
/// pointer type, its records typed by the call, or an `export fn` type.
pub fn pointerPrototype(a: std.mem.Allocator, p: *const Plan, body: *const F.Body, id: F.OccId, call: @FieldType(C.Expr.Kind, "c_pointer_call")) !?G.Shape {
    return switch (call.target) {
        .side => |symbol| if (p.pointer_prototypes.?.get(symbol)) |proto| blk: {
            const typed = try callTypes(a, body, id, call.args);
            break :blk try Foreign.prototype(a, p.module.typeDecls(), p.convention, proto, typed.result, typed.params);
        } else null,
        .export_fn => |sig| try Foreign.exportType(a, p.module.typeDecls(), p.convention, sig),
    };
}

/// The types holding the records of a call through a C function pointer, as `pointerPrototype` reads them.
fn pointerTypes(a: std.mem.Allocator, body: *const F.Body, id: F.OccId, call: @FieldType(C.Expr.Kind, "c_pointer_call")) !Typed {
    return switch (call.target) {
        .side => try callTypes(a, body, id, call.args),
        .export_fn => |sig| try signatureTypes(a, sig),
    };
}

fn discover(p: *Plan) !void {
    const a = p.a;
    const module = p.module;
    var i: usize = 0;
    defer p.scanning = null;
    while (i < p.entries.items.len) : (i += 1) {
        p.scanning = @intCast(i);
        const f = module.functionAt(p.entries.items[i].function).*;
        const observation = if (f.pack_flags == null) try p.watch(.{ .function = p.entries.items[i].function }, "plan") else null;
        defer if (observation) |watcher| watcher.end();
        if (f.pack_flags) |flags| {
            if (flags.seed) p.pack_seed = true;
            if (flags.own_file) {
                p.own_file = true;
                if (p.tests) p.written_tests = true;
            }
        }
        const before = p.gaps.items.len;
        const host_recipe = if (f.runtime == .os) host_os.lookup(f.name) else null;
        if (leafRecipe(module.typeDecls(), f)) |recipe| {
            const entry = &p.entries.items[i];
            if (f.body.facts) |facts| {
                entry.shape = try shape(a, module.typeDecls(), f, facts, null, false);
                entry.result = facts.signature(f.ret orelse .void).result;
                if (V.layout(module.typeDecls(), entry.result)) |l| entry.result_home = l.isHome();
            }
            if (entry.shape != null) entry.intrinsic = recipe else try p.gap(f.name, null, "intrinsic signature");
        } else if (host_recipe) |recipe| {
            const binding = host_os.binding(recipe).?;
            const facts = f.body.facts.?;
            const ret = facts.signature(f.ret orelse .void).result;
            const private = try shape(a, module.typeDecls(), f, facts, null, false);
            if (binding.written_test) p.own_file = true;
            if (binding.written_test and p.tests and !p.system_link) p.written_tests = true;
            if (private != null and Foreign.sameLanes(private.?, binding.private())) {
                p.entries.items[i].os = recipe;
                p.entries.items[i].result = ret;
                p.entries.items[i].result_home = V.layout(module.typeDecls(), ret).?.isHome();
                p.entries.items[i].shape = private;
            } else try p.gap(f.name, null, "OS binding signature");
        } else if (osRecipe(f)) |recipe| {
            p.entries.items[i].os = recipe;
            p.entries.items[i].result = .{ .source = f.ret orelse .void };
            if (recipe == .append_hex_byte and (!f.body.locals[0].by_ref or f.body.locals[0].read_only or
                f.body.locals[0].type != .string)) try p.gap(f.name, null, "hex byte entry signature");
            p.entries.items[i].shape = if (channel.binding(recipe)) |primitive| primitive.private() else switch (recipe) {
                .append_hex_byte => .{ .params = &.{ .ptr, G.status }, .result = null },
                .find_byte => .{ .params = &.{ .ptr, G.status }, .result = G.word },
                .find, .find_last => .{ .params = &.{ .ptr, .ptr }, .result = G.word },
                .regex_skip, .regex_skip_back => .{ .params = &.{ .ptr, comptime V.scalar(.u32).?, G.word, .ptr }, .result = G.word },
                .hash_seed => .{ .params = &.{}, .result = G.word },
                .hash_bytes => .{ .params = &.{.ptr}, .result = G.word },
                .next_id => .{ .params = &.{}, .result = V.scalar(.u32).? },
                .stopped => .{ .params = &.{.ptr}, .result = G.status },
                .until => .{ .params = &.{ .ptr, .ptr, .ptr }, .result = .ptr },
                .stop_new, .mutex_new, .rwmutex_new => .{ .params = &.{}, .result = .ptr },
                .stop_on, .stop_after => .{ .params = &.{ .ptr, G.word }, .result = .ptr },
                .stop_requested => .{ .params = &.{.ptr}, .result = .bool_ },
                .mutex_free, .rwmutex_free, .stop_request, .stop_drop, .stop_hold, .sim_turn, .task_thread, .task_pool => .{ .params = &.{.ptr}, .result = null },
                .cpu_parallelism => .{ .params = &.{.ptr}, .result = G.word },
                .sim_start => .{ .params = &.{ .ptr, .ptr }, .result = null },
                .os_real => .{ .params = &.{.ptr}, .result = .bool_ },
                .print_write => .{ .params = &.{ .ptr, .bool_, .ptr }, .result = G.status },
                .sim_write => .{ .params = &.{ .ptr, V.signed32, .ptr }, .result = G.status },
                else => unreachable,
            };
        } else if (checkedMath(f)) |op| {
            const entry = &p.entries.items[i];
            const ret = f.ret.?;
            const lane = V.scalar(ret.item()).?;
            entry.result = .{ .source = ret };
            entry.result_home = true;
            entry.shape = .{ .params = try a.dupe(G.Ty, &.{ .ptr, lane, lane }), .result = null };
            entry.checked_math = op;
        } else if (f.generic) {
            try p.gap(f.name, null, "entry recipe");
            try p.unresolvedEdge(f.identity orelse f.name, null, "entry request has no concrete specialization");
        } else if (f.runtime != null) {
            // These are leaf intrinsics or external runtime bindings. Their
            // inputs are supplied by checked operands; they name no Kova body.
            try p.gap(f.name, null, "entry recipe");
        } else if (f.dispatch) {
            const entry = &p.entries.items[i];
            if (f.dispatch_signature) |sig| if (dispatchSlot(module.typeDecls(), sig, entry.function)) |slot| {
                // Text/literal rendering has its own generated recipes. A
                // checked null slot is not a callable address.
                if (!std.mem.eql(u8, f.name, "format")) {
                    entry.dispatch_slot = slot;
                    entry.shape = try dispatchShape(a, module.typeDecls(), sig);
                    entry.result = sig.result;
                    entry.result_home = if (V.layout(module.typeDecls(), sig.result)) |l| l.isHome() else false;
                } else if (try formatDispatch(a, module.typeDecls(), sig)) |word| {
                    // `x.format(mut out)` calls the table's text display entry.
                    entry.display_word = word;
                    entry.shape = Display.shape;
                }
            };
            if (entry.shape == null) try p.gap(f.name, null, "entry recipe");
            try p.discoveryRecipe("dispatch:{s}", .{f.identity orelse f.name});
        } else if (C.HeapCheck.of(f.in_std, f.file, f.name)) |kind| {
            const entry = &p.entries.items[i];
            if (f.body.facts) |facts| if (f.params == 1 and f.ret == null) {
                const input = facts.binding(facts.formal(0)).type;
                entry.heap_check = @import("heap_check.zig").Recipe.from(module.typeDecls(), kind, input);
                if (entry.heap_check != null) entry.shape = try shape(a, module.typeDecls(), f, facts, null, false);
            };
            if (entry.shape == null) try p.gap(f.name, null, "heap NaN check signature");
        } else if (f.in_std and f.body.stmts.len == 1 and f.body.stmts[0] == .panic and
            std.mem.eql(u8, f.body.stmts[0].panic.reason, "the compiler writes this body"))
        {
            // A std placeholder: its body is the compiler's, which needs a checked
            // intrinsic recipe. Never run the placeholder.
            try p.gap(f.name, null, "compiler-supplied std body");
            if (f.endianIntrinsic() == null)
                try p.unresolvedEdge(f.identity orelse f.name, null, "compiler-supplied entry has no declared intrinsic recipe");
        } else if (f.body.facts) |facts| {
            const code = if (p.optimise.passes.contains(.specialise)) &p.entries.items[i].code_params else null;
            p.entries.items[i].shape = try shape(a, module.typeDecls(), f, facts, code, p.optimise.transport and !f.iterator);
            const ret = facts.signature(f.ret orelse .void).result;
            if (f.iterator) {
                p.entries.items[i].yielded = ret;
            } else {
                p.entries.items[i].result = ret;
                p.entries.items[i].result_home = if (V.layout(module.typeDecls(), ret)) |l| l.isHome() else false;
            }
            if (p.entries.items[i].shape == null) try p.gap(f.name, null, "entry signature");
            if (f.reader_read != null and !readerShape(module.typeDecls(), facts, ret)) try p.gap(f.name, null, "Reader.read signature");
            const summary = if (p.inputs.summaries) |summaries| summaries.getPtr(facts.key.root) else null;
            if (f.pack_flags != null) {
                // The pack linker follows the implementation's fixup names.
            } else if (summary) |s| {
                // Keep every request, even one already made by another body.
                // The planner still owns order, deduplication and discovery
                // inside the recipes themselves.
                p.entries.items[i].summary = s;
                for (s.drops) |ty| if (!try p.requireDrop(ty)) try p.gap(f.name, .root, "cleanup target layout");
                var next: usize = 0;
                for (s.recipes) |recipe| {
                    for (s.calls[next..recipe.calls_before]) |callee| try p.requestCall(callee);
                    next = recipe.calls_before;
                    switch (recipe.operation) {
                        .equal => if (try p.requireKey(.equal, recipe.ty) == null) try p.gap(f.name, .root, "equality operand type"),
                        .clone => if (try p.requireClone(recipe.ty) == null) try p.gap(f.name, .root, "owned clone"),
                    }
                }
                for (s.calls[next..]) |callee| try p.requestCall(callee);
            } else {
                var check: Scan = .{ .plan = p, .function = p.entries.items[i].function, .name = f.name, .cursor = .init(facts), .anons = f.body.anons, .result = ret };
                try check.body(f.body);
            }
        } else {
            try p.gap(f.name, null, "body facts absent");
            try p.unresolvedEdge(f.identity orelse f.name, null, "body facts absent");
        }
        p.entries.items[i].covered = before == p.gaps.items.len;
        p.covered += @intFromBool(p.entries.items[i].covered);
    }
    try p.addVisits(&p.key_book, p.key_recipes.items);
    try p.addVisits(&p.clone_book, p.clone_recipes.items);
    try p.addVisits(&p.display_book, p.display_entries.items);
}

/// A fragment miss still owes the normal coverage checks. Rebuild text
/// sites in the translation's private view. Calls and recipes have already
/// been planned; validation only reads their shared indexes.
pub fn validate(view: *Plan, entry: Entry, body: C.Body) !?Gap {
    const entries = view.entries.items.len;
    const cleanups = view.cleanupCount();
    const recipes = view.key_recipes.items.len;
    view.gaps = .empty;
    view.text_sites = .empty;
    view.loop_text = .empty;
    var check: Scan = .{ .plan = view, .validation_only = true, .function = entry.function, .name = view.module.functionAt(entry.function).name, .cursor = .init(body.facts.?), .anons = &.{}, .result = entry.result };
    try check.body(body);
    std.debug.assert(view.entries.items.len == entries and view.cleanupCount() == cleanups and view.key_recipes.items.len == recipes);
    return if (view.gaps.items.len == 0) null else view.gaps.items[0];
}

const lane_recipes = std.StaticStringMap(Intrinsic.Vector.Op).initComptime(.{
    .{ "abs", .lane_abs },     .{ "sqrt", .lane_sqrt },   .{ "floor", .lane_floor },                   .{ "ceil", .lane_ceil },
    .{ "round", .lane_round }, .{ "trunc", .lane_trunc }, .{ "copysign", .lane_copysign },             .{ "fma", .lane_fma },
    .{ "min", .lane_min },     .{ "max", .lane_max },     .{ "saturating_add", .lane_saturating_add }, .{ "saturating_sub", .lane_saturating_sub },
});

fn leafRecipe(types: V.Types, f: C.Function) ?Intrinsic.Recipe {
    if (f.generic) return null;
    if (f.runtime == .sum and f.params == 1) {
        const item = f.ret orelse return null;
        const slice = f.body.locals[0].type.namedIndex() orelse return null;
        if (declAt(types, slice).slice != item) return null;
        const rt: G.Runtime = switch (item) {
            .u8 => .slice_sum_u8,
            .u16 => .slice_sum_u16,
            .u32 => .slice_sum_u32,
            .u64 => .slice_sum_u64,
            .usize => .slice_sum_usize,
            .i8 => .slice_sum_i8,
            .i16 => .slice_sum_i16,
            .i32 => .slice_sum_i32,
            .i64 => .slice_sum_i64,
            .isize => .slice_sum_isize,
            .f32 => .slice_sum_f32,
            .f64 => .slice_sum_f64,
            else => return null,
        };
        return .{ .run = rt };
    }
    if (f.endianIntrinsic()) |e| return .{ .endian = .{
        .read = e.operation.reads(),
        .big = e.operation.big(),
        .lane = V.scalar(e.integer).?,
    } };
    if (f.runtime == .simd or f.runtime == .lanes) {
        const shape_ = if (f.runtime == .simd) C.Type.fromName(f.owner orelse return null) orelse return null else f.body.locals[0].type;
        if (!shape_.isLanes()) return null;
        const lane = shape_.lane();
        const op = if (f.runtime == .simd)
            std.meta.stringToEnum(Intrinsic.Vector.Op, f.name) orelse return null
        else
            (lane_recipes.get(f.name) orelse return null);
        return .{ .vector = .{ .op = op, .lanes = V.lanes(shape_).?, .name = @tagName(shape_), .lane_name = @tagName(lane) } };
    }
    if (f.runtime == .math) {
        const left = std.mem.eql(u8, f.name, "rotate_left");
        if (left or std.mem.eql(u8, f.name, "rotate_right")) {
            if (f.params != 2) return null;
            const lane = V.scalar(f.body.locals[0].type) orelse return null;
            return if (lane == .int) .{ .rotate = .{ .left = left, .lane = lane } } else null;
        }
        const op = std.meta.stringToEnum(Intrinsic.Math, f.name) orelse return null;
        if (f.params != op.arity()) return null;
        const lane = V.scalar(f.body.locals[0].type) orelse return null;
        if (lane.isFloat() or (op == .abs and lane == .int and lane.int.signed))
            return .{ .math = .{ .op = op, .lane = lane } };
    }
    if (f.runtime == .os) {
        const rt = std.meta.stringToEnum(G.Runtime, f.name) orelse return null;
        switch (rt) {
            .utf8_count, .utf8_first_invalid, .utf8_decode => return .{ .run = rt },
            else => {},
        }
    }
    return null;
}

fn checkedMath(f: C.Function) ?G.Arithmetic {
    if (f.runtime != .math or f.generic or f.params != 2) return null;
    const ret = f.ret orelse return null;
    if (!ret.isOptional() or !ret.item().isInt()) return null;
    return switch (std.meta.stringToEnum(C.Function.MathIntrinsic, f.name) orelse return null) {
        .checked_add => .add,
        .checked_sub => .sub,
        .checked_mul => .mul,
        .checked_div => .div,
        else => null,
    };
}

fn osRecipe(f: C.Function) ?G.Runtime {
    if (f.runtime != .os) return null;
    if (std.mem.eql(u8, f.name, "append_hex_byte") and f.ret == null and f.params == 2 and f.body.locals[1].type == .u8)
        return .append_hex_byte;
    if (channel.lookup(f.name)) |binding| return binding;
    if (std.mem.eql(u8, f.name, "until")) return .until;
    const recipes: []const struct { []const u8, G.Runtime } = &.{
        .{ "find_byte", .find_byte },             .{ "find", .find },             .{ "find_last", .find_last },
        .{ "hash_seed", .hash_seed },             .{ "stopped", .stopped },       .{ "real", .os_real },
        .{ "print_write", .print_write },         .{ "sim_write", .sim_write },   .{ "stop_new", .stop_new },
        .{ "stop_on", .stop_on },                 .{ "stop_after", .stop_after }, .{ "stop_requested", .stop_requested },
        .{ "stop_request", .stop_request },       .{ "stop_drop", .stop_drop },   .{ "next_id", .next_id },
        .{ "stop_hold", .stop_hold },             .{ "sim_turn", .sim_turn },     .{ "task_thread", .task_thread },
        .{ "task_pool", .task_pool },             .{ "sim_start", .sim_start },   .{ "parallelism", .cpu_parallelism },
        .{ "mutex_new", .mutex_new },             .{ "mutex_free", .mutex_free }, .{ "rwmutex_new", .rwmutex_new },
        .{ "rwmutex_free", .rwmutex_free },       .{ "hash_bytes", .hash_bytes }, .{ "regex_skip", .regex_skip },
        .{ "regex_skip_back", .regex_skip_back },
    };
    for (recipes) |recipe| if (std.mem.eql(u8, f.name, recipe[0])) return recipe[1];
    return null;
}

/// The storage a borrowed `.error` arm points into: the result local the
/// operand reads, or the operand's own pending owner home.
pub fn errorViewBase(facts: *const F.Body, operand: F.OccId) ?union(enum) { local: F.BindingId, owner } {
    if (facts.value(operand).?.place) |place| switch (facts.place(place)) {
        .binding, .selection => |b| return .{ .local = b },
        else => return null,
    };
    return if (facts.temporaryHome(operand) != null) .owner else null;
}

const ExprTag = std.meta.Tag(C.Expr.Kind);
const exprs = std.EnumSet(ExprTag).initMany(&.{ .int, .float, .neg, .bits_convert, .bool, .local, .not, .binary, .call, .array_lit, .borrowed_items, .dyn, .upcast, .list_index, .c_function, .c_call, .c_pointer_call, .c_zero, .string, .struct_lit, .field, .null, .wrap, .payload, .ref, .place_bound, .ptr_null, .ptr_read_string, .ptr_read_bytes, .ptr_copy_items, .as_void, .ptr_resize, .ptr_add, .ptr_drops, .ptr_try_fill_bytes, .clone, .moved, .taken, .taken_from, .convert, .interp, .anon, .func, .as_slice, .borrowed_slice, .ptr_of, .ptr_at, .ptr_read, .array_filled, .bit_not, .wrap_convert, .hash, .default, .variant, .error_of, .ok, .fail, .select, .@"try", .str_bytes, .own_items, .format, .list_str, .str_len, .str_slice, .list_slice, .array_slice, .bytes_str, .parse, .checked_convert });
/// Checked vector types select a lane-wise recipe, never a scalar key comparison.
pub fn vectorOperator(op: C.BinOp, ty: C.Type) ?Intrinsic.Operator {
    if (!ty.isLanes()) return null;
    if (!ty.isMask()) {
        const cmp: ?G.Comparison = switch (op) {
            .eq => .eq,
            .ne => .ne,
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            else => null,
        };
        if (cmp) |c| return .{ .compare = c };
    }
    const arithmetic: G.Arithmetic = if (ty.lane().isFloat()) switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        else => return null,
    } else switch (op) {
        .bit_and => .bit_and,
        .bit_or => .bit_or,
        .bit_xor => .bit_xor,
        else => if (ty.isMask()) return null else switch (op) {
            .add_wrap => .add,
            .sub_wrap => .sub,
            .mul_wrap => .mul,
            .shl => .shl,
            .shr => .shr,
            else => return null,
        },
    };
    return .{ .arithmetic = arithmetic };
}

fn binary(op: C.BinOp, ty: ?G.Ty) bool {
    if (ty != null and ty.?.isFloat()) return switch (op) {
        .add, .sub, .mul, .div, .rem, .eq, .ne, .lt, .le, .gt, .ge => true,
        else => false,
    };
    return switch (op) {
        .add, .sub, .mul, .add_wrap, .sub_wrap, .mul_wrap, .bit_and, .bit_or, .bit_xor, .div, .rem, .shl, .shr, .@"and", .@"or", .eq, .ne, .lt, .le, .gt, .ge => true,
        else => false,
    };
}

// A copy-view can transport the values of fields but not their storage
// identity. Do not admit an address of an inline field through that copy.
fn copiedFieldBacking(types: V.Types, facts: *const F.Body, field_place: F.PlaceId) bool {
    var place = field_place;
    var inline_field = false;
    while (true) switch (facts.place(place)) {
        .binding => |b| return inline_field and facts.ownerHome(b) == null and containsCopyView(types, facts.binding(b).type),
        .selection => |b| return inline_field and containsCopyView(types, facts.binding(b).type),
        .synthetic => |home| return inline_field and containsCopyView(types, facts.value(home.value).?.type),
        .projected => |p| {
            switch (p.step) {
                .field, .variant_field => inline_field = true,
                .payload, .error_arm => {},
                // A descriptor or raw pointer carries its original backing.
                else => return false,
            }
            switch (p.base) {
                .place => |parent| place = parent,
                .operand => |id| return inline_field and containsCopyView(types, facts.value(id).?.type),
            }
        },
    };
}

fn containsCopyView(types: V.Types, ty: F.ValueTypeId) bool {
    return switch (F.layout(types, ty)) {
        .copy_view => true,
        .optional => |o| containsCopyView(types, o.payload),
        .result => |r| containsCopyView(types, r.ok) or containsCopyView(types, r.err),
        else => false,
    };
}

const Scan = struct {
    plan: *Plan,
    function: u32,
    name: []const u8,
    cursor: Cursor,
    result: F.ValueTypeId,
    // Replaying a summary has already requested every drop and direct call.
    // Validation must not grow a map shared with the frozen plan.
    validation_only: bool = false,
    output_input: ?F.OccId = null,
    anons: []const C.Anon = &.{},
    lexical_path: ?[]const u8 = null,
    lexical_entry: ?G.Closure = null,
    task_record: ?F.TaskRecord = null,
    task_publication: bool = false,
    group_error: bool = false,
    /// Scanning a group's `try` whose error has one of several types.
    mixed_errors: bool = false,
    groups: ?*const OpenGroup = null,
    /// The operand a call borrows with write-back, while it is scanned.
    write_back_operand: ?F.OccId = null,
    /// The owning array literal whose items are scanned: its translation
    /// installs each item into the array, which then has its own disposition.
    owning_items: ?F.OccId = null,
    text_loop: ?F.OccId = null,
    text_call: ?F.OccId = null,
    const Walk = @import("../checked.zig").walk.Walk(*Scan, false);
    const OpenGroup = struct { local: u32, errors: []const C.Type, outer: ?*const OpenGroup };

    /// What ends the name of something made for a site of the body scanned: the anonymous
    /// function's closure name, which starts with `c`, else the function's link spelling,
    /// which doesn't (`Plan.addClosure`). A site is numbered within that body alone.
    fn ownerSpelling(s: *const Scan) [:0]const u8 {
        const p = s.plan;
        return if (s.lexical_entry) |c| p.closures.items[@backingInt(c)].name.spelling else p.linkSpelling(s.function);
    }

    fn body(s: *Scan, b: C.Body) Error!void {
        const facts = s.cursor.body;
        const w: Walk = .{ .hooks = s };
        for (facts.template.run_effects) |effect| if (effect.effect == .take_prefix and facts.occurrence(effect.point.site) != null) {
            const ty = facts.binding(effect.run).type;
            const run = D.layout(s.plan.module.typeDecls(), ty);
            const index = facts.binding(effect.effect.take_prefix.index).type;
            if (run == null or run.?.stride == null or ty.mode != .item_run or index.source != .usize)
                try s.gap(effect.point.site, "item-run prefix layout");
        };
        for (facts.template.actions) |action| {
            if (!V.cleanupAction(facts, action)) {
                try s.gap(.root, try std.fmt.allocPrint(s.plan.a, "cleanup action {s} on {s}", .{ @tagName(action.kind), @tagName(action.target) }));
                continue;
            }
            if (s.validation_only) continue;
            if (action.kind == .drop_remainder) {
                if (!try s.plan.requireDrop(V.remainderType(facts, action).?)) {
                    try s.gap(.root, "owned item-run remainder layout");
                }
            }
            if (action.kind == .drop) {
                const ty: F.ValueTypeId = switch (action.target) {
                    .binding => |binding| (facts.ownerHome(binding) orelse {
                        try s.gap(.root, "drop of a binding without an owner home");
                        continue;
                    }).type,
                    .temporary => |site| facts.value(site).?.type,
                    .part => continue, // Qualified with the enclosing replacement below.
                    .storage => |place| .{ .source = facts.placeType(place, s.plan.module.typeDecls()).? },
                    .projection => |place| .{ .source = facts.placeType(place, s.plan.module.typeDecls()) orelse {
                        try s.gap(.root, "cleanup projection type");
                        continue;
                    } },
                };
                const root = switch (action.target) {
                    .binding, .temporary => facts.targetPlace(action.target),
                    else => null,
                };
                const covered = if (root) |id|
                    try s.plan.requirePartial(.{ .body = facts, .root = id }, ty)
                else
                    try s.plan.requireDrop(ty);
                if (!covered) {
                    try s.gap(.root, "cleanup target layout");
                }
            }
        }
        for (facts.template.replacements) |r| {
            if (facts.occurrence(r.site) == null) continue;
            const source = facts.placeType(r.target, s.plan.module.typeDecls()) orelse {
                try s.gap(r.site, "replacement target type");
                continue;
            };
            if (!try s.plan.requirePartial(.{ .body = facts, .root = r.root, .site = r.site }, .{ .source = source })) {
                try s.gap(r.site, "partial replacement layout");
            }
        }
        for (0..facts.template.binding_count) |n| {
            const id: F.OccId = @fromBackingInt(@intCast(n + 1));
            try s.checkValue(id, facts.value(id));
        }
        for (s.anons) |anon| for (anon.captures) |_| {
            const capture = s.cursor.take(.expression);
            s.cursor.finish(capture);
        };
        for (b.stmts) |st| try w.of(st);
    }

    fn gap(s: *Scan, id: F.OccId, reason: []const u8) Error!void {
        try s.plan.gaps.append(s.plan.a, .{ .entry = s.name, .occurrence = id, .reason = reason, .function = s.function });
    }

    /// `gap` at a C call or function address `at`, whose records are `typed`'s (`Plan.cGap`);
    /// `passed`, the Kova function the address is of.
    fn cGap(s: *Scan, id: F.OccId, at: ?*const C.Loc, reason: []const u8, typed: Typed, passed: ?u32) Error!void {
        try s.plan.cGap(.{ .entry = s.name, .occurrence = id, .reason = reason, .function = s.function, .at = if (at) |l| l.* else null, .passed = passed }, typed);
    }

    fn unresolved(s: *Scan, id: F.OccId, reason: []const u8) Error!void {
        const decl = s.plan.module.functionAt(s.function).*;
        try s.plan.unresolvedEdge(s.lexical_path orelse decl.identity orelse s.name, id, reason);
    }

    fn blockedEdge(s: *Scan, id: F.OccId, reason: []const u8) Error!void {
        try s.unresolved(id, reason);
        try s.gap(id, reason);
    }

    fn checkValue(s: *Scan, id: F.OccId, fact: ?F.Value) Error!void {
        const v = fact orelse return s.gap(id, "value fact absent");
        const types = s.plan.module.typeDecls();
        if (V.layout(types, v.type) == null) {
            const reason = switch (F.layout(types, v.type)) {
                .lane => |lane| if (lane == .vector) "value layout: vector" else "value layout: scalar",
                .object => |ty| blk: {
                    if (C.sizeOf(types, ty) > V.max_extent) break :blk value_limit;
                    const decl = declAt(types, ty.namedIndex().?).*;
                    break :blk if (decl.array != null) "value layout: array" else if (decl.variants != null)
                        "value layout: enum"
                    else
                        "value layout: record";
                },
                inline else => |_, tag| "value layout: " ++ @tagName(tag),
            };
            try s.gap(id, reason);
        }
    }

    fn checkBoundary(s: *Scan, id: F.OccId, fact: ?F.Boundary, role: @FieldType(F.Boundary, "role")) Error!void {
        const row = fact orelse return s.gap(id, "boundary fact absent");
        const task = s.task_record != null and s.task_record.?.call == id;
        if (!task) if (row.items) |items| switch (items) {
            .snapshot => {
                const types = s.plan.module.typeDecls();
                const input = s.cursor.body.value(row.input).?.type;
                const desc = V.list(types, input) orelse return s.gap(id, "snapshot run source");
                if (V.layout(types, desc.item) == null or desc.item.needsDrop(types)) return s.gap(id, "snapshot run item");
            },
            .list => |items_list| {
                const table = s.cursor.body;
                const owner = V.listBackingOwner(table, id, items_list) orelse return s.gap(id, "item-run List backing acquisition");
                const types = s.plan.module.typeDecls();
                const ty = table.value(owner).?.type;
                const desc = V.list(types, ty) orelse return s.gap(id, "item-run List backing layout");
                if (desc.gap.offset == desc.count.offset or V.layout(types, desc.item) == null)
                    return s.gap(id, "item-run List backing layout");
            },
            .array, .forward => {},
        };
        // A call borrows a place C put off its alignment through an aligned
        // copy it writes back (`Translate.callArgument`); no other consumer does.
        const write_back = row.write_back and (role != .argument or task or row.adjustment != .borrow or row.borrow_group != null);
        if (row.role != role or write_back or (!task and row.borrow_group != null) or
            (if (role == .argument) row.adjustment != .copy and row.adjustment != .take and row.adjustment != .borrow and row.adjustment != .adapt_callback else row.adjustment != .pass and !((role == .returned or role == .yielded) and (row.adjustment == .borrow or row.adjustment == .take)) and
                // A take into a binding or store installs the moved owner there.
                !((role == .store or role == .binding) and row.adjustment == .take)))
            try s.gap(id, try std.fmt.allocPrint(s.plan.a, "boundary adjustment {s} at {s}", .{ @tagName(row.adjustment), @tagName(row.role) }));
    }

    fn scanOutput(s: *Scan, id: F.OccId, role: @FieldType(F.Boundary, "role")) Error!void {
        const fact = s.cursor.body.boundaryAt(id, 0);
        try s.checkBoundary(id, fact, role);
        const row = fact orelse return;
        if (!V.backingOperandCovered(s.plan.module.typeDecls(), s.cursor.body, row, s.result))
            return s.gap(id, "output backing");
        s.output_input = row.input;
    }

    /// A fresh owner needs a transfer or a drop on normal completion, even
    /// when a computation merely reads it.
    fn ownerDisposition(s: *Scan, id: F.OccId) bool {
        const facts = s.cursor.body;
        const parent = facts.occurrence(id).?.parent;
        const types = s.plan.module.typeDecls();
        var boundaries = facts.boundaryPrefix(parent);
        while (boundaries.next()) |row| {
            if (row.input != id) continue;
            switch (row.role) {
                .binding, .store => switch (row.destination) {
                    .binding => |binding| if (row.select != .operand and facts.ownerHome(binding) != null) return true,
                    .place => if (row.adjustment == .take) return true,
                    else => {},
                },
                .argument, .returned, .yielded => if (row.adjustment == .take) return true,
                // An owning join takes the selected input, including the fallback of `??`.
                .join_input => if (facts.destinationType(row).needsDrop(types)) return true,
                .projection => {
                    const target = facts.value(parent).?.type;
                    const arm = switch (row.adjustment) {
                        .inject_optional => F.layout(types, target).optional.payload,
                        .inject_success => F.layout(types, target).result.ok,
                        .inject_error => F.layout(types, target).result.err,
                        else => continue,
                    };
                    if (arm.needsDrop(types)) return true;
                },
                else => {},
            }
        }
        // The field edge transfers into an owning aggregate. A component
        // of a view-only construction still needs its original disposition.
        if (facts.value(parent)) |target| {
            if (target.type.needsDrop(types)) for (facts.template.components) |edge| {
                if (edge.object == parent and edge.input == id) return true;
            };
        }
        if (s.owning_items == parent) return true;
        // The panic message itself is consumed by a fatal edge, not dropped.
        if (facts.cleanupAt(.{ .site = parent, .role = .fatal }) != null) return true;
        // A spawn's record takes it; its own outcomes dispose of it.
        if (s.task_record) |record| if (facts.capturesAt(record.site)) |list| {
            var captures = list;
            while (captures.next()) |capture| {
                if (capture.action == .take and capture.source == .operand and capture.source.operand == id) return true;
            }
        };
        if (facts.temporaryHome(id) == null) return false;
        // A pending-operand drop may exist only on failure. Require a drop
        // on a normal completion edge that this lowering emits.
        var site = parent;
        var own_statement = true;
        while (site != .root) {
            const occ = facts.occurrence(site).?;
            const innermost = occ.meta.role == .statement and own_statement;
            if (occ.meta.role == .statement) own_statement = false;
            // A panic's statement never completes: its fatal edge leaves
            // what its message made undropped.
            if (innermost and facts.cleanupAt(.{ .site = site, .role = .fatal }) != null) return true;
            const roles: []const F.Point.Role = switch (occ.meta.role) {
                // A counted loop's header holds its temporaries to the
                // loop's end; a temporary of its body ends with its pass.
                .statement => if (innermost) &.{ .expression_end, .returned, .yielded, .loop_exhausted } else &.{ .expression_end, .returned, .yielded },
                .call => &.{.call_return},
                .expression => &.{.expression_end},
                else => &.{},
            };
            for (roles) |role| {
                var actions = facts.actionsAt(.{ .site = site, .role = role }) orelse continue;
                while (actions.next(s.plan.module.typeDecls())) |row| {
                    const action = row[1];
                    if (action.kind == .drop and action.target == .temporary and action.target.temporary == id) return true;
                }
            }
            site = occ.parent;
        }
        return false;
    }

    fn requireOwnerDisposition(s: *Scan, id: F.OccId) Error!void {
        return s.checkOwnerDisposition(id, s.cursor.body.value(id));
    }

    fn checkOwnerDisposition(s: *Scan, id: F.OccId, fact: ?F.Value) Error!void {
        const facts = s.cursor.body;
        const info = fact orelse return s.gap(id, "value fact absent");
        // A projection reads an existing object, not a new one. If the
        // projection is rooted in a transient operand, qualify that operand.
        var place = info.place;
        while (place) |key| switch (facts.place(key)) {
            .binding, .selection => return,
            .synthetic => break,
            .projected => |p| switch (p.base) {
                .place => |base| place = base,
                .operand => |base| return s.requireOwnerDisposition(base),
            },
        };
        const types = s.plan.module.typeDecls();
        if (!info.type.needsDrop(types)) return;
        // An array without items owns nothing, whatever its item type.
        if (V.layout(types, info.type)) |l| if (l == .array and l.array.count == 0) return;
        if (!s.ownerDisposition(id)) try s.gap(id, "temporary owner disposition");
    }

    const Turn = struct { type: F.ValueTypeId, semantic_home: bool };

    /// An operator's operand as `V.atTurn` reads it: read through a place, an
    /// object in a home that outlasts the operator, as an owned temporary's is.
    fn operandAtTurn(s: *const Scan, operand: F.OccId) Turn {
        const types = s.plan.module.typeDecls();
        const ty = s.cursor.body.value(operand).?.type;
        const taken = V.typeAtTurn(types, ty);
        const object = !std.meta.eql(taken, ty) and switch (V.layout(types, taken).?) {
            .array, .object => true,
            else => false,
        };
        return .{ .type = taken, .semantic_home = s.cursor.body.temporaryHome(operand) != null or object };
    }

    /// `piece`: an interpolated piece, read as `Text.pieceAtTurn` says.
    fn formatRecipe(s: *Scan, id: F.OccId, operand: F.OccId, spec: Text.Style, dynamic_places: bool, piece: bool) Error!void {
        // Formatting reads its operand; an owned temporary still needs its planned drop.
        try s.requireOwnerDisposition(operand);
        const types = s.plan.module.typeDecls();
        const ty = s.cursor.body.value(operand).?.type;
        const taken = if (piece and Text.pieceAtTurn(types, ty, spec, dynamic_places)) V.typeAtTurn(types, ty) else ty;
        try s.formatType(id, taken, s.cursor.body.temporaryHome(operand) != null, spec, dynamic_places);
    }

    fn formatType(s: *Scan, id: F.OccId, ty: F.ValueTypeId, semantic_home: bool, spec: Text.Style, dynamic_places: bool) Error!void {
        const p = s.plan;
        const types = p.module.typeDecls();
        const recipe = Text.recipe(types, ty, spec, dynamic_places) orelse {
            try p.discoverFormat(ty.source, spec.literal);
            return s.gap(id, "format recipe");
        };
        switch (recipe) {
            .optional, .aggregate_literal => if (try p.requireDisplay(.{ .ty = ty, .literal = spec.literal }) == null) {
                try p.discoverFormat(ty.source, true);
                try s.gap(id, "literal format layout");
            },
            .custom => |function| {
                try p.request(function);
                const f = p.module.functionAt(function).*;
                const facts = f.body.facts orelse return s.blockedEdge(id, "format signature facts absent");
                const self = facts.binding(facts.formal(0)).type;
                const out = facts.binding(facts.formal(1)).type;
                if (!V.readArgumentCovered(types, self, ty, semantic_home) or !Text.isOutput(out))
                    try s.gap(id, "formatter ABI");
            },
            else => {},
        }
    }

    pub fn expression(s: *Scan, w: Walk, x: *const C.Expr) Error!void {
        const stack = @import("../host/fresh_stack.zig");
        if (stack.low()) return stack.call(expression, .{ s, w, x });
        const id = s.cursor.take(.expression);
        defer s.cursor.finish(id);
        const is_output = s.output_input == id;
        if (is_output) {
            s.output_input = null;
            if (s.cursor.body.boundaryAt(id, 0)) |row| switch (row.adjustment) {
                .inject_optional, .inject_success => s.output_input = row.input,
                else => {},
            };
        }
        // Recursive scans grow the plan, not the checked module that owns x.
        const payload: *const C.Expr.Kind = &x.kind;
        const tag: ExprTag = payload.*;
        switch (tag) {
            .ptr_of, .ptr_add, .ptr_at, .ptr_read, .ptr_read_string, .ptr_read_bytes, .ptr_copy_items, .ptr_try_fill_bytes => s.noteRawPointer(),
            else => {},
        }
        const fact = if (tag == .c_function) null else s.cursor.body.value(id);
        if (tag != .c_function) try s.checkValue(id, fact);
        if (((tag == .task_result or tag == .task_slot) and s.task_publication) or (tag == .group_error and s.group_error)) return;
        if (!exprs.contains(tag)) {
            try s.gap(id, @tagName(tag));
            // A missing lowering recipe does not hide the checked operands.
            // Follow declaration references that are not themselves child nodes.
            switch (tag) {
                else => {},
            }
            return w.parts(payload.*);
        }
        switch (tag) {
            .dyn => {
                if (payload.dyn.table >= s.plan.module.tables.len) return s.unresolved(id, "unresolved interface witness table");
                try witnessTable(s.plan, payload.dyn.table);
                const types = s.plan.module.typeDecls();
                const dest = fact.?.type;
                const operand: F.OccId = @fromBackingInt(s.cursor.next);
                const input = s.cursor.body.value(operand).?.type;
                const table = s.plan.module.tables[payload.dyn.table];
                if (F.layout(types, dest) != .interface or dest.source.namedIndex() != table.iface or input.source != table.impl)
                    try s.gap(id, "dyn witness type")
                else if (!W.backingCovered(types, input, payload.dyn.borrowed, s.cursor.body.temporaryHome(operand) != null, V.witnessPlace(types, s.cursor.body, operand) != null))
                    try s.gap(id, "dyn receiver backing");
                if (!payload.dyn.borrowed) try s.requireOwnerDisposition(operand);
                // A spawn's interface receiver held as a detached copy (a view
                // in a pass's cell or a copy made for the call) may be reused
                // by the next pass: the record keeps a copy of its own.
                if (s.task_record) |record| if (s.cursor.body.occurrence(id).?.parent == record.call and
                    V.layout(types, input) != null and V.layout(types, input).? != .address and
                    !input.needsDrop(types) and V.installs(types, input.withMode(.value), input))
                    try s.plan.task_detached.put(s.plan.a, .{ .function = s.function, .lexical = s.lexical_entry, .site = id }, {});
            },
            .upcast => {
                const types = s.plan.module.typeDecls();
                const dest = fact.?.type;
                const input = s.cursor.body.value(@fromBackingInt(s.cursor.next)).?.type;
                if (witnessBase(types, input, dest) == null or
                    !V.interfaceArgumentCovered(types, input.withMode(.read_view), input))
                    try s.gap(id, "upcast witness base");
            },
            .array_lit => if (x.constant_array) {
                if (try s.plan.layOutConstant(fact.?.type, payload.array_lit, x) == null) try s.gap(id, "constant array storage");
                // Translation lays out the folded items; it doesn't evaluate them.
                return;
            } else if (fact.?.type.needsDrop(s.plan.module.typeDecls())) {
                const outer = s.owning_items;
                s.owning_items = id;
                defer s.owning_items = outer;
                return w.parts(payload.*);
            },
            .struct_lit, .variant => {
                const types = s.plan.module.typeDecls();
                const value_type = fact.?.type;
                if (V.layout(types, value_type)) |l| if (l == .address) {
                    const decl = declAt(types, l.address.source.namedIndex().?).*;
                    const fields = if (tag == .variant) decl.variants.?[payload.variant.index].fields else decl.fields;
                    for (fields) |field| if (field.indirect) {
                        try s.gap(id, "borrowed literal with indirect field");
                        break;
                    };
                };
            },
            .func => {
                const function = payload.func.func;
                if (function >= s.plan.module.functionCount()) return s.unresolved(id, "unresolved function address target");
                try s.plan.request(function);
                const ty = fact.?.type;
                const key: NamedSite = .{ .function = function, .source = ty.source, .scoped = ty.mode == .callback };
                if (try s.plan.namedAddress(key) == null) try s.gap(id, "function address prototype or adaptation");
            },
            .anon => {
                try s.closure(id, payload.anon);
                return;
            },
            .c_function => {
                try s.callback(id, x.location(), payload.c_function);
                return;
            },
            .c_call => {
                const foreign_call = payload.c_call;
                try s.foreignCall(id, w, try s.imported(id, x.location(), foreign_call.name, try callTypes(s.plan.a, s.cursor.body, id, foreign_call.args)), foreign_call.args);
                return;
            },
            // The slice and the pointer as a C call takes them; the copy is `memmove`.
            .ptr_copy_items => {
                const copy = payload.ptr_copy_items;
                for (copy.args, 0..) |arg, i| if (arg == .items) {
                    const row = s.cursor.body.boundaryAt(id, @intCast(i)) orelse break;
                    const run = D.layout(s.plan.module.typeDecls(), s.cursor.body.value(row.input).?.type);
                    if (run == null or run.?.stride == null) try s.gap(id, "ptr::copy item layout");
                };
                try s.foreignCall(id, w, null, copy.args);
                return;
            },
            .c_pointer_call => {
                const foreign_call = payload.c_pointer_call;
                const p = s.plan;
                if (p.pointer_prototypes == null) {
                    p.pointer_prototypes = .empty;
                    for (p.module.c_headers) |header| for (header.pointer_calls) |foreign| {
                        try p.pointer_prototypes.?.put(p.a, foreign.symbol, foreign.type);
                    };
                }
                const entry = try pointerPrototype(p.a, p, s.cursor.body, id, foreign_call);
                const code: F.OccId = @fromBackingInt(s.cursor.next);
                const types = s.plan.module.typeDecls();
                const code_type = s.cursor.body.value(code).?.type;
                if (entry == null)
                    try s.cGap(id, x.location(), "c_pointer_call", try pointerTypes(p.a, s.cursor.body, id, foreign_call), null)
                else if (V.cPointer(types, code_type) != .lane)
                    try s.gap(id, "c_pointer_call");
                try w.of(foreign_call.through);
                try s.foreignCall(id, w, entry, foreign_call.args);
                return;
            },
            .ptr_read_string, .ptr_read_bytes, .as_void => {
                const types = s.plan.module.typeDecls();
                const operand: F.OccId = @fromBackingInt(s.cursor.next);
                const input = s.cursor.body.value(operand).?.type;
                const result = fact.?.type;
                if (V.cPointer(types, input) == null) try s.gap(id, "C pointer operand layout");
                if (tag == .as_void) {
                    // A retype can hand Kova storage to C as `void *`, or C's to Kova.
                    if (V.cPointer(types, result) == null or (input.source.isOptional() and !result.source.isOptional()))
                        try s.gap(id, "C pointer retype layout");
                } else {
                    const item = V.pointee(types, input);
                    if (tag == .ptr_read_string) {
                        if (item == null or item.?.source != .u8 or result.source != C.Type.string.optional())
                            try s.gap(id, "ptr_read_string");
                    } else {
                        const count: F.OccId = @fromBackingInt(s.cursor.body.occurrence(operand).?.end);
                        if (item == null or (item.?.source != .u8 and item.?.source != .void) or
                            s.cursor.body.value(count).?.type.source != .usize or !D.byteList(types, result))
                            try s.gap(id, "ptr_read_bytes");
                    }
                }
            },
            .binary => {
                const lhs_id: F.OccId = @fromBackingInt(s.cursor.next);
                const lhs = s.cursor.body.value(lhs_id).?;
                if (lhs.type.source.isLanes()) {
                    if (vectorOperator(payload.binary.op, lhs.type.source) == null) try s.gap(id, "vector binary opcode");
                    return w.parts(payload.*);
                }
                // A primitive read through a place is copied at its turn.
                const lane = V.laneAtTurn(s.plan.module.typeDecls(), lhs.type);
                if (!binary(payload.binary.op, lane)) try s.gap(id, "binary opcode");
                const comparison = payload.binary.op == .eq or payload.binary.op == .ne;
                const bool_op = payload.binary.op == .@"and" or payload.binary.op == .@"or";
                const types = s.plan.module.typeDecls();
                const row = s.cursor.body.boundaryAt(id, 0);
                const null_test = if (row != null and row.?.role == .null_test) row else null;
                const rhs_id: F.OccId = @fromBackingInt(s.cursor.body.occurrence(lhs_id).?.end);
                // Each operand as `Translate.operandAtTurn` reads it.
                const left = s.operandAtTurn(lhs_id);
                const right = s.operandAtTurn(rhs_id);
                const string_order = s.plan.stringOrder(payload.binary.op, left.type) != null;
                if (comparison and null_test == null) {
                    const opt = F.layout(types, left.type);
                    const l = if (opt == .optional) opt.optional.payload else left.type;
                    const rhs_layout = F.layout(types, right.type);
                    const r = if (rhs_layout == .optional) rhs_layout.optional.payload else right.type;
                    const key = if (s.validation_only) s.plan.keyOp(.equal, l.source) else try s.plan.requireKey(.equal, l.source);
                    if (key) |recipe| {
                        if (!recipe.admits(types, l, left.semantic_home) or
                            !recipe.admits(types, r, right.semantic_home)) try s.gap(id, "equality operand layout");
                    } else {
                        try s.gap(id, "equality operand type");
                    }
                } else if (s.plan.writtenOrder(payload.binary.op, left.type)) |order| {
                    try s.plan.request(order.function);
                    try s.requireOwnerDisposition(lhs_id);
                    try s.requireOwnerDisposition(rhs_id);
                    if (s.plan.module.functionAt(order.function).body.facts) |sig| {
                        for (order.inputs([2]Turn{ left, right }), 0..) |operand, i| {
                            const formal = sig.binding(sig.formal(@intCast(i))).type;
                            if (!V.readArgumentCovered(types, formal, operand.type, operand.semantic_home)) try s.gap(id, "written ordering operand layout");
                        }
                    }
                } else if (!comparison and !string_order and (lane == null or (lane.? == .bool_ and !bool_op))) try s.gap(id, "binary operand layout");
                if (null_test) |test_use| {
                    try s.requireOwnerDisposition(test_use.input);
                } else if (comparison or string_order) {
                    try s.requireOwnerDisposition(lhs_id);
                    try s.requireOwnerDisposition(rhs_id);
                }
            },
            .interp => {
                const text = payload.interp;
                if (text.out) |out| {
                    const at: F.OccId = @fromBackingInt(s.cursor.next);
                    if (!Text.isOutput(s.cursor.body.value(at).?.type)) try s.gap(id, "interpolation output layout");
                    try w.of(out);
                }
                var byte_pieces = false;
                for (text.pieces) |piece| if (piece == .value) {
                    const operand: F.OccId = @fromBackingInt(s.cursor.next);
                    const ty = s.cursor.body.value(operand).?.type.source;
                    try s.formatRecipe(id, operand, Text.Style.of(piece.value.spec), piece.value.places != null, true);
                    if (ty == .string) byte_pieces = true;
                    try w.parts(piece.value);
                };
                if (byte_pieces and text.out == null) try s.checkOwnerDisposition(id, fact);
                if (text.out == null and s.text_call != null) try s.loopText(id);
                return;
            },
            .format => {
                var cursor = s.cursor;
                const value_at = cursor.take(.expression);
                cursor.finish(value_at);
                const out = cursor.body.value(cursor.take(.expression)).?.type;
                if (!Text.isOutput(out))
                    try s.gap(id, "format output layout");
                try s.formatRecipe(id, value_at, .{}, false, false);
            },
            .parse => {
                const text: F.OccId = @fromBackingInt(s.cursor.next);
                const shape_ = F.layout(s.plan.module.typeDecls(), s.cursor.body.value(text).?.type);
                if (shape_ != .string or fact.?.type.source != C.Type.f64.optional())
                    try s.gap(id, "decimal parse layout");
                try s.requireOwnerDisposition(text);
            },
            .checked_convert => {
                const from = s.cursor.body.value(@fromBackingInt(s.cursor.next)).?.type.source;
                const to = fact.?.type.source.item();
                if (!(from.isInt() or from.isFloat()) or !(to.isInt() or to == .f32)) try s.gap(id, "optional numeric conversion");
            },
            .list_str => {
                const types = s.plan.module.typeDecls();
                const operand = s.cursor.body.value(@fromBackingInt(s.cursor.next)).?.type;
                if (!D.byteList(types, operand) or !operand.needsDrop(types)) try s.gap(id, "byte List owner transfer");
                try s.checkOwnerDisposition(id, fact);
            },
            .str_len, .str_slice, .str_bytes, .list_slice, .list_index, .as_slice, .array_slice, .bytes_str => {
                const types = s.plan.module.typeDecls();
                const source: F.OccId = @fromBackingInt(s.cursor.next);
                const operand = s.cursor.body.value(source).?;
                // The pre-existing index path does not create a new owner.
                if (tag != .list_index) try s.requireOwnerDisposition(source);
                if (D.layout(types, operand.type)) |run| {
                    if (run.stride == null and (tag == .list_index or tag == .str_slice or tag == .list_slice))
                        try s.gap(id, "contiguous run item layout");
                    if (tag != .list_index and tag != .str_len) {
                        const dest = D.layout(types, fact.?.type);
                        if (dest == null or dest.?.backing != .descriptor or !std.meta.eql(dest.?.item, run.item))
                            try s.gap(id, "descriptor element type");
                    }
                    if (tag == .array_slice and operand.place != null and !D.inlinePlace(s.cursor.body, operand.place.?) and
                        V.inlineArrayPlaceType(types, s.cursor.body, source) == null)
                        try s.gap(id, "inline array backing projection");
                } else try s.gap(id, "contiguous run layout");
            },
            .clone => {
                const types = s.plan.module.typeDecls();
                const ty = fact.?.type;
                const operand: F.OccId = @fromBackingInt(s.cursor.next);
                try s.requireOwnerDisposition(operand);
                const clone = if (s.validation_only) s.plan.cloneOp(ty.source) else try s.plan.requireClone(ty.source);
                if (clone) |op| {
                    if (!op.admits(types, ty, s.cursor.body.value(operand).?.type, s.cursor.body.temporaryHome(operand) != null))
                        try s.gap(id, "clone operand layout");
                } else try s.gap(id, "owned clone");
            },
            .hash => {
                const operand_id: F.OccId = @fromBackingInt(s.cursor.next);
                try s.requireOwnerDisposition(operand_id);
                const operand = s.cursor.body.value(operand_id).?.type;
                if (try s.plan.requireKey(.hash, operand.source)) |op| {
                    if (!op.admits(s.plan.module.typeDecls(), operand, s.cursor.body.temporaryHome(operand_id) != null)) try s.gap(id, "hash operand layout");
                } else {
                    try s.gap(id, "hash operand type");
                }
            },
            .convert => {
                const from = s.cursor.body.value(@fromBackingInt(s.cursor.next)).?.type.source;
                const to = fact.?.type.source;
                if (!(to.isInt() and (from.isFloat() or from == .bool or from.isInt())) and !(to.isFloat() and (from.isInt() or from.isFloat())))
                    try s.gap(id, "checked numeric conversion");
            },
            // Only a test's `try` reports an error of any of several types.
            .@"try" => if (payload.@"try".ret != null and s.mixed_errors) try s.gap(id, "taskgroup with mixed error types") else if (payload.@"try".ret == null) {
                const operand = s.cursor.body.value(@fromBackingInt(s.cursor.next)).?.type;
                if (try s.plan.requireDisplay(.{ .ty = F.layout(s.plan.module.typeDecls(), operand).result.err, .literal = true }) == null) try s.gap(id, "test error display");
            },
            .wrap => {
                // A place is injected from its backing; a copy has none.
                const types = s.plan.module.typeDecls();
                const operand = V.layout(types, s.cursor.body.value(@fromBackingInt(s.cursor.next)).?.type);
                const output = V.layout(types, fact.?.type);
                if (!is_output and output != null and output.? == .nullable_address and (operand == null or operand.? != .address))
                    try s.gap(id, "optional place from a copied value");
            },
            .taken, .taken_from => {
                if (V.takenPart(s.cursor.body, s.plan.module.typeDecls(), id) == null)
                    try s.gap(id, "part transfer without a tracked owner");
            },
            .error_of => {
                const output = fact.?.type;
                if (V.layout(s.plan.module.typeDecls(), output)) |out| {
                    // A borrowed arm points into the result's own storage: a
                    // local's cell or a pending owner's home, never transport.
                    if (out == .nullable_address and errorViewBase(s.cursor.body, @fromBackingInt(s.cursor.next)) == null)
                        try s.gap(id, "addressed error projection backing");
                }
            },
            .borrowed_items => {
                const types = s.plan.module.typeDecls();
                const ty = fact.?.type;
                if (D.layout(types, ty)) |run| {
                    const element = V.borrowedItem(types, run.item);
                    var cursor = s.cursor;
                    for (payload.borrowed_items) |_| {
                        const item = cursor.take(.expression);
                        cursor.finish(item);
                        if (!V.installs(types, element, cursor.body.value(item).?.type)) try s.gap(id, "borrowed array item layout");
                    }
                }
            },
            .array_filled => {
                if (D.layout(s.plan.module.typeDecls(), fact.?.type)) |run| {
                    const types = s.plan.module.typeDecls();
                    const seed: F.OccId = @fromBackingInt(s.cursor.next);
                    try s.requireOwnerDisposition(seed);
                    const seed_type = s.cursor.body.value(seed).?.type;
                    // Owning items are clones of the seed; others are copies of it.
                    const fills = if (run.item.source.base() == .string)
                        true
                    else if (!run.item.needsDrop(types))
                        V.installs(types, run.item, seed_type)
                    else if (try s.plan.requireClone(run.item.source)) |op|
                        op.admits(types, run.item, seed_type, s.cursor.body.temporaryHome(seed) != null)
                    else
                        false;
                    if (!fills) try s.gap(id, "aggregate array fill");
                }
            },
            .own_items => {
                const operand = s.cursor.body.value(@fromBackingInt(s.cursor.next)).?.type;
                if (D.layout(s.plan.module.typeDecls(), operand) == null)
                    try s.gap(id, "item transfer run layout");
            },
            .place_bound => if (!V.boundPlaceCovered(s.plan.module.typeDecls(), s.cursor.body, id))
                try s.gap(id, "bound place layout"),
            .ptr_of => {
                const operand = s.cursor.body.value(@fromBackingInt(s.cursor.next)).?;
                if (operand.place) |place| if (copiedFieldBacking(s.plan.module.typeDecls(), s.cursor.body, place))
                    try s.gap(id, "raw address into copied view");
            },
            .ref => {
                if (payload.ref.copied and s.write_back_operand != id) try s.gap(id, "borrow with write-back");
                for (payload.ref.path) |step| if (step == .error_of) try s.gap(id, "borrow error projection");
            },
            .string => try s.plan.text_sites.put(s.plan.a, .{ .function = s.function, .lexical = s.lexical_entry, .site = id }, {}),
            else => {},
        }
        if (tag == .str_bytes) try s.plan.text_sites.put(s.plan.a, .{ .function = s.function, .lexical = s.lexical_entry, .site = id }, {});
        try w.parts(payload.*);
    }

    /// Only a direct read-only argument, or the same argument's byte view,
    /// can borrow the loop's scratch String. The checked owner still ends at
    /// its usual full expression; only the backing allocation is retained.
    fn loopText(s: *Scan, id: F.OccId) Error!void {
        const table = s.cursor.body;
        const loop = s.text_loop.?;
        const call_id = s.text_call.?;
        var input = id;
        var parent = table.occurrence(id).?.parent;
        if (parent != call_id) {
            if (!s.plan.text_sites.contains(.{ .function = s.function, .lexical = s.lexical_entry, .site = parent })) return;
            input = parent;
            parent = table.occurrence(parent).?.parent;
        }
        if (parent != call_id) return;
        // A header expression is not part of the loop's pass scope.
        parent = call_id;
        while (table.occurrence(parent).?.parent != loop) parent = table.occurrence(parent).?.parent;
        if (table.occurrence(parent).?.meta.role != .block) return;
        var arguments = table.boundaryPrefix(call_id);
        while (arguments.next()) |arg| {
            if (arg.input != input) continue;
            if (arg.adjustment != .borrow or arg.destination.mode != .read_view or arg.borrow_result != null or
                arg.borrow_group != null or arg.items != null or arg.write_back) return;
            const key: BodySite = .{ .function = s.function, .lexical = s.lexical_entry, .site = loop };
            const list = try s.plan.loop_text.getOrPut(s.plan.a, key);
            if (!list.found_existing) list.value_ptr.* = .empty;
            try list.value_ptr.append(s.plan.a, id);
            return;
        }
    }

    fn witnessTable(p: *Plan, index: u32) Error!void {
        const row = try p.witness_index.getOrPut(p.a, index);
        if (row.found_existing) return;
        const witness: G.Witness = @fromBackingInt(@intCast(p.witness_tables.items.len));
        row.value_ptr.* = witness;
        const table = p.module.tables[index];
        const iface = p.module.typeAt(table.iface).*;
        // By the interface and the implementing type, not the table's index (`internalName`).
        const name = try p.internalName(W.table_scope, "w{f}{f}", .{ p.typeSpelling(.ofNamed(table.iface)), p.typeSpelling(table.impl) });
        const methods = try p.a.alloc(?W.Method, table.fns.len);
        @memset(methods, null);
        const impl = try p.typeKey(table.impl);
        try p.discoveryRecipe("witness:{s}:{s}", .{ iface.identity orelse iface.name, impl });
        // A table's fixups depend only on its types, not on which forms
        // callers in this image happen to display.
        var display: [2]u32 = undefined;
        {
            const observation = if (!p.packedName(name)) try p.watch(.{ .display = table.impl }, "display") else null;
            defer if (observation) |watcher| watcher.end();
            for ([_]bool{ false, true }, &display) |literal, *entry| {
                try p.discoverFormat(table.impl, literal);
                entry.* = try p.internDisplay(.{ .ty = .{ .source = table.impl }, .literal = literal });
                if (!try p.display_book.settle(p.a, entry.*)) try p.gap(impl, null, "literal format layout");
            }
        }
        try p.witness_tables.append(p.a, .{ .name = name, .methods = methods, .bases = table.bases, .display = display });
        for (table.fns, iface.interface.?.slots, methods, 0..) |method, dispatch, *recipe, slot| if (method) |function| {
            try p.request(function);
            const f = p.module.functionAt(function).*;
            try p.discoveryRecipe("slot:{s}:{s}:{s}", .{ iface.identity orelse iface.name, impl, f.identity orelse f.name });
            if (try witnessMethod(p, index, name, slot, dispatch, function)) |adapt| {
                recipe.* = adapt;
            } else try p.gap(f.name, null, "witness slot ABI");
        };
        for (table.bases) |base| try witnessTable(p, base);
    }

    fn witnessMethod(p: *Plan, table: u32, table_name: image.Name, slot: usize, dispatch: u32, target: u32) Error!?W.Method {
        const types = p.module.typeDecls();
        const sig = p.module.functionAt(dispatch).dispatch_signature orelse return null;
        const impl = p.module.functionAt(target).*;
        const facts = impl.body.facts orelse return null;
        const declared = facts.signature(impl.ret orelse .void);
        if (declared.result_role != .returned or declared.formals.len != sig.formals.len or
            declared.result.source != sig.result.source or !V.sameRepr(types, declared.result, sig.result)) return null;
        const proto = (try dispatchShape(p.a, types, sig)) orelse return null;
        const first = facts.binding(facts.formal(0)).type;
        if (first.source != p.module.tables[table].impl or V.layout(types, first) == null or
            V.layout(types, first.withMode(.value)) == null) return null;
        for (sig.formals[1..], 1..) |formal, ordinal| {
            const actual = facts.binding(facts.formal(@intCast(ordinal))).type;
            if (formal.source != actual.source or !V.sameRepr(types, formal, actual)) return null;
        }
        return .{
            .name = try p.internalName(W.method_scope, "{d}.{s}", .{ slot, table_name.spelling }),
            .target = p.index.get(target).?,
            .receiver = first,
            .shape = proto,
            .receiver_index = @intFromBool(V.layout(types, sig.result).?.isHome()),
        };
    }

    fn closure(s: *Scan, id: F.OccId, index: u32) Error!void {
        const p = s.plan;
        const decl = p.module.functionAt(s.function).*;
        const path = try std.fmt.allocPrint(p.a, "{s}:{d}", .{ s.lexical_path orelse decl.identity orelse decl.name, index });
        const anon = s.anons[index];
        const fact = s.cursor.body.value(id).?;
        const proto = try p.prototype(fact.type.source);
        const facts = anon.body.facts orelse return s.blockedEdge(id, "scoped callback facts");
        const spec = facts.signature(anon.ret orelse .void);
        const key: LexicalSite = .{ .function = s.function, .parent = s.lexical_entry, .index = index };
        if (s.lexical_path != null and s.lexical_entry == null or proto == null or !p.formalsMatch(proto.?, facts) or
            !V.sameRepr(p.module.typeDecls(), spec.result, proto.?.result))
        {
            try s.gap(id, "scoped callback prototype");
            try p.discoveryRecipe("closure:{s}", .{path});
            var child: Scan = .{ .plan = p, .function = s.function, .name = path, .cursor = .init(facts), .anons = anon.body.anons, .lexical_path = path, .result = spec.result };
            return child.body(anon.body);
        }
        if (p.closure_index.contains(key)) return;
        var caps: std.ArrayList(F.Capture) = .empty;
        if (s.cursor.body.capturesAt(id)) |rows| {
            var it = rows;
            while (it.next()) |cap| {
                if (cap.source != .binding or cap.role != .lexical) return s.gap(id, "scoped callback capture facts");
                const target = facts.binding(cap.role.lexical).type;
                const stored = s.cursor.body.binding(cap.source.binding).type;
                const to = V.layout(p.module.typeDecls(), target);
                const from = V.layout(p.module.typeDecls(), stored);
                if (from == null or to == null or target.source != stored.source or
                    (cap.action != .snapshot and cap.action != .forward) or
                    (to.? == .address and !V.sameRepr(p.module.typeDecls(), to.?.address, if (from.? == .address) from.?.address else stored)))
                    try s.gap(id, "scoped callback capture layout");
                try caps.append(p.a, cap);
            }
        }
        try p.discoveryRecipe("closure:{s}", .{path});
        const entry = try p.addClosure(proto.?, .{ .lexical = .{ .function = s.function, .parent = s.lexical_entry, .index = index, .anon = anon, .captures = caps.items } });
        try p.closure_index.put(p.a, key, entry);
        var child: Scan = .{ .plan = p, .function = s.function, .name = p.closures.items[@backingInt(entry)].name.spelling, .cursor = .init(facts), .anons = anon.body.anons, .lexical_path = path, .lexical_entry = entry, .result = spec.result };
        try child.body(anon.body);
    }

    fn callback(s: *Scan, id: F.OccId, at: ?*const C.Loc, symbol: []const u8) Error!void {
        const p = s.plan;
        const ty = s.cursor.body.value(id).?.type;
        if (V.cPointer(p.module.typeDecls(), ty) == null) return s.gap(id, "C function address");
        if (p.c_addresses.contains(symbol)) return;
        for (p.module.c_headers) |header| for (header.callbacks) |c| {
            if (!std.mem.eql(u8, c.symbol, symbol)) continue;
            // An entry C calls is never variadic; the checker refuses one.
            const proto = try Foreign.entryPrototype(p.a, p.module.typeDecls(), p.convention, c.type, p.module.functionAt(c.func).*);
            if (proto == null or proto.?.variadic) {
                try p.request(c.func);
                const f = p.module.functionAt(c.func).*;
                try p.discoveryRecipe("export:{s}", .{f.identity orelse f.name});
                try p.discoveryRecipe("callback:{s}", .{symbol});
                return s.cGap(id, at, "C callback prototype", try functionTypes(p.a, f), c.func);
            }
            return p.cEntry(symbol, proto.?, .{ .kova = .{ .function = c.func } });
        };
        for (p.module.fn_entries) |entry| {
            if (!std.mem.eql(u8, entry.symbol, symbol)) continue;
            try p.discoveryRecipe("C function adapter:{s}", .{symbol});
            switch (entry.target) {
                .kova => |fun| {
                    const proto = try Foreign.exportType(p.a, p.module.typeDecls(), p.convention, entry.type) orelse {
                        try p.request(fun);
                        const f = p.module.functionAt(fun).*;
                        try p.discoveryRecipe("export:{s}", .{f.identity orelse f.name});
                        return s.cGap(id, at, "C callback prototype", try signatureTypes(p.a, entry.type), fun);
                    };
                    return p.cEntry(symbol, proto, .{ .kova = .{ .function = fun } });
                },
                .imported => |imp| return s.importAdapter(id, at, symbol, imp.bridge, entry.type),
                // An import already of this C type is its own address.
                .extern_alias => |alias| return s.cSymbol(id, at, symbol, alias.name, try signatureTypes(p.a, entry.type)),
            }
        }
        for (p.module.c_headers) |header| for (header.externs) |ext| {
            if (std.mem.eql(u8, ext.name, symbol)) return s.cSymbol(id, at, symbol, ext.name, .{});
        };
        try s.unresolved(id, "C function address has no checked target");
    }

    /// The address of a C import, through the same binding as its calls.
    fn cSymbol(s: *Scan, id: F.OccId, at: ?*const C.Loc, symbol: []const u8, name: []const u8, typed: Typed) Error!void {
        const p = s.plan;
        try p.discoveryRecipe("C binding:{s}", .{name});
        if (try s.imported(id, at, name, typed) == null) return;
        try p.c_addresses.put(p.a, symbol, .{ .symbol = p.import_keys.get(name).? });
    }

    /// An import given an `export fn` type: a header definition's own side-file
    /// wrapper, else a distinct entry forwarding to the C function.
    fn importAdapter(s: *Scan, id: F.OccId, at: ?*const C.Loc, symbol: []const u8, bridge: []const u8, sig: *const C.ExportFn) Error!void {
        const p = s.plan;
        try p.discoveryRecipe("C bridge:{s}", .{bridge});
        for (p.module.c_headers) |header| for (header.pointer_calls) |bridged| {
            if (!std.mem.eql(u8, bridged.symbol, bridge)) continue;
            const native = bridged.native orelse break;
            const decl = header.table.functions.get(native) orelse break;
            if (header.in_std or !p.system_link) break;
            const typed = try signatureTypes(p.a, sig);
            if (decl.defined) {
                const key = try std.mem.concat(p.a, u8, &.{ "bridge:", bridge });
                const shape_ = try Foreign.prototype(p.a, p.module.typeDecls(), p.convention, decl.type, typed.result, typed.params) orelse return s.cGap(id, at, "C callback prototype", typed, null);
                const symbols = @import("../image/symbols.zig");
                const name = try symbols.foreign(p.a, try symbols.foreignBindingKey(p.a, bridge, true), null);
                const imp: G.Import = @fromBackingInt(@intCast(p.imports.items.len));
                try p.import_keys.put(p.a, key, imp);
                try p.imports.append(p.a, .{ .key = key, .shape = shape_, .name = name });
                return p.c_addresses.put(p.a, symbol, .{ .symbol = imp });
            }
            // The C function itself, called by its own symbol, perhaps named nowhere else.
            const target = p.import_keys.get(native) orelse blk: {
                const shape_ = try Foreign.prototype(p.a, p.module.typeDecls(), p.convention, decl.type, typed.result, typed.params) orelse return s.cGap(id, at, "C callback prototype", typed, null);
                const symbols = @import("../image/symbols.zig");
                const imp: G.Import = @fromBackingInt(@intCast(p.imports.items.len));
                try p.import_keys.put(p.a, native, imp);
                try p.imports.append(p.a, .{ .key = native, .shape = shape_, .name = try symbols.foreign(p.a, decl.symbol, null) });
                break :blk imp;
            };
            const proto = try Foreign.exportType(p.a, p.module.typeDecls(), p.convention, sig);
            if (proto == null or !Foreign.sameLanes(proto.?, p.imports.items[@backingInt(target)].shape)) return s.cGap(id, at, "C callback prototype", typed, null);
            return p.cEntry(symbol, proto.?, .{ .forward = target });
        };
        try s.gap(id, "C import adapter");
    }

    fn foreignCall(s: *Scan, id: F.OccId, w: Walk, entry: ?G.Shape, args: []const C.CArg) Error!void {
        const p = s.plan;
        // A counted operand is two C lanes.
        var lanes: usize = 0;
        for (args, 0..) |arg, i| {
            if (arg == .counted) {
                if (entry) |shape_| if (lanes + 1 < shape_.params.len) {
                    if (shape_.params[lanes] != .ptr or !std.meta.eql(shape_.params[lanes + 1], G.word)) try s.gap(id, "foreign operand type");
                };
                try s.foreignOperand(id, null, i, 0);
                lanes += 2;
            } else {
                try s.foreignOperand(id, entry, i, lanes);
                lanes += 1;
            }
            const row = s.cursor.body.boundaryAt(id, @intCast(i));
            s.write_back_operand = if (row != null and row.?.write_back) row.?.input else null;
            try w.of(arg);
            s.write_back_operand = null;
        }
        if (entry) |shape_| if (if (shape_.variadic) lanes < shape_.params.len else shape_.params.len != lanes) try s.gap(id, "C operand count");
        if (entry) |shape_| if (shape_.recordResult() == null) {
            const result = s.cursor.body.value(id).?.type;
            const lane = V.abiScalar(p.module.typeDecls(), result);
            if (result.source != .void and (shape_.result == null or lane == null or Inbound.sameWidth(shape_.result.?, lane.?) == null))
                try s.gap(id, "foreign result type");
        };
    }

    /// Operand `i`, whose lane is the prototype's declared lane `lane`.
    fn foreignOperand(s: *Scan, id: F.OccId, entry: ?G.Shape, i: usize, lane: usize) Error!void {
        const p = s.plan;
        const row = s.cursor.body.boundaryAt(id, @intCast(i)) orelse return s.blockedEdge(id, "foreign operand adjustment");
        const how = row.foreign orelse return s.blockedEdge(id, "foreign operand adjustment");
        if (row.role != .foreign_argument) return s.blockedEdge(id, "foreign operand intent absent");
        // Any checked pending owner is the input's own obligation, not a
        // second owner inferred from the address ABI. Other adjustments only
        // copy bytes or use an address (including write-back to a place).
        if (row.input != .root and s.cursor.body.temporaryHome(row.input) != null)
            try p.discoverDrop(s.cursor.body.value(row.input).?.type);
        const types = p.module.typeDecls();
        const input = if (row.input == .root) null else s.cursor.body.value(row.input).?;
        const ty = if (input) |v| v.type else F.ValueTypeId{ .source = .void };
        const l = V.layout(types, ty);
        const aggregate = if (entry) |shape_| shape_.recordAt(lane) else null;
        const allowed = switch (how) {
            // A C record by value, or a read view of one: the prototype
            // classified its operand's value type.
            .value => row.adjustment == .copy and if (aggregate) |agg| blk: {
                const record = V.layout(types, .{ .source = ty.source }) orelse break :blk false;
                break :blk l != null and (l.? == .object or l.? == .address) and record == .object and record.object.size == agg.size;
            } else V.entryLane(types, ty) != null,
            .pointer => row.adjustment == .pass and V.cPointer(types, ty) != null,
            .null_pointer => row.adjustment == .pass and input == null,
            // A view C reads through a `const` pointer is a copy of its value.
            .snapshot_address => row.adjustment == .copy and l != null and (l.? == .lane or l.?.isHome() or l.? == .address),
            .place_address => row.adjustment == .borrow and l != null and l.? == .address,
            // A context read in place is its own address, which C may hold during the call.
            .callback_context => row.adjustment == .borrow and l != null and (l.? == .address or
                (l.?.isHome() and input.?.place != null and D.inlinePlace(s.cursor.body, input.?.place.?))),
            .items => row.adjustment == .borrow and if (D.layout(types, ty)) |d| V.layout(types, d.item) != null else false,
            .string => row.adjustment == .borrow and F.layout(types, ty) == .string,
            // The first item's address, as it is, and the count.
            .counted, .counted_address => row.adjustment == .borrow and D.layout(types, ty) != null,
        };
        // A place C put off its alignment is borrowed through an aligned
        // copy written back after the call (`Translate.writeBackCopy`).
        if ((row.write_back and how != .place_address) or !allowed) return s.gap(id, "foreign operand adjustment");
        // An operand after `...` has no declared lane: `allowed` admitted
        // its lane, which the call promotes (`Foreign.promoted`).
        if (entry) |shape_| if (lane < shape_.params.len) {
            const want = shape_.params[lane];
            // C's integer of the same width can have its own signedness.
            const valid = if (aggregate != null) how == .value else if (how == .value)
                (if (V.entryLane(types, ty)) |have| Inbound.sameWidth(want, have) != null else false)
            else
                want == .ptr;
            if (!valid) try s.gap(id, "foreign operand type");
        };
    }

    fn imported(s: *Scan, id: F.OccId, at: ?*const C.Loc, key: []const u8, typed: Typed) Error!?G.Shape {
        const p = s.plan;
        if (p.import_keys.get(key)) |found| return p.imports.items[@backingInt(found)].shape;
        if (p.externs == null) {
            p.externs = .empty;
            for (p.module.c_headers) |header| {
                const std_module = if (header.in_std) std.fs.path.basename(std.fs.path.dirname(header.shown).?) else null;
                for (header.externs) |decl| {
                    const entry = try p.externs.?.getOrPut(p.a, decl.name);
                    entry.value_ptr.* = if (entry.found_existing) null else .{ .decl = decl, .std_module = std_module };
                }
            }
        }
        if (p.externs.?.get(key)) |resolved| {
            const found = resolved orelse {
                try s.gap(id, "ambiguous C declaration");
                return null;
            };
            const decl = found.decl;
            if (!p.system_link and found.std_module == null) {
                try s.gap(id, "C import requires a system-linked image");
                return null;
            }
            if (found.std_module != null and decl.wraps != null) {
                // The package side file is not the shipped std C object.
                try s.gap(id, "inline std C import bridge");
                return null;
            }
            if (decl.declaration) |d| if (!d.prototype.old_style) {
                if (try Foreign.prototype(p.a, p.module.typeDecls(), p.convention, d.prototype.type, typed.result, typed.params)) |shape_| {
                    const symbols = @import("../image/symbols.zig");
                    const binding = try symbols.foreignBindingKey(p.a, decl.symbol, decl.wraps != null);
                    const name = try symbols.foreign(p.a, binding, found.std_module);
                    try p.import_keys.put(p.a, key, @fromBackingInt(@intCast(p.imports.items.len)));
                    try p.imports.append(p.a, .{ .key = key, .shape = shape_, .name = name });
                    return shape_;
                }
            };
        }
        try s.cGap(id, at, "C import prototype", typed, null);
        return null;
    }

    fn compoundCall(s: *const Scan, id: F.OccId, update: C.Assign, function: u32) bool {
        const types = s.plan.module.typeDecls();
        const decl = s.plan.module.functionAt(function).*;
        const callee = decl.body.facts orelse return false;
        const sig = callee.signature(decl.ret orelse .void);
        const dest: F.ValueTypeId = .{ .source = update.type };
        const row = s.cursor.body.boundaryAt(id, 0) orelse return false;
        const rhs = (s.cursor.body.value(row.input) orelse return false).type;
        if (row.destination != .place or decl.iterator or sig.formals.len != 2 or
            sig.result.source != dest.source or dest.needsDrop(types) or rhs.withMode(.value).needsDrop(types)) return false;
        for ([_]F.ValueTypeId{ dest, rhs }, 0..) |input, i| {
            const formal = callee.binding(callee.formal(@intCast(i))).type;
            const l = V.layout(types, formal) orelse return false;
            if (formal.source != input.source or (l != .lane and !l.isHome()) or !V.installs(types, formal, input)) return false;
        }
        return true;
    }

    fn noteRawPointer(s: *Scan) void {
        const p = s.plan;
        if (p.tests and !p.module.functionAt(s.function).in_std) p.test_raw_pointers = true;
    }

    pub fn stmt(s: *Scan, w: Walk, st: C.Stmt) Error!void {
        const id = s.cursor.take(.statement);
        defer s.cursor.finish(id);
        switch (st) {
            .local => |l| if (l.value != null) try s.checkBoundary(id, s.cursor.body.boundaryAt(id, 0), .binding),
            .assign => |v| {
                if (v.func) |f| {
                    if (s.validation_only) std.debug.assert(s.plan.index.contains(f)) else try s.plan.request(f);
                    if (!s.compoundCall(id, v, f)) try s.gap(id, "function-backed compound assignment");
                } else if (v.op) |op| {
                    if (if (v.type.isLanes()) vectorOperator(op, v.type) == null else V.scalar(v.type) == null or !binary(op, V.scalar(v.type)))
                        try s.gap(id, "compound assignment opcode");
                }
                for (v.path) |step| if (step == .error_of) try s.gap(id, "assignment error projection");
                try s.checkBoundary(id, s.cursor.body.boundaryAt(id, 0), .store);
            },
            .copy_run => |copy| {
                const types = s.plan.module.typeDecls();
                const source = s.cursor.body.value(@fromBackingInt(s.cursor.next)).?.type;
                const from = D.layout(types, source);
                try w.of(copy.src);
                const dest = s.cursor.take(.destination);
                const to = D.layout(types, s.cursor.body.value(dest).?.type);
                for (copy.path) |step| {
                    if (step == .error_of) try s.gap(id, "run copy error projection");
                    try w.of(step);
                }
                s.cursor.finish(dest);
                if (from == null or to == null or from.?.stride == null or
                    from.?.stride != to.?.stride or !std.meta.eql(from.?.item, to.?.item))
                    try s.gap(id, "run copy layout");
                try w.of(copy.start);
                return w.of(copy.end);
            },
            .match => |m| {
                const types = s.plan.module.typeDecls();
                var subject = V.typeAtTurn(types, s.cursor.body.value(@fromBackingInt(s.cursor.next)).?.type);
                // An optional subject branches on presence, then matches its payload.
                if (m.null_block != null) {
                    const layout_ = F.layout(types, subject);
                    if (layout_ == .optional) subject = layout_.optional.payload else try s.gap(id, "optional match subject");
                }
                const ty = subject.source;
                const named = ty.namedIndex();
                if (ty.isInt() and V.entryLane(types, subject) == null) try s.gap(id, "match subject");
                if (ty != .string and !ty.isInt() and (named == null or declAt(types, named.?).variants == null))
                    try s.gap(id, "match subject");
            },
            .ret => |r| if (r.value != null) try s.scanOutput(id, .returned),
            .yield => try s.scanOutput(id, .yielded),
            .adopt_run => |x| {
                const ty = s.cursor.body.binding(@fromBackingInt(x.run)).type;
                const dest = s.cursor.body.binding(@fromBackingInt(x.destination)).type;
                const types = s.plan.module.typeDecls();
                const run = V.list(types, ty);
                const list = V.list(types, dest);
                if (run == null or list == null or !std.meta.eql(run.?.item, list.?.item) or
                    V.layout(types, run.?.item) == null) try s.gap(id, "item-run adoption layout");
            },
            .lock => |input| {
                const facts = s.cursor.body;
                const operand = facts.value(@fromBackingInt(s.cursor.next)).?;
                const types = s.plan.module.typeDecls();
                const item = facts.binding(@fromBackingInt(input.item)).type;
                if (operand.place == null or V.layout(types, operand.type.withMode(.value)) == null or
                    (V.layout(types, item) orelse .unit) != .address) try s.gap(id, "lock place layout");
            },
            .group => |input| return s.group(w, id, input),
            .spawn => |input| return s.spawn(w, id, input),
            .iterate => |iter| {
                const outer = s.text_loop;
                s.text_loop = null;
                defer s.text_loop = outer;
                return s.iterate(w, id, iter);
            },
            .loop, .range => return s.loopParts(w, id, st),
            .panic, .debug_print => {},
            .each => |loop| {
                const types = s.plan.module.typeDecls();
                var cursor = s.cursor;
                const operand_id = cursor.take(.expression);
                const operand = cursor.body.value(operand_id).?;
                if (D.layout(types, operand.type)) |run| {
                    if (run.stride == null) try s.gap(id, "iteration item layout");
                    if (run.backing == .inline_array and operand.place != null and !D.inlinePlace(cursor.body, operand.place.?) and
                        V.inlineArrayPlaceType(types, cursor.body, operand_id) == null)
                        try s.gap(id, "iteration array backing projection");
                    if (loop.chunk != null) if (loop.item) |item| {
                        const dest = cursor.body.binding(@fromBackingInt(item)).type;
                        const slice = D.layout(types, dest);
                        if (slice == null or slice.?.backing != .descriptor or !std.meta.eql(slice.?.item, run.item))
                            try s.gap(id, "iteration chunk layout");
                    };
                } else try s.gap(id, "built-in iteration layout");
                if (loop.reversed and loop.chunk != null) try s.gap(id, "reversed item iteration");
                return s.loopParts(w, id, st);
            },
            .ptr_write, .ptr_copy, .ptr_free => s.noteRawPointer(),
            .call, .eval, .block, .@"if", .@"break", .@"continue" => {},
        }
        try w.parts(st);
    }

    fn loopParts(s: *Scan, w: Walk, id: F.OccId, st: C.Stmt) Error!void {
        if (!s.plan.optimise.loop_text) return w.parts(st);
        const outer = s.text_loop;
        s.text_loop = id;
        defer s.text_loop = outer;
        try w.parts(st);
    }

    fn group(s: *Scan, w: Walk, id: F.OccId, input: C.Group) Error!void {
        if (input.errors.len > 1) {
            for (input.errors) |err| {
                const ty: F.ValueTypeId = .{ .source = err };
                if (try s.plan.requireDisplay(.{ .ty = ty, .literal = true }) == null) try s.gap(id, "test error display");
                if (!try s.plan.requireDrop(ty)) try s.gap(id, "task result cleanup");
            }
        }
        try w.of(input.cap);
        try w.of(input.limit);
        const open: OpenGroup = .{ .local = input.local, .errors = input.errors, .outer = s.groups };
        s.groups = &open;
        try w.of(input.body);
        s.groups = open.outer;
        const old = s.group_error;
        s.group_error = true;
        defer s.group_error = old;
        const old_mixed = s.mixed_errors;
        s.mixed_errors = input.errors.len > 1;
        defer s.mixed_errors = old_mixed;
        try w.of(input.fail);
    }

    fn spawn(s: *Scan, w: Walk, id: F.OccId, input: C.Spawn) Error!void {
        const p = s.plan;
        const facts = s.cursor.body;
        const record = facts.taskRecordAt(id) orelse {
            try s.gap(id, "task record fact");
            return w.parts(input);
        };
        const old = s.task_record;
        s.task_record = record;
        defer s.task_record = old;
        try w.of(input.call);
        s.task_record = null;
        // Discover the deferred computation as well as the worker. An
        // unimplemented publication shape does not hide either dependency.
        const old_pub = s.task_publication;
        s.task_publication = true;
        try w.of(input.write);
        s.task_publication = old_pub;
        try w.of(input.slots);
        const missing = "task worker signature";
        if (input.call.through != null) return s.gap(id, "task through a function value");
        // The enclosing anonymous function is itself a gap; this is discovery.
        if (s.lexical_path != null and s.lexical_entry == null) return s.gap(id, "task in an unadmitted anonymous function");
        if (input.call.func >= p.module.functionCount()) return s.gap(id, "unresolved task worker");
        const worker = p.module.functionAt(input.call.func).*;
        const formals = worker.body.facts orelse return s.gap(id, missing);
        const types = p.module.typeDecls();
        const result = formals.signature(worker.ret orelse .void).result;
        const recorded = record.resultType(facts.*) orelse F.ValueTypeId{ .source = .void };
        if (worker.iterator or formals.template.signature.formals.len != input.call.args.len or
            !std.meta.eql(recorded, result) or V.layout(types, result) == null) return s.gap(id, missing);
        if (record.propagates_error and F.layout(types, result) != .result) return s.gap(id, missing);
        const error_tag: u32 = if (record.propagates_error) tag: {
            var open = s.groups;
            while (open) |g| : (open = g.outer) if (g.local == input.group) {
                const err = worker.ret.?.unionError();
                for (g.errors, 1..) |e, tag| if (e == err) break :tag @intCast(tag);
            };
            return s.gap(id, "task error type outside its group");
        } else 0;
        if (!try p.requireDrop(result)) return s.gap(id, "task result cleanup");
        var bytes: V.Extent = .{ .size = 0, .alignment = V.layout(types, result).?.bytes().alignment };
        const args = try p.a.alloc(Task.Argument, input.call.args.len);
        var captures = facts.capturesAt(id) orelse return s.gap(id, "task captures");
        for (args, 0..) |*arg, i| {
            const ordinal: u32 = @intCast(i);
            const capture = captures.next() orelse return s.gap(id, "task capture absent");
            const boundary_ = facts.boundaryAt(record.call, ordinal) orelse return s.gap(id, "task argument boundary");
            // A retained owner may be the operand of the view the worker borrows.
            const retained = capture.delivery == .retained_by_task;
            if (capture.role != .worker or capture.role.worker != ordinal or capture.source != .operand or
                (capture.source.operand != boundary_.input and !(retained and facts.occurrence(capture.source.operand).?.parent == boundary_.input)) or
                boundary_.write_back or boundary_.borrow_group != record.group)
                return s.gap(id, "task argument capture");
            const formal = formals.binding(formals.formal(ordinal)).type;
            const layout_ = V.layout(types, formal) orelse return s.gap(id, "task argument layout");
            if (layout_ == .unit) return s.gap(id, "task argument transport");
            var stored = formal;
            var transport: Task.Transport = .value;
            if (retained) {
                // The record holds the owner; the worker borrows it there.
                stored = capture.type;
                const home = V.layout(types, stored) orelse return s.gap(id, "task retained owner layout");
                if (capture.action != .take or boundary_.items != null or !home.isHome() or !try p.requireDrop(stored))
                    return s.gap(id, "task retained owner view");
                transport = if (Task.ownerView(types, formal, stored)) |view| .{ .retained = view } else item: {
                    const item = Task.ownerItem(facts, types, formal, capture.source.operand, boundary_.input) orelse return s.gap(id, "task retained owner view");
                    break :item .{ .item = .{ .type = item, .offset = Task.field(&bytes, V.layout(types, item).?) } };
                };
            }
            if (boundary_.items) |items| switch (items) {
                .list => |run| {
                    const l = Task.list(facts, record, ordinal, run) orelse return s.gap(id, "task List home");
                    stored = facts.value(l.parent).?.type;
                    if (V.list(types, stored) == null or !try p.requireDrop(stored)) return s.gap(id, "task List layout");
                    if (!Task.checkpoint(facts, types, record, ordinal, .task_enqueue, .{ .kind = .transfer, .target = .{ .temporary = l.parent } }) or
                        !Task.checkpoint(facts, types, record, ordinal, .task_unstarted, .{ .kind = .drop, .target = .{ .storage = l.home } }) or
                        !Task.checkpoint(facts, types, record, ordinal, .task_invoked, .{ .kind = .transfer, .target = .{ .storage = l.home } }) or
                        !Task.checkpoint(facts, types, record, ordinal, .task_completed, .{ .kind = .release_storage, .target = .{ .storage = l.backing } }))
                        return s.gap(id, "task List handoff actions");
                    transport = .{ .list = l };
                },
                // The record holds the array; the worker takes its items there.
                .array => |run| {
                    if (run.owner == null) return s.gap(id, "task item-run adaptation");
                    stored = facts.value(run.source).?.type;
                    const from = D.layout(types, stored);
                    const to = D.layout(types, formal);
                    if (from == null or to == null or from.?.backing != .inline_array or from.?.stride == null or
                        !std.meta.eql(from.?.item, to.?.item) or !try p.requireDrop(stored)) return s.gap(id, "task item-run adaptation");
                    transport = .{ .array = run.source };
                },
                // The worker takes the remaining items of the forwarded run.
                .forward => {
                    for (facts.template.run_effects) |effect| if (effect.effect == .take_prefix) return s.gap(id, "task item-run adaptation");
                    if (!try p.requireDrop(formal)) return s.gap(id, "task item-run adaptation");
                    transport = .forward;
                },
                .snapshot => return s.gap(id, "task item-run adaptation"),
            };
            if (boundary_.items == null) switch (capture.action) {
                .narrow => if (layout_ != .address or !@import("capability.zig").implementor(types, formal)) return s.gap(id, "task capability narrowing"),
                .take => if (!retained and (capture.delivery != .passed_to_worker or layout_ == .address)) return s.gap(id, "task take transport"),
                // The record holds its own copy of plain data, even where the
                // worker borrows it: the operand may end before the task runs.
                // A borrow whose bytes address the operand (a record holding an
                // array, or an optional of one) is stored as the value it reads.
                .snapshot => {
                    const data: F.ValueTypeId = .{ .source = formal.source };
                    if (!V.sameRepr(types, formal, data)) switch (formal.mode) {
                        .read_view, .read_place, .read_place_leaf => {
                            if (V.layout(types, data) == null or data.needsDrop(types) or !V.installs(types, data, formal)) return s.gap(id, "task borrowed copy");
                            stored = data;
                        },
                        else => {},
                    };
                },
                .forward => {},
                else => return s.gap(id, "task capture transport"),
            };
            const offset = Task.field(&bytes, V.layout(types, stored).?);
            if (p.task_detached.contains(.{ .function = s.function, .lexical = s.lexical_entry, .site = boundary_.input })) {
                if (capture.action != .forward and capture.action != .snapshot or !V.interfacePair(types, formal)) return s.gap(id, "task interface receiver copy");
                const receiver = facts.value(@fromBackingInt(@backingInt(boundary_.input) + 1)).?.type.withMode(.value);
                transport = .{ .receiver = .{ .type = receiver, .offset = Task.field(&bytes, V.layout(types, receiver) orelse return s.gap(id, "task interface receiver copy")) } };
            }
            arg.* = .{ .capture = capture, .formal = formal, .stored = stored, .offset = offset, .transport = transport };
        }
        if (!Task.recordActions(facts, types, record, args)) return s.gap(id, "task capture actions");
        const publication: ?Task.Publication = if (input.write) |write| pub_: {
            const statement = record.publication orelse return s.gap(id, "task publication fact");
            const bindings = try s.publicationBindings(id, statement) orelse return;
            for (bindings) |*saved| {
                saved.offset = Task.field(&bytes, .{ .lane = .ptr });
                for (1..Task.binding_words + saved.parts) |_| _ = Task.field(&bytes, .{ .lane = .ptr });
            }
            const slots = try p.a.alloc(u32, input.slots.len);
            for (slots, 0..) |*slot, i| {
                const capture = captures.next() orelse return s.gap(id, "task saved operand capture");
                if (capture.role != .saved_operand or capture.role.saved_operand != i or capture.action != .snapshot or capture.source != .operand)
                    return s.gap(id, "task saved operand capture");
                const lane = (V.layout(types, capture.type) orelse return s.gap(id, "task saved operand layout")).laneFor();
                if (lane == null or V.layout(types, capture.type).? != .lane) return s.gap(id, "task saved operand layout");
                slot.* = Task.field(&bytes, .{ .lane = lane.? });
            }
            break :pub_ .{ .statement = statement, .write = write, .bindings = bindings, .slots = slots };
        } else null;
        if (captures.next() != null) return s.gap(id, "task capture absent");
        var names: [4]image.Name = undefined;
        for (std.enums.values(Task.Callback), &names) |role, *name| {
            name.* = .init("core task", try std.fmt.allocPrintSentinel(p.a, "{d}.{s}.{s}", .{ @backingInt(id), @tagName(role), s.ownerSpelling() }, 0));
        }
        try p.task_index.put(p.a, .{ .function = s.function, .lexical = s.lexical_entry, .site = id }, p.tasks.items.len);
        try p.tasks.append(p.a, .{ .parent = s.function, .body = facts, .lexical = s.lexical_entry, .occurrence = record, .worker = input.call.func, .args = args, .result = result, .error_tag = error_tag, .publication = publication, .bytes = bytes, .names = names });
    }

    /// The parent bindings a publication statement reaches, in binding order:
    /// place roots of its evaluations, replaced bindings and action targets.
    /// Their cells, homes and flags outlive the group, so the callback uses
    /// the originals. Null after reporting a gap.
    fn publicationBindings(s: *Scan, id: F.OccId, statement: F.OccId) Error!?[]Task.Saved {
        const facts = s.cursor.body;
        const p = s.plan;
        var used = try std.DynamicBitSetUnmanaged.initEmpty(p.a, facts.template.binding_count);
        const end = facts.occurrence(statement).?.end;
        for (@backingInt(statement)..end) |n| {
            const occ: F.OccId = @fromBackingInt(@as(u32, @intCast(n)));
            if (facts.occurrence(occ) == null) continue;
            if (facts.value(occ)) |v| if (v.place) |place| publicationPlace(facts, &used, place);
            var ordinal: u32 = 0;
            while (facts.boundaryAt(occ, ordinal)) |row| : (ordinal += 1) {
                if (row.destination == .binding) used.set(@backingInt(row.destination.binding));
            }
            if (facts.replacementAt(occ)) |row| publicationPlace(facts, &used, row.root);
            for (facts.template.points) |point| {
                if (point.point.site != occ) continue;
                var actions = facts.actionsOf(point);
                while (actions.next(p.module.typeDecls())) |row| switch (row[1].target) {
                    .binding => |binding| used.set(@backingInt(binding)),
                    .part => |part| publicationPlace(facts, &used, part.root),
                    .projection => |place| publicationPlace(facts, &used, place),
                    .temporary, .storage => {},
                };
            }
        }
        for (facts.template.run_effects) |effect| if (effect.effect == .take_prefix and used.isSet(@backingInt(effect.run))) {
            try s.gap(id, "task publication of an item-run cursor");
            return null;
        };
        const saved = try p.a.alloc(Task.Saved, used.count());
        var it = used.iterator(.{});
        for (saved) |*entry| {
            const binding: F.BindingId = @fromBackingInt(@as(u32, @intCast(it.next().?)));
            entry.* = .{ .binding = binding, .offset = 0, .parts = @intCast(facts.partPaths(@fromBackingInt(@backingInt(binding))).len) };
        }
        return saved;
    }

    /// Marks the binding a place is rooted in. A place rooted in an operand
    /// or a synthetic home belongs to the statement's own evaluation.
    fn publicationPlace(facts: *const F.Body, used: *std.DynamicBitSetUnmanaged, start: F.PlaceId) void {
        var place = start;
        while (true) switch (facts.place(place)) {
            .binding, .selection => |binding| return used.set(@backingInt(binding)),
            .synthetic => return,
            .projected => |step| switch (step.base) {
                .place => |base| place = base,
                .operand => return,
            },
        };
    }

    fn iterate(s: *Scan, w: Walk, id: F.OccId, iter: C.Iterate) Error!void {
        const p = s.plan;
        const facts = s.cursor.body;
        try w.of(iter.call);
        const row = facts.iteratorPassAt(id) orelse {
            return s.blockedEdge(id, "iterator pass fact absent");
        };
        const item = if (row.itemType(facts.*)) |ty| if (V.layout(p.module.typeDecls(), ty)) |l| l.laneFor() else null else null;
        // A pass inside a closure belongs to that closure's admitted entry.
        const lexical_gap = s.lexical_path != null and s.lexical_entry == null;
        if (item == null or lexical_gap or iter.call.through != null) try s.gap(id, "iterator pass signature");
        if (row.item == null) if (row.itemType(facts.*)) |ty| {
            if (ty.needsDrop(p.module.typeDecls()) and facts.temporaryHome(row.call) == null) try s.gap(id, "discarded owning iterator item");
        };
        if (facts.capturesAt(id)) |list| {
            var captures = list;
            while (captures.next()) |cap| {
                if (cap.source != .binding or (cap.action != .snapshot and cap.action != .share_cell and cap.action != .forward) or (cap.action == .snapshot and V.layout(p.module.typeDecls(), cap.type) == null))
                    try s.gap(id, "iterator capture layout");
                // A shared or forwarded cell carries its part flags into the
                // pass; a snapshot is a copy whose parts the pass cannot track.
                if (cap.source == .binding and cap.action == .snapshot and facts.partPaths(@fromBackingInt(@backingInt(cap.source.binding))).len != 0)
                    try s.gap(id, "iterator capture of tracked parts");
                if (cap.source == .binding) for (facts.template.run_effects) |effect| {
                    if (effect.effect == .take_prefix and effect.run == cap.source.binding) {
                        try s.gap(id, "iterator capture of item-run cursor");
                        break;
                    }
                };
            }
        }
        if (lexical_gap or item == null) {
            const decl = p.module.functionAt(s.function).*;
            const path = s.lexical_path orelse decl.identity orelse decl.name;
            try p.discoveryRecipe("pass:{s}:{d}", .{ path, @backingInt(id) });
        } else {
            const spec = try p.a.dupe(G.Ty, &.{ .ptr, item.? });
            const job: G.Outline = @fromBackingInt(@intCast(p.passes.items.len));
            try p.pass_index.put(p.a, .{ .function = s.function, .lexical = s.lexical_entry, .site = id }, job);
            const spelling = try std.fmt.allocPrintSentinel(p.a, "{d}_{s}", .{ @backingInt(id), s.ownerSpelling() }, 0);
            try p.passes.append(p.a, .{
                .function = s.function,
                .lexical = s.lexical_entry,
                .path = s.lexical_path,
                .name = .init("core continuation", spelling),
                .facts = row,
                .shape = .{ .params = spec, .result = G.status },
                .stmts = iter.body,
                .item_loc = iter.item_loc,
                .end = iter.body_end,
            });
        }
        try s.block(w, iter.body);
    }

    pub fn assignment(s: *Scan, w: Walk, st: C.Assign) Error!void {
        if (st.rhsFirst()) try w.of(st.value);
        const dest = s.cursor.take(.destination);
        try w.of(st.bind);
        try w.of(st.path);
        s.cursor.finish(dest);
        if (!st.rhsFirst()) try w.of(st.value);
    }

    pub fn block(s: *Scan, w: Walk, stmts: []C.Stmt) Error!void {
        const id = s.cursor.take(.block);
        defer s.cursor.finish(id);
        for (stmts) |st| try w.of(st);
    }

    pub fn branchBlock(s: *Scan, w: Walk, b: C.Block) Error!void {
        if (b.value != null) try s.gap(@fromBackingInt(s.cursor.next), "block result");
        const id = s.cursor.take(.block);
        defer s.cursor.finish(id);
        for (b.stmts) |st| try w.of(st);
        try w.of(b.value);
    }

    /// An addressed formal takes checked backing: the operand's place or
    /// pending owner home, an addressed operand, or an authorized copy.
    /// Any other formal takes the operand as `V.callOperand` installs it.
    fn argumentBacking(s: *Scan, id: F.OccId, boundary: ?F.Boundary, dest: F.ValueTypeId, operand: F.OccId) Error!void {
        const types = s.plan.module.typeDecls();
        const fact = s.cursor.body.value(operand) orelse return;
        const formal = V.layout(types, dest) orelse return;
        if (V.interfacePair(types, dest)) {
            if (!V.interfaceArgumentCovered(types, dest, fact.type)) try s.gap(id, "interface argument layout");
            return;
        }
        const row = boundary orelse return;
        if (formal == .callback) {
            if (fact.type.mode != .callback) {
                const proto = (try s.plan.prototype(dest.source)) orelse return s.gap(id, "scoped callback prototype");
                if (fact.type.source != dest.source or (V.layout(types, fact.type) orelse return) != .lane)
                    return s.gap(id, "scoped callback operand layout");
                try s.plan.dynamicCallback(dest.source, proto);
            }
            return;
        }
        if (V.copiedArgumentType(types, row, dest)) |stored| {
            if (!V.installs(types, stored, fact.type) or (formal != .address and !V.installs(types, dest, stored)))
                try s.gap(id, "argument copy layout");
            return;
        }
        if (dest.mode == .read_place_leaf) {
            if (V.backingOperandCovered(types, s.cursor.body, row, dest) or V.argumentOwnerHome(types, s.cursor.body, row, dest) != null) return;
            if (!V.materializesArgument(s.cursor.body, row)) return s.gap(id, "argument backing");
            if (!V.materializes(types, dest, fact.type)) try s.gap(id, "argument layout");
            return;
        }
        if (formal != .address) {
            if (!V.installs(types, dest, fact.type)) try s.gap(id, "argument layout");
            return;
        }
        if ((V.layout(types, fact.type) orelse return) == .address) return;
        if (fact.place orelse V.argumentOwnerHome(types, s.cursor.body, row, dest)) |place| {
            if (!addressable(s.cursor.body, place)) try s.gap(id, "argument backing");
            return;
        }
        if (!V.materializesArgument(s.cursor.body, row)) return s.gap(id, "argument backing");
        if (!V.materializes(types, dest, fact.type)) try s.gap(id, "argument layout");
    }

    /// Static steps can be resolved from their base. An item or pointer step
    /// needs the address from the evaluation that computed it.
    fn addressable(facts: *const F.Body, place: F.PlaceId) bool {
        return switch (facts.place(place)) {
            .binding, .selection, .synthetic => true,
            .projected => |p| switch (p.step) {
                .item, .raw_item, .indirection => p.result != null,
                .item_any => false,
                .field, .variant_field, .payload, .error_arm => switch (p.base) {
                    .operand => true,
                    .place => |base| addressable(facts, base),
                },
            },
        };
    }

    fn retainedTaskArgument(s: *const Scan, call_id: F.OccId, ordinal: u32) bool {
        const record = s.task_record orelse return false;
        if (record.call != call_id) return false;
        var captures = s.cursor.body.capturesAt(record.site) orelse return false;
        while (captures.next()) |capture| {
            if (capture.role == .worker and capture.role.worker == ordinal) return capture.delivery == .retained_by_task;
        }
        return false;
    }

    pub fn call(s: *Scan, w: Walk, c: C.Call) Error!void {
        const id = s.cursor.take(.call);
        defer s.cursor.finish(id);
        if (c.through == null and c.func >= s.plan.module.functionCount()) {
            try s.blockedEdge(id, "unresolved call entry");
        } else if (c.through == null) {
            if (s.validation_only) {
                std.debug.assert(s.plan.index.contains(c.func));
            } else try s.plan.requestCall(c.func);
        }
        // The checked owning edges number the callee after its operands.
        // Resolve its declared prototype without visiting any computations.
        var after = s.cursor;
        const indirect = if (c.through != null) blk: {
            for (c.args) |_| after.finish(after.take(.expression));
            break :blk try s.plan.prototype(after.body.value(@fromBackingInt(after.next)).?.type.source);
        } else null;
        if (c.through != null and (indirect == null or indirect.?.formals.len != c.args.len)) try s.gap(id, "indirect call prototype");
        const outer_call = s.text_call;
        s.text_call = if (s.text_loop != null and c.through == null and c.func < s.plan.module.functionCount() and
            !s.plan.module.functionAt(c.func).iterator) id else null;
        defer s.text_call = outer_call;
        for (c.args, 0..) |arg, i| {
            const ordinal: u32 = @intCast(i);
            const row = s.cursor.body.boundaryAt(id, ordinal);
            try s.checkBoundary(id, row, .argument);
            const operand: F.OccId = @fromBackingInt(s.cursor.next);
            s.write_back_operand = if (row != null and row.?.write_back) row.?.input else null;
            try w.of(arg);
            s.write_back_operand = null;
            // A spawn's record supplies a retained owner's backing (see `spawn`).
            if (s.retainedTaskArgument(id, ordinal)) continue;
            if (indirect) |proto| {
                if (i < proto.formals.len) try s.argumentBacking(id, row, proto.formals[i], operand);
            } else if (c.through == null and c.func < s.plan.module.functionCount()) {
                const callee = s.plan.module.functionAt(c.func).*;
                const formals = if (callee.dispatch_signature) |sig| sig.formals.len else if (callee.body.facts) |facts| facts.template.signature.formals.len else 0;
                if (ordinal < formals) try s.argumentBacking(id, row, formalType(callee, c.formal(ordinal)).?, operand);
            }
        }
        if (c.through) |callee| try w.of(callee);
    }
};
