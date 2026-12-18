//! Syntax trees to the checked tree. Every rule of the language that can be broken at
//! compile time is enforced here or in the parser, with an error that names the fix.
//!
//! The modules of a package, and `std`'s, are checked together, as one table: what a module
//! declares is known by its module's path and its name, as `shop::money::Price` (see
//! `keyOf`), but for the package's root module, whose names are bare. A file names another
//! module's by the last name it imports it under, as `money::Price` (see `FileScope.lookup`),
//! and sees only what has `pub` (see `Checker.reaches`, `seesType`, `Checker.seesField`).
//!
//! A module is checked in two passes. The first reads every file's imports and every
//! declaration's header: it collects each struct, with its fields, each enum, with its
//! variants, and the signature of each function in the module into a table. The second
//! checks each body, of a function or a test, given only that table, its file's imports
//! and the one body. No body check reads another body, and each writes
//! its errors to a list of its own, so the bodies could be checked in any order or at once.
//!
//! A body also gives warnings, about code that compiles and is probably unfinished: a name
//! never read, a `var` that never changes, a line that can't be reached. They are kept only
//! if the body has no error, since an error may be what hides a use. What the module never
//! uses, a function or an import, is judged once every body is checked, and only if the
//! module has no error at all.
//!
//! A function neither a test nor `main` reaches, through the calls from their bodies, has
//! its body's errors marked `unreached`: a development build prints them as warnings, and
//! doesn't compile the function. Errors of the parse, the imports and pass 1 aren't marked,
//! since every body is checked against what they give, nor are those of a function that
//! gives a type an interface's function, which a table or an instance may call. A
//! development build compiles one only where a compiled body reaches its type: borrows it,
//! formats it, or holds a value of it (see `instantiate`), so a program pays only for the
//! `std` it reaches.
//!
//! Checker subjects are indexed in MAP.md; see README.md for the split-struct convention.

const parser = @import("parser.zig");
const wire = @import("checker/wire.zig");
const std = @import("std");
const Scratch = @import("scratch_arena.zig");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const c_names = @import("checker/c_names.zig");
const short_decl = @import("checker/short_decl.zig");
const go_forms = @import("checker/go_forms.zig");
const C = @import("checked.zig");
const lexer = @import("lexer.zig");
const instances = @import("instances.zig");
const Type = C.Type;
const BodyResult = @import("checker/declarations.zig").BodyResult;
const checkBody = @import("checker/declarations.zig").checkAndPublishBody;
const TypeWorkspace = @import("checker/type_job.zig").Workspace;
const twins = @import("checker/twins.zig");
const checkConstant = @import("checker/declarations.zig").checkConstant;
const checkImportCycles = @import("checker/declarations.zig").checkImportCycles;
const checkImports = @import("checker/declarations.zig").checkImports;
const checkName = @import("checker/declarations.zig").checkName;
const declarations = @import("checker/declarations.zig");
const collect = declarations.collect;
const exportConstants = @import("checker/exports.zig").constants;
const unusedStdFix = @import("checker/declarations.zig").unusedStdFix;
const Branches = @import("checker/flow.zig").Branches;
const Flow = @import("checker/flow.zig").Flow;
const Note = @import("checker/flow.zig").Note;
const Pass = @import("checker/flow.zig").Pass;
const Path = @import("checker/flow.zig").Path;
const State = @import("checker/flow.zig").State;
const endlessCalls = @import("checker/generics.zig").endlessCalls;
pub const GenericUse = @import("checker/generics.zig").GenericUse;
const instantiate = @import("checker/generics.zig").instantiate;
const floatConstantOf = @import("checker/habits/basics.zig").floatConstantOf;
const math_habits = @import("checker/habits/math.zig");
const headerOfFn = @import("checker/habits/io.zig").headerOfFn;
const headerOfTest = @import("checker/habits/io.zig").headerOfTest;
const isRandomModule = @import("checker/habits/io.zig").isRandomModule;
const isTestIoHabit = @import("checker/habits/io.zig").isTestIoHabit;
const test_io_fix = @import("checker/habits/io.zig").test_io_fix;
const randomName = @import("checker/habits/io.zig").randomName;
const streamHabit = @import("checker/habits/io.zig").streamHabit;
const isDraftHabit = @import("checker/habits/io.zig").isDraftHabit;
const draft_what = @import("checker/habits/io.zig").draft_what;
const renamedCryptoType = @import("checker/habits/crypto.zig").renamedType;
const movedX509Type = @import("checker/habits/crypto.zig").movedType;
const nearModuleTypes = @import("checker/habits/types.zig").nearModuleTypes;
const stdTypeFix = @import("checker/habits/types.zig").stdTypeFix;
const isPlainIn = @import("checker/helpers.zig").isPlainIn;
const isOneOf = @import("checker/helpers.zig").isOneOf;
const handlePointer = @import("checker/helpers.zig").handlePointer;
const viewCopiesIn = @import("checker/helpers.zig").viewCopiesIn;
const isNameByte = @import("checker/helpers.zig").isNameByte;
const missing_std_message = @import("checker/helpers.zig").missing_std_message;
const Nearest = @import("checker/helpers.zig").Nearest;
const Leave = @import("checker/match.zig").Leave;
const fallOff = @import("checker/match.zig").fallOff;
const leaves = @import("checker/match.zig").leaves;
const stmtStart = @import("checker/match.zig").stmtStart;
const ErrorLines = @import("checker/tables.zig").ErrorLines;
const FileScope = @import("checker/tables.zig").FileScope;
const ModuleSet = @import("checker/tables.zig").ModuleSet;
const Modules = @import("checker/tables.zig").Modules;
const Capability = @import("checker/types.zig").Capability;
const Signature = @import("checker/tables.zig").Signature;
const Table = @import("checker/tables.zig").Table;
const cModule = @import("checker/tables.zig").cModule;
const checkedFields = @import("checker/tables.zig").checkedFields;
const checkedFunc = @import("checker/tables.zig").checkedFunc;
const declModules = @import("checker/tables.zig").declModules;
pub const hasError = @import("checker/tables.zig").hasError;
const lastName = @import("checker/tables.zig").lastName;
const qualifiedBy = @import("checker/tables.zig").qualifiedBy;
const TypeInfo = @import("checker/types.zig").TypeInfo;
const namedIn = @import("checker/types.zig").namedIn;
const ownName = @import("checker/written_types.zig").ownName;
const TaskBorrow = @import("checker/views.zig").TaskBorrow;
const Within = @import("checker/views.zig").Within;
const sameWithin = @import("checker/views.zig").sameWithin;
const builtinPath = @import("checker/written_types.zig").builtinPath;
const typeHabit = @import("checker/written_types.zig").typeHabit;
const structExample = @import("checker/written_types.zig").structExample;
const typeArity = @import("checker/written_types.zig").typeArity;
const otherModuleType = @import("checker/written_types.zig").otherModuleType;

test {
    _ = @import("checker/std_prefix_rows.zig");
    _ = @import("checker/body_receipt.zig");
    _ = @import("checker/tables.zig");
    _ = @import("checker/iterators.zig");
    _ = @import("checker/twins.zig");
    _ = @import("checker/types.zig");
    _ = @import("checker/type_job.zig");
    _ = @import("facts_census.zig");
    _ = @import("checker/facts.zig");
    _ = @import("checker/declarations.zig");
    _ = @import("checker/written_types.zig");
    _ = @import("checker/interfaces.zig");
    _ = @import("checker/generics.zig");
    _ = @import("checker/moves.zig");
    _ = @import("checker/flow.zig");
    _ = @import("checker/statements.zig");
    _ = @import("checker/concurrency.zig");
    _ = @import("checker/calls.zig");
    _ = @import("checker/pointers.zig");
    _ = @import("checker/exports.zig");
    _ = @import("checker/c_names.zig");
    _ = @import("checker/c_structs.zig");
    _ = @import("checker/c_borrow.zig");
    _ = @import("checker/c_callbacks.zig");
    _ = @import("checker/fn_pointers.zig");
    _ = @import("checker/views.zig");
    _ = @import("checker/places.zig");
    _ = @import("checker/members.zig");
    _ = @import("checker/functions.zig");
    _ = @import("checker/held.zig");
    _ = @import("checker/exprs.zig");
    _ = @import("checker/match.zig");
    _ = @import("checker/loops.zig");
    _ = @import("checker/operators.zig");
    _ = @import("checker/floats.zig");
    _ = @import("checker/numeric.zig");
    _ = @import("checker/vectors.zig");
    _ = @import("checker/format.zig");
    _ = @import("checker/helpers.zig");
    _ = @import("checker/habits.zig");
    _ = @import("checker/habits/basics.zig");
    _ = @import("checker/habits/concurrency.zig");
    _ = @import("checker/habits/io.zig");
    _ = @import("checker/habits/net.zig");
    _ = @import("checker/habits/paths.zig");
    _ = @import("checker/habits/time.zig");
    _ = @import("checker/habits/containers.zig");
    _ = @import("checker/habits/strings.zig");
    _ = @import("checker/habits/pointers.zig");
    _ = @import("checker/habits/types.zig");
    _ = @import("checker/habits/math.zig");
    _ = @import("checker/habits/simd.zig");
}

pub const kernel_replay = @import("checker/kernel_replay.zig");

pub const Unit = struct {
    src: *const diag.Source,
    file: ast.File,
    /// Its package's `c.h`, which `import c` binds: null when the file doesn't import `c`.
    c: ?*C.Header = null,
    /// Where the types its `let`s and `var`s don't show are recorded: null for a file the
    /// build doesn't write (`checker/typed_locals.zig`).
    typed: ?*Typed = null,
};

pub const Typed = @import("checker/typed_locals.zig").Typed;

pub fn report(diags: *diag.List, src: *const diag.Source, offset: u32, name: []const u8, message: []const u8, fix: ?[]const u8) !void {
    try diags.add(src, offset, name, message, fix);
}

pub fn missingBuiltin(diags: *diag.List, src: *const diag.Source, at: u32, name: []const u8) !void {
    try report(diags, src, at, "missing-builtin", try diags.print("`std` is missing `{s}`, which this compiler requires", .{name}), "restore the declaration in `std` or use the standard library that comes with this compiler");
}

test "a replacement std missing a required field names the declaration" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base =
        \\pub struct Slice<T> { items: Ptr<T>, count: usize }
        \\pub struct List<T> { items: Ptr<T>, count: usize, capacity: usize, gap: usize }
        \\pub struct Duration { stub: usize }
        \\pub struct Capability { stub: usize }
        \\pub struct IoError { stub: usize }
        \\
    ;
    for ([_]struct { text: []const u8, name: []const u8 }{
        .{ .text = try std.mem.replaceOwned(u8, a, base, "gap: usize", "gap: usize, extra: usize"), .name = "List" },
        .{ .text = try std.mem.replaceOwned(u8, a, base, "count:", "length:"), .name = "std::Slice.count" },
        .{ .text = try std.mem.replaceOwned(u8, a, base, "Ptr<T>", "usize"), .name = "std::Slice.items: Ptr<T>" },
        .{ .text = base ++ "pub struct Map<K, V> { entries: List<V> }\n", .name = "Map.list" },
        .{ .text = base ++
            \\pub struct HandleMap<T> { slots: List<HandleEntry<T>>, used: usize }
            \\pub struct HandleEntry<T> { handle: Handle<T>, value: T }
            \\pub struct Handle<T> { index: u32 }
        , .name = "std::Handle.generation" },
    }) |case| {
        var lib = try diag.Source.init(a, "std/slice.kova", case.text);
        lib.in_std = true;
        lib.root = false;
        lib.module = "std";
        var diags: diag.List = .{ .arena = a };
        const units = [_]Unit{.{ .src = &lib, .file = try parser.parseStd(a, &lib, &diags) }};
        _ = try check(a, &units, &.{"std"}, &diags, .{ .purpose = .complete, .require_std = true }, "");
        try std.testing.expectEqual(1, diags.items.items.len);
        const d = diags.items.items[0];
        try std.testing.expectEqualStrings("missing-builtin", d.name);
        try std.testing.expect(std.mem.indexOf(u8, d.message, try diags.print("`{s}`", .{case.name})) != null);
        try std.testing.expect(std.mem.endsWith(u8, d.fix.?, "or use the standard library that comes with this compiler"));
    }
}

test "a replacement std missing a required type or method names the declaration" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try diag.Source.init(a, "calls.kova",
        \\import std
        \\pub fn read(bytes: []u8) i16 { return i16.from_big_endian(bytes) }
        \\pub fn parse(text: String) ?u32 { return u32.parse(text) }
        \\pub fn narrow(x: f64) ?f32 { return f32.checked(x) }
        \\pub fn duplicate(bytes: []u8) usize { return bytes.clone().len() }
        \\pub fn work(io: std::Io) { let cpu = io.cpu() }
    );
    var lib = try diag.Source.init(a, "std/slice.kova",
        \\pub struct Io { stub: Ptr<u8> }
        \\pub struct Slice<T> { items: Ptr<T>, count: usize }
    );
    lib.in_std = true;
    lib.root = false;
    lib.module = "std";
    for ([_]bool{ true, false }) |require_std| {
        var diags: diag.List = .{ .arena = a };
        const units = [_]Unit{
            .{ .src = &src, .file = try parser.parse(a, &src, &diags) },
            .{ .src = &lib, .file = try parser.parseStd(a, &lib, &diags) },
        };
        _ = try check(a, &units, &.{"std"}, &diags, .{ .purpose = .errors, .require_std = require_std }, "");
        const required: []const []const u8 = if (require_std) &.{"`List`"} else &.{ "`u16.from_big_endian`", "`u32.parse`", "`f32.checked`", "`[]u8.clone`", "`std::Io.cpu`" };
        try std.testing.expectEqual(required.len, diags.items.items.len);
        for (diags.items.items, required) |d, name| {
            try std.testing.expectEqualStrings("missing-builtin", d.name);
            try std.testing.expect(std.mem.indexOf(u8, d.message, name) != null);
        }
    }
}

/// Whether code `text` is an operation outside any brackets or string, as `a +% b`.
fn hasOperator(text: []const u8) bool {
    var scan: OperatorScan = .{};
    return scan.next(text) orelse false;
}

/// `hasOperator` of `before`, `kept` and `after` one after another, where `keeps`: code
/// kept from the file is an expression, so inside brackets it is read as no operator and
/// is not read at all.
fn writesOperator(before: []const u8, kept: []const u8, keeps: bool, after: []const u8) bool {
    var scan: OperatorScan = .{};
    if (scan.next(before)) |found| return found;
    if (keeps and scan.depth == 0) if (scan.next(kept)) |found| return found;
    return scan.next(after) orelse false;
}

/// `hasOperator` over code read in parts: whether a part shows an operator outside any
/// brackets (true) or a string it leaves open (false), or neither yet (null).
const OperatorScan = struct {
    depth: usize = 0,
    /// The part before ended in a space outside any brackets.
    space: bool = false,

    fn next(s: *OperatorScan, text: []const u8) ?bool {
        const operators = "+-*/%<>=!&|^";
        if (s.space and s.depth == 0 and text.len > 0 and std.mem.indexOfScalar(u8, operators, text[0]) != null) return true;
        s.space = false;
        var k: usize = 0;
        while (k < text.len) : (k += 1) {
            switch (text[k]) {
                '"' => k = (lexer.stringEnd(text, k) orelse return false) - 1,
                '(', '[', '{' => s.depth += 1,
                ')', ']', '}' => s.depth -|= 1,
                ' ' => if (s.depth == 0) {
                    if (k + 1 == text.len) {
                        s.space = true;
                    } else if (std.mem.indexOfScalar(u8, operators, text[k + 1]) != null) return true;
                },
                else => {},
            }
        }
        return null;
    }
};

/// Whether code that ends in `before` leaves an operand next: it ends in an operator, but
/// `=` or another assignment.
fn afterOperator(before: []const u8) bool {
    if (before.len == 0 or std.mem.endsWith(u8, before, "=>")) return false;
    const last = before[before.len - 1];
    if (last == '=') {
        const prev = if (before.len > 1) before[before.len - 2] else ' ';
        const prev2 = if (before.len > 2) before[before.len - 3] else ' ';
        return prev == '=' or prev == '!' or ((prev == '<' or prev == '>') and prev2 != prev);
    }
    return std.mem.endsWith(u8, before, "??") or std.mem.indexOfScalar(u8, "!~+-*/%<>&|^", last) != null;
}

/// Whether an operand between `before` and `after` stands beside a bitwise operator, which
/// takes an arithmetic one beside it only in parentheses (`mixed-bitwise`): `m & (n * n)`.
fn bitwiseBeside(before: []const u8, after: []const u8) bool {
    const n = before.len;
    if (n > 0) {
        const last = before[n - 1];
        const prev: u8 = if (n > 1) before[n - 2] else ' ';
        if (last == '^' or last == '~' or (last == '&' and prev != '&') or (last == '|' and prev != '|')) return true;
        if ((last == '<' or last == '>') and prev == last) return true;
    }
    if (after.len > 0) {
        const next: u8 = if (after.len > 1) after[1] else ' ';
        if (after[0] == '^' or (after[0] == '&' and next != '&') or (after[0] == '|' and next != '|')) return true;
        if ((after[0] == '<' or after[0] == '>') and next == after[0]) return true;
    }
    return false;
}

/// Whether code that starts with `after`, after an operand, applies an operator to it.
fn beforeOperator(after: []const u8) bool {
    // A comment after the edit, `// …`, is no operator.
    if (after.len == 0 or std.mem.startsWith(u8, after, "//")) return false;
    if (after[0] == '=') return after.len > 1 and after[1] == '=';
    return std.mem.indexOfScalar(u8, ".[?+-*/%<>&|^!", after[0]) != null;
}

/// Which bodies a check validates, independently of whether it emits a module.
pub const Purpose = enum {
    /// Stop at the first error: an input with one is checked again for its errors alone
    /// (`driver/diagnose.zig`). A body of `std` is checked only where it is reached
    /// (`Unchecked`), as `std` is free of errors
    /// (`driver/std_units.zig`'s test "std's own source …"): a build pays for the functions of `std` it
    /// reaches, not for the modules.
    fast,
    /// Check all bodies in the selected modules, without stopping at errors.
    complete,
    /// Report every error with all of `std` in scope. A body of `std` is checked only where
    /// an instance is made of it or a `#c` mark needs its calls (`Unchecked`). Where
    /// `std`'s own source has one, as while it is changed, a check of the modules the build
    /// reaches finds it (`driver/diagnose.zig`).
    errors,
};

/// A body, by where its warnings are in `diags`, what it calls and its parameters.
const Warned = struct { src: *const diag.Source, params: []const ast.Param, calls: []const u32, warnings: [2]usize };

/// Drops the warning that a body's `io` or `cpu` is never read where a function it calls
/// lacks that capability, itself or through what it calls: the fix of the lack passes the
/// body's own (`habits/io.zig`, `missingCapability`), which the warning would have it remove.
fn unusedForLack(arena: Allocator, table: *const Table, diags: *diag.List, lacks: []std.EnumSet(Capability), fn_calls: []const []const u32, bodies: []const Warned) !void {
    for (lacks[table.written.start..]) |l| {
        if (l.count() > 0) break;
    } else return;
    // A function that calls one lacking a capability lacks it too, unless it takes it.
    var changed = true;
    while (changed) {
        changed = false;
        for (lacks[table.written.start..], fn_calls, table.localSigs()) |*l, calls, sig| for (calls) |j| {
            var more = lacks[j].differenceWith(l.*);
            for (sig.params) |p| if (table.list.capability(p.type)) |k| more.remove(k);
            if (more.count() == 0) continue;
            l.setUnion(more);
            changed = true;
        };
    }
    const dropped = try arena.alloc(bool, diags.items.items.len);
    @memset(dropped, false);
    for (bodies) |b| {
        var needed: std.EnumSet(Capability) = .empty;
        for (b.calls) |j| needed.setUnion(lacks[j]);
        for (b.params) |p| if (std.meta.stringToEnum(Capability, p.name.text)) |k| if (needed.contains(k)) {
            const at = b.src.lineCol(p.name.start);
            for (diags.items.items[b.warnings[0]..b.warnings[1]], b.warnings[0]..) |d, i| {
                if (d.line == at.line and d.col == at.col and std.mem.eql(u8, d.name, "unused-parameter")) dropped[i] = true;
            }
        };
    }
    var kept: usize = 0;
    for (diags.items.items, dropped) |d, drop| if (!drop) {
        diags.items.items[kept] = d;
        kept += 1;
    };
    diags.items.shrinkRetainingCapacity(kept);
}

/// Deferred bodies, by signature index. A fast check demands `std` bodies as they are
/// reached. Both fast and error-only checks also demand them for generic instances
/// and to judge `#c` marks, even when the body won't be compiled.
pub const Unchecked = struct {
    linked: ?[]const ?@import("std_pack.zig").Record = null,
    pack: ?*const @import("std_pack.zig").Installed = null,
    arena: Allocator,
    body_scratch: *Scratch,
    facts_rows: @import("checker/facts.zig").Rows = .{},
    type_workspace: TypeWorkspace = .{},
    diags: *diag.List,
    table: *const Table,
    bodies: []?Body,
    /// `Purpose.errors` doesn't need `std` bodies for code generation.
    errors_only: bool,
    /// By index in the table, whether the body of each function was checked with an error:
    /// one of its own, which a body recovers from by leaving out what it couldn't check, as a
    /// call; or one before the bodies, a parse's, an import's or a declaration's, which may
    /// take away what a clean body reaches, as a type's `cleanup`. `test_erred`: each test's.
    erred: []bool,
    test_erred: []bool,

    /// Typed uses in bodies checked by the endless-call checkpoint, by signature index.
    generic_uses: [][]const GenericUse,
    written_source: ?[]const u8 = null,
    library: ?StdPrefix = null,
    loaded: std.DynamicBitSetUnmanaged = .{},

    /// `decl` null: a body the compiler writes (`Signature.written`), in `file`'s names.
    pub const Body = struct { file: *const FileScope, decl: ?ast.Fn };

    pub fn pending(u: *const Unchecked, i: u32) bool {
        if (i < u.table.written.start) {
            const p = u.library.?;
            return !u.loaded.isSet(i) and p.present[i] != 0;
        }
        const k = i - u.table.written.start;
        return k < u.bodies.len and u.bodies[k] != null;
    }

    /// An instance (past the table's functions) records its own errors during validation.
    pub fn unknown(u: *const Unchecked, i: u32) bool {
        return u.pending(i) or (i < u.erred.len and u.erred[i]);
    }

    /// The calling convention needs the specialized boundary, not the
    /// implementation. Type indices always come from this check's signature.
    pub fn link(u: *Unchecked, f: *C.Function, record: @import("std_pack.zig").Record, i: u32, args: []const Type) !void {
        const F = @import("checked.zig").facts;
        const sig = u.table.sigAt(i);
        const locals = if (args.len == 0 and i >= u.table.written.start) f.body.locals else try paramLocals(u.arena, sig.*);
        const values = try u.arena.alloc(F.ValueRow, locals.len);
        for (locals, values, record.modes[1..]) |*l, *v, mode| {
            if (args.len != 0) l.type = try u.table.list.subst(l.type, sig.type_params, args);
            v.* = .{ .source = l.type, .mode = @fromBackingInt(mode) };
        }
        f.pack_flags = record.flags;
        f.body = .{ .locals = locals, .stmts = &.{}, .facts = try F.boundary(u.arena, .{ .ordinal = @intCast(i) }, values, .{
            .formals = .{ .len = f.params },
            .in_formal = sig.view,
            .result = .{ .source = f.ret orelse .void, .mode = @fromBackingInt(record.modes[0]) },
            .result_role = if (f.iterator) .yielded else .returned,
        }) };
    }

    /// Checks the body of function `i` into `functions`, if it is still unchecked, and gives
    /// what it calls (none where it was checked already).
    pub fn check(u: *Unchecked, functions: *C.Functions, i: u32) ![]const u32 {
        if (!u.pending(i)) return &.{};
        const first = u.table.written.start;
        const f_out = try functions.edit(u.arena, i);
        if (i < first) u.loaded.set(i);
        const hit = if (u.linked) |records| records[i] else if (u.pack != null and i < u.table.written.start) blk: {
            const sig = u.table.sigAt(i);
            break :blk if (sig.type_params.len == 0 and sig.kind == .declared and sig.operator == null) u.pack.?.function(C.functionRow(functions, i).identity) else null;
        } else null;
        if (hit) |record| {
            if (i >= first) u.bodies[i - first] = null;
            try u.link(f_out, record, i, &.{});
            if (u.table.receipt) |l| try l.status(u.table, .{ .ordinal = @intCast(i) }, null, .linked);
            return &.{};
        }
        // Materializing a deferred template (including generating a wire
        // body) belongs to its own key, not to the caller that demanded it.
        const observation = try @import("result_hashes.zig").watch(.{ .function = i }, "deferred");
        defer if (observation) |watcher| watcher.end();
        if (i < first) return u.library.?.template(i).load(u, f_out, i);
        const b = u.bodies[i - first].?;
        u.bodies[i - first] = null;
        u.written_source = null;
        // A body left empty, below, is unknown too.
        const was = u.erred[i];
        const errors = u.diags.items.items.len;
        u.erred[i] = true;
        // A module of `std` the build doesn't reach has no `c.h` here (`driver/std_units.zig`'s
        // `StdUnits.with_c`): an instance only a type of the build's makes is of a module it
        // reaches, as a body calls only what its file imports, but for a call through an
        // import its file lacks, as `math::max(a, b)` with no `import std::math`, which
        // `calls.pathModule` reports and still gives. That build has its error, and `std`'s
        // body has none: it is left unchecked.
        if (b.file.rejectedImport("c") != null) {
            if (std.debug.runtime_safety and !hasError(u.diags.items.items))
                @panic("a check reached a function of a module of `std` the build doesn't reach, whose `c.h` it didn't read");
            return &.{};
        }
        const sig = u.table.sigAt(i);
        var written_file: FileScope = undefined;
        const file = if (b.decl == null) blk: {
            written_file = try wire.fileOf(u.arena, u.table, i, b.file) orelse return &.{};
            u.written_source = written_file.src.text;
            if (@import("result_hashes.zig").active) |dump| dump.keys.?.written(i, written_file.src.text);
            break :blk &written_file;
        } else b.file;
        const f = b.decl orelse parsed: {
            const before = u.diags.items.items.len;
            const tree = parser.parse(u.arena, file.src, u.diags) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return &.{},
            };
            if (u.diags.items.items.len > before) return &.{};
            // What the compiler wrote is one function: anything else is its bug, which
            // `wire.provenance` reports as it does an error in it.
            if (tree.decls.len != 1 or tree.decls[0] != .func) {
                const what = if (tree.decls.len == 1) "a declaration other than a function" else try u.diags.print("{d} declarations, not one function", .{tree.decls.len});
                try u.diags.add(file.src, 0, "written-bug", try u.diags.print("what was written is {s}", .{what}), null);
                return &.{};
            }
            break :parsed tree.decls[0].func;
        };
        if (f.body_incomplete) return &.{};
        var warnings: diag.List = .{ .arena = u.arena };
        const result = try checkBody(u.arena, u.body_scratch, &u.type_workspace, &u.facts_rows, u.diags, &warnings, file, u.table, .{ .ordinal = @intCast(i) }, sig, f.params, null, f.body, f.end, f.start, f.end, f.pending, headerOfFn(file.src.text, f)) orelse return &.{};
        f_out.body = result.body;
        u.generic_uses[i - first] = result.generic_uses;
        // A twin's body is its `.` function's, which gives the warnings.
        if (!sig.twin) try u.diags.items.appendSlice(u.arena, warnings.items.items);
        u.erred[i] = was or hasError(u.diags.items.items[errors..]);
        return result.calls;
    }
};

const std_prefix = @import("checker/std_prefix.zig");
pub const StdPrefix = std_prefix.Prefix;

/// Null where the library's declarations have an error, reported to `diags`.
pub fn prepareStd(arena: Allocator, input: []const Unit, std_modules: []const []const u8, target: @import("target.zig").Target, diags: *diag.List) !?StdPrefix {
    const hashes = @import("result_hashes.zig");
    const active = hashes.active;
    hashes.active = null;
    defer hashes.active = active;
    var result: ?StdPrefix = null;
    _ = try checkImpl(arena, input, std_modules, diags, .{ .purpose = .fast, .require_std = true, .emit = true, .export_facts = true, .target = target }, "", &result);
    return result;
}

pub const DeclarationRows = struct {
    context: *anyopaque,
    ready: *const fn (*anyopaque, *Table) anyerror!void,
};

pub const CheckOptions = struct {
    declarations: ?DeclarationRows = null,
    packages: @import("checker/tables.zig").PackageRows = .{},
    /// Whole embedded library, separate from the package. Only link inputs
    /// are selected by module demand; it never filters the declaration rows.
    std_prefix: ?StdPrefix = null,
    std_link: []const []const u8 = &.{},
    pack: ?*const @import("std_pack.zig").Installed = null,
    std_roots: ?*C.StdRoots = null,
    export_facts: bool = false,
    facts_census: ?*@import("facts_census.zig").Census = null,
    purpose: Purpose,
    /// Require the types the compiler builds on. Isolated checks can supply a partial std.
    require_std: bool = false,
    /// The entry points being checked: a command treats src/ as a library, and
    /// a test does not reach a command's main just because it is in scope.
    main_roots: enum { all, root, commands, none } = .all,
    /// Validate what unreached functions would need for C, as in a release build.
    every: bool = false,
    /// Build a checked module for lowering, in addition to validating the input.
    emit: bool = false,
    /// What the check is for; the host's unless the command names another.
    target: @import("target.zig").Target = @import("host/target.zig").target,
};

/// One `serialize` or `deserialize` method attached to a non-`std` type, found by Pass 1
/// (`writtenMethods`) for `kova doc --src`.
pub const WrittenMethod = struct {
    /// Module path as `src.module` gives it (empty for a standalone file).
    module: []const u8,
    /// Unqualified type name (e.g. `Order`, `Page`).
    type_name: []const u8,
    /// Method name (`serialize` or `deserialize`).
    method: []const u8,
    /// Source file and line of the type (for written) or function (for hand-written).
    src: *const diag.Source,
    line: u32,
    /// Public visibility of the type (and method, when hand-written).
    public: bool,
    /// True if the compiler writes this function; false if declared by hand on the type.
    written: bool,
    /// True if the type's marks or field types had an error so no body can be written.
    erred: bool,
    /// Generated Kova source from `wire.source` (empty when `erred` or `!written`).
    source: []const u8,
    /// Declaration span and marks in `src.text`: the type for a written method, the function otherwise.
    decl_start: u32,
    decl_end: u32,
    decl_marks: []const ast.Mark,

    pub fn declarationError(m: WrittenMethod, d: diag.Diagnostic) bool {
        if (d.warning or !std.mem.eql(u8, d.file, m.src.name)) return false;
        const start = if (m.decl_marks.len == 0) m.decl_start else @min(m.decl_start, m.decl_marks[0].start);
        return d.line >= m.src.lineCol(start).line and d.line <= m.src.lineCol(m.decl_end).line;
    }
};

/// Runs Pass 1 (imports, types, signatures, constants, field defaults, and `wire.validate`)
/// without checking function bodies, and returns every non-`std` `serialize` or `deserialize`
/// method on a type named `type_name` matching `method`. Compiler-written methods get their
/// generated Kova source via `wire.fileOf` / `wire.source`, whether reached by a build or not.
pub fn writtenMethods(
    arena: Allocator,
    input: []const Unit,
    std_modules: []const []const u8,
    packages: @import("checker/tables.zig").PackageRows,
    diags: *diag.List,
    type_name: []const u8,
    method: []const u8,
) ![]const WrittenMethod {
    if (input.len == 0) return &.{};
    const pass = try passOne(arena, input, std_modules, diags, .{ .purpose = .complete, .require_std = true, .packages = packages }, null) orelse return &.{};
    const table = &pass.table;
    defer pass.deinit();
    const files = table.list.files;
    const units = table.units;

    var out: std.ArrayList(WrittenMethod) = .empty;
    for (table.localSigs(), table.written.start..) |sig, idx| {
        if (sig.src.in_std or sig.twin) continue;
        if (!std.mem.eql(u8, sig.short, method)) continue;
        const owner = sig.owner orelse continue;
        const info = table.typeAt(owner).*;
        const declared = info.declared_name orelse continue;
        if (!std.mem.eql(u8, declared, type_name)) continue;
        if (sig.written) {
            const file = for (files) |*f| {
                if (f.src == info.src) break f;
            } else continue;
            const start, const end = switch (info.wire.?.decl.*) {
                .@"struct" => |d| .{ if (d.marks.len == 0) d.start else d.marks[0].start, d.end },
                .@"enum" => |d| .{ if (d.key) |key| key.start else d.start, d.end },
                else => unreachable,
            };
            var found: WrittenMethod = .{
                .module = info.src.module,
                .type_name = declared,
                .method = sig.short,
                .src = info.src,
                .line = info.line,
                .public = info.public,
                .written = true,
                .erred = info.wire.?.erred,
                .source = "",
                .decl_start = start,
                .decl_end = end,
                .decl_marks = &.{},
            };
            for (diags.items.items) |d| {
                if (found.declarationError(d)) {
                    found.erred = true;
                    break;
                }
            }
            if (!found.erred) {
                const wf = (try wire.fileOf(arena, table, @intCast(idx), file)).?;
                found.source = wf.src.text;
            }
            try out.append(arena, found);
        } else if (sig.kind == .declared) {
            var decl_start: u32 = sig.name_start;
            var decl_end: u32 = sig.name_start;
            var decl_marks: []const ast.Mark = &.{};
            for (units) |u| {
                if (u.src != sig.src) continue;
                for (u.file.decls) |d| if (d == .func and d.func.name.start == sig.name_start) {
                    decl_start = d.func.start;
                    decl_end = d.func.end;
                    decl_marks = d.func.marks;
                    break;
                };
                break;
            }
            try out.append(arena, .{
                .module = info.src.module,
                .type_name = declared,
                .method = sig.short,
                .src = sig.src,
                .line = sig.line,
                .public = ast.functionIsPublic(sig.public, info.public),
                .written = false,
                .erred = false,
                .source = "",
                .decl_start = decl_start,
                .decl_end = decl_end,
                .decl_marks = decl_marks,
            });
        }
    }
    return out.items;
}

/// Resolve one side without running any body or publishing a cache result.
pub fn passOne(arena: Allocator, input: []const Unit, std_modules: []const []const u8, diags: *diag.List, options: CheckOptions, prefix: ?*const Table) !?*declarations.Collected {
    const start = diags.items.items.len;
    const modules = try arena.create(Modules);
    modules.* = try .of(arena, std_modules, input, options.packages);
    const files = try arena.alloc(FileScope, input.len);
    // Import repairs may name a declaration in either set of files.
    const library = if (prefix) |base| base.import_members else null;
    for (input, files) |unit, *file| file.* = try checkImports(arena, input, library, unit, modules, diags);
    for (input, files) |unit, *file| try c_names.literals(arena, file, unit.file);
    try checkImportCycles(arena, input, files, modules, diags);
    const units = try twins.expand(arena, input, diags);
    const pass = try arena.create(declarations.Collected);
    pass.* = try collect(arena, units, files, diags, options, prefix) orelse return null;
    errdefer pass.deinit();
    const table = &pass.table;
    try declarations.checkCastTargets(table, input, files, diags, start);
    table.export_facts = options.export_facts or options.facts_census != null;
    table.facts_census = options.facts_census;
    try table.indexAttached(arena);
    const first = if (prefix) |base| base.consts.count() else 0;
    for (first..table.consts.count()) |k| try checkConstant(arena, diags, table, @intCast(k));
    try @import("checker/field_defaults.zig").checkDeclarations(table);
    return pass;
}

/// Checks a module: all its files together. Errors go to `diags`; return a module only
/// for emission. `library`: the name of the
/// directory checked, which names the library of one with no `kova.toml` (see
/// `exports.constants`). `std_modules`: the path of each module of `std`'s source, whether
/// `units` holds its files or not, as a build holds only those of `std` it reaches. A check
/// rewrites the trees of `units` and adds to their `c.h`s (`C.Header.used`): a second
/// check is of units of its own.
pub fn check(arena: Allocator, input: []const Unit, std_modules: []const []const u8, diags: *diag.List, options: CheckOptions, library: []const u8) !?C.Module {
    return checkImpl(arena, input, std_modules, diags, options, library, null);
}

fn checkImpl(arena: Allocator, input: []const Unit, std_modules: []const []const u8, diags: *diag.List, options: CheckOptions, library: []const u8, producing: ?*?StdPrefix) !?C.Module {
    if (options.facts_census) |count| count.begin(arena);
    defer if (options.facts_census) |count| count.end();
    const purpose = options.purpose;
    const start = diags.items.items.len;
    defer if (start > 0) @import("checker/match.zig").applyIfLetEdits(input, diags.items.items[0..start]);
    const prefix = options.std_prefix;
    const collected = try passOne(arena, input, std_modules, diags, options, if (prefix) |p| p.table else null) orelse return null;
    defer collected.deinit();
    const table = &collected.table;
    if (options.declarations) |rows| try rows.ready(rows.context, table);
    const units = table.units;
    const files = table.list.files;
    const kernel = @import("checker/kernel_trace.zig");
    const recording = if (kernel.enabled) start: {
        const trace = kernel.active orelse break :start null;
        break :start if (producing == null and trace.begin(table, files)) trace else null;
    } else null;
    defer if (kernel.enabled) if (recording) |trace| trace.end();
    if (@import("checker/body_receipt.zig").active) |d| if (producing == null) {
        collected.table.receipt = try d.begin(table, units, options);
    };
    const type_used = table.type_used;
    const export_consts = try exportConstants(arena, diags, table.list, table.consts, library);
    const const_used = try arena.alloc(bool, table.consts.count());
    for (const_used[table.consts.frozen.len..], table.consts.local()) |*u, ct| u.* = ct.used;
    if (purpose == .fast and hasError(diags.items.items[start..])) return null;

    // Resolve plain archive names before deriving any per-body keys. Keep
    // generic templates deferred: one use may hit and the next may miss.
    const pack = if (purpose == .fast and options.emit and for (table.exports) |ex| {
        if (ex.info.header) break false;
    } else true) options.pack else null;
    const linked = if (prefix != null) null else if (pack) |lib| blk: {
        const rows = try arena.alloc(?@import("std_pack.zig").Record, table.sigCount());
        for (table.localSigs(), rows) |sig, *row| {
            // Operators still need their graphs for development inlining.
            row.* = if (sig.src.in_std and sig.type_params.len == 0 and sig.kind == .declared and sig.operator == null)
                lib.function(try body_identity.function(arena, table.types(), &table.list.packages, sig, runtimeBody(sig.src, sig) != null))
            else
                null;
        }
        break :blk rows;
    } else null;
    const audit = @import("result_hashes.zig").active;
    const CheckCache = @import("checker/check_cache.zig").Cache;
    if (audit) |dump| {
        try dump.begin(arena, table, units, files[0..input.len], options, linked);
        dump.cache = null;
        if (purpose == .fast and options.facts_census == null and !hasError(diags.items.items)) if (dump.store_handle) |db| {
            const cache = try arena.create(CheckCache);
            try cache.init(arena, db, &dump.keys.?, options.emit, dump.world, dump.local, dump.carried, dump.audit);
            dump.cache = cache;
            if (collected.table.receipt) |l| l.cache_world = if (dump.world) |w| w.describe() else "store";
        };
    }

    defer if (audit) |dump| {
        if (dump.cache) |cache| cache.temporary.deinit();
    };

    // Pass 2: the bodies.
    // `std`'s bodies wait until they are reached (`Unchecked`).
    const lazy = purpose == .fast;
    var body_scratch: Scratch = .{};
    defer body_scratch.deinit();
    // A body the compiler writes is written and checked where a build first reaches it.
    const writes = for (table.localSigs()) |sig| {
        if (sig.written) break true;
    } else false;
    const later_on = purpose == .errors or lazy or writes or prefix != null;
    const first = table.written.start;
    const generic_uses = try arena.alloc([]const GenericUse, table.sigCount() - first);
    @memset(generic_uses, &.{});
    var later: Unchecked = .{ .library = prefix, .loaded = try std.DynamicBitSetUnmanaged.initEmpty(arena, first), .pack = pack, .linked = linked, .generic_uses = generic_uses, .arena = arena, .body_scratch = &body_scratch, .diags = diags, .table = table, .bodies = if (later_on) try arena.alloc(?Unchecked.Body, table.sigCount() - first) else &.{}, .errors_only = purpose == .errors, .erred = try arena.alloc(bool, table.sigCount()), .test_erred = try arena.alloc(bool, table.test_io.len) };
    defer later.type_workspace.deinit();
    defer later.facts_rows.deinit();
    @memset(later.bodies, null);
    const declarations_erred = hasError(diags.items.items);
    @memset(later.erred, declarations_erred);
    @memset(later.test_erred, declarations_erred);
    var functions: C.Functions = .{ .frozen = if (prefix) |p| p.stubs else .{} };
    try functions.local.resize(arena, table.sigCount() - first);
    var tests: std.ArrayList(C.Test) = .empty;
    var next_fn: u32 = 0;
    // Whether a body other than the function's own calls it, and whether its own does.
    const called = try arena.alloc(bool, table.sigCount());
    const calls_itself = try arena.alloc(bool, table.sigCount());
    @memset(called, false);
    @memset(calls_itself, false);
    // What each function's body calls, and where its errors are in `diags`.
    const fn_calls = try arena.alloc([]const u32, table.sigCount() - first);
    const fn_errors = try arena.alloc([2]usize, table.sigCount() - first);
    @memset(fn_calls, &.{});
    @memset(fn_errors, .{ 0, 0 });
    // A function that gives a type an interface's function is called through a table or an
    // instance, which no body shows, so it counts as called.
    var roots: std.ArrayList(u32) = .empty;
    for (table.implementing) |i| called[i] = true;
    // Start-up calls `main`, and C each `export fn`; one of a test file only through a
    // pointer a test hands C, so only where a test names it.
    var entry: ?u32 = null;
    for (table.localSigs(), table.written.start..) |sig, i| {
        if (!sig.is_main) continue;
        called[i] = true;
        if (!switch (options.main_roots) {
            .all => true,
            .root => sig.src.root,
            .commands => sig.src.isProgram(),
            .none => false,
        }) continue;
        try roots.append(arena, @intCast(i));
        if (options.main_roots == .commands or sig.src.root) entry = @intCast(i);
    }
    for (table.exports) |e| {
        // A dependency's C entry is reached only by taking its address.
        if (table.sigAt(e.sig).src.inDependency()) continue;
        if (e.sig >= table.written.start and !table.sigAt(e.sig).in_test_file) try roots.append(arena, e.sig);
        called[e.sig] = true;
    }
    // The capabilities each function's body reads and it doesn't take, and each body's calls
    // and warnings, for `unusedForLack`.
    const lacks = try arena.alloc(std.EnumSet(Capability), table.sigCount());
    @memset(lacks, .empty);
    var bodies: std.ArrayList(Warned) = .empty;
    var least_authority: std.ArrayList(struct { fn_id: u32, name: ast.Name }) = .empty;
    var import_warnings: diag.List = .{ .arena = arena };
    var twin_diags: std.ArrayList(diag.Diagnostic) = .empty;
    var error_lines: ErrorLines = .{};
    // Only the file's import checks need a set. Reuse it across files; bodies list
    // their module references just like their type and constant references.
    var names = try ModuleSet.initEmpty(arena, if (files.len == 0) 0 else files[0].modules.paths.len);
    for (units, files[0..input.len]) |unit, *file| {
        // A missing import is reported once per file and module, at its first use. The
        // message names the module.
        const modules = file.modules;
        var reported_missing: std.ArrayList([]const u8) = .empty;
        if (std.mem.indexOfScalar(*const diag.Source, collected.missing_std, unit.src) != null) try reported_missing.append(arena, missing_std_message);
        // Only this file's imports are queried below. Clear those bits before use
        // rather than walking the whole build's set for every file.
        for (unit.file.imports) |imp| if (modules.find(imp.path)) |m| names.unset(m);
        // What a declaration names, as `std::HandleMap` or `text::Word`, uses its module.
        declModules(file, unit.file, &names);
        for (unit.file.decls) |decl| {
            var body_diags: diag.List = .{ .arena = arena };
            var warnings: diag.List = .{ .arena = arena };
            var result: BodyResult = undefined;
            var self: ?u32 = null;
            var span: [2]u32 = undefined;
            switch (decl) {
                .@"struct", .@"enum", .interface, .alias, .@"const", .builtin => continue,
                .func => |f| {
                    self = table.written.idAt(next_fn);
                    const sig = table.sigAt(self.?);
                    std.debug.assert(sig.src == unit.src);
                    next_fn += 1;
                    const unchecked = (purpose == .errors or lazy) and unit.src.in_std;
                    if (unchecked) later.bodies[self.? - first] = .{ .file = file, .decl = f };
                    // With statements missing, even the flow after a nested block is unknown.
                    const checked = if (unchecked or f.body_incomplete) null else try checkBody(arena, &body_scratch, &later.type_workspace, &later.facts_rows, &body_diags, &warnings, file, table, .{ .ordinal = @intCast(self.?) }, sig, f.params, null, f.body, f.end, f.start, f.end, f.pending, headerOfFn(unit.src.text, f));
                    result = checked orelse .{ .body = .{ .locals = try paramLocals(arena, sig.*), .stmts = &.{} }, .calls = &.{}, .types = &.{}, .names = &.{}, .consts = &.{} };
                    // Start-up writes the error `main` returns to standard error.
                    if (sig.is_main) if (sig.ret) |r| if (r.isUnion()) {
                        result.body.formats = try std.mem.concat(arena, Type, &.{ result.body.formats, &.{r.unionError()} });
                    };
                    (try functions.edit(arena, self.?)).* = .{
                        .identity = if (linked != null and linked.?[self.?] != null) linked.?[self.?].?.name else if (options.emit) try body_identity.function(arena, table.types(), &table.list.packages, sig.*, runtimeBody(unit.src, sig.*) != null) else null,
                        .owner = if (sig.owner) |o| table.typeAt(o).name else if (sig.builtin()) |t| (if (t.isOptional()) "optional" else @tagName(t)) else null,
                        .name = sig.short,
                        .twin = sig.twin,
                        .on_value = sig.on_value,
                        .in_std = unit.src.in_std,
                        .own_lines = unit.src.own_lines or sig.operator != null,
                        .declared_operator = sig.operator != null,
                        .runtime = runtimeBody(unit.src, sig.*),
                        .module = if (sig.owner != null or sig.builtin() != null or unit.src.root) null else if (unit.src.in_std) lastName(unit.src.module) else try cModule(arena, unit.src.module),
                        .generic = sig.type_params.len > 0,
                        .file = unit.src.name,
                        .params = @intCast(f.params.len),
                        .ret = sig.ret,
                        .loc = sourceLoc(sig.src, sig.name_start),
                        .view = sig.view != null,
                        .place = sig.place,
                        .iterator = sig.iterator,
                        .c_call_mark = sig.c_call_mark,
                        .c_mark_site = if (sig.c_call_mark == .thread_bound) site: {
                            const original = if (sig.twin) table.sigAt(sig.pair.?).* else sig.*;
                            break :site .{ .src = original.src, .at = original.name_start, .name = ownName(original) };
                        } else null,
                        .reader_read = if (sig.reader_read) .{
                            .name = sig.name,
                            .loc = .{ .file = sig.src.name, .line = sig.line, .col = sig.src.lineCol(sig.name_start).col, .in_std = sig.src.in_std and !sig.src.own_lines },
                        } else null,
                        .body = result.body,
                    };
                    span = .{ f.start, f.end };
                },
                .@"test" => |t| {
                    const io = table.test_io[tests.items.len];
                    const mark = ast.CCallMark.of(t.marks);
                    const checked = if (t.body_incomplete) null else try checkBody(arena, &body_scratch, &later.type_workspace, &later.facts_rows, &body_diags, &warnings, file, table, .{ .ordinal = @intCast(tests.items.len), .test_ = true }, null, t.params, io, t.body, t.start, t.start, t.end, t.pending, headerOfTest(t));
                    result = checked orelse .{ .body = .{ .locals = &.{}, .stmts = &.{} }, .calls = &.{}, .types = &.{}, .names = &.{}, .consts = &.{} };
                    try tests.append(arena, .{
                        .identity = if (options.emit) try body_identity.testBody(arena, &options.packages, unit.src, t.name) else null,
                        .name = t.name,
                        .file = unit.src.name,
                        .loc = sourceLoc(unit.src, t.start),
                        .body = result.body,
                        .io = if (io == null or io.? == .err) .none else if (table.list.isTestingWorld(io.?)) .simulated else .real,
                        .panics = t.panics,
                        .c_call_mark = mark,
                        .c_mark_site = for (t.marks) |m| {
                            if (m.cCall() != null) break .{ .src = unit.src, .at = m.start, .name = t.name };
                        } else null,
                    });
                    span = .{ t.start, t.end };
                },
            }
            // An error in a body may be what hides a use, so a body with one gets no warning.
            const clean = body_diags.items.items.len == 0 and !try error_lines.has(arena, diags.items.items, unit.src, span);
            if (!clean) if (self) |i| {
                later.erred[i] = true;
            } else {
                later.test_erred[tests.items.len - 1] = true;
            };
            // A twin's body is its `.` function's, which gives the warnings and the errors
            // both have: the twin's own are kept for the end (`twin_diags`).
            if (self) |i| if (table.sigAt(i).twin) {
                try twin_diags.appendSlice(arena, body_diags.items.items);
                body_diags.items.clearRetainingCapacity();
                warnings.items.clearRetainingCapacity();
            };
            for (result.calls) |i| {
                if (i == self) calls_itself[i] = true else called[i] = true;
            }
            declarations.noteCallbackTypes(table, result.generic_uses);
            if (self) |i| {
                fn_calls[i - first] = result.calls;
                generic_uses[i - first] = result.generic_uses;
            } else try roots.appendSlice(arena, result.calls);
            for (result.types) |i| type_used[i] = true;
            for (result.consts) |k| const_used[k] = true;
            for (result.names) |m| names.set(m);
            const errors_start = diags.items.items.len;
            for (body_diags.items.items) |d| {
                if (std.mem.eql(u8, d.name, "missing-import")) {
                    const seen = for (reported_missing.items) |m| {
                        if (std.mem.eql(u8, m, d.message)) break true;
                    } else false;
                    if (seen) continue;
                    try reported_missing.append(arena, d.message);
                }
                try diags.items.append(arena, d);
            }
            if (self) |i| fn_errors[i - first] = .{ errors_start, diags.items.items.len };
            if (self) |i| lacks[i] = result.lacks;
            const warnings_start = diags.items.items.len;
            if (clean) {
                try diags.items.appendSlice(arena, warnings.items.items);
                if (result.least_authority) |p| if (self) |i| {
                    if (!table.sigAt(i).is_main and !table.sigAt(i).twin) try least_authority.append(arena, .{ .fn_id = i, .name = p });
                };
            }
            try bodies.append(arena, .{ .src = unit.src, .params = switch (decl) {
                .func => |f| f.params,
                .@"test" => |t| t.params,
                else => unreachable,
            }, .calls = result.calls, .warnings = .{ warnings_start, diags.items.items.len } });
            if (purpose == .fast and hasError(diags.items.items[errors_start..])) return null;
        }
        // What a file of `std` names is known only from all its bodies, and every other
        // check judges its imports.
        if ((purpose == .errors or lazy) and unit.src.in_std) continue;
        for (file.lone_aliases) |imp| if (names.isSet(modules.find(imp.path).?)) {
            const a = imp.alias.?;
            try report(diags, unit.src, a.start, "import-alias", try diags.print("an import takes an alias only where two imports share a last name, and no other import here ends in `{s}`, so `{s}` is called `{s}`", .{ imp.last, imp.path, imp.last }), try diags.print("remove `as {s}`, and write `{s}::` for `{s}::`", .{ a.text, imp.last, a.text }));
        };
        if (file.imports[Modules.root] != null and !names.isSet(Modules.root)) try unusedStdFix(diags, file, unit.file);
        for (file.imports, 0..) |imported, m_| if (imported) |at| if (!names.isSet(m_)) {
            const m: u32 = @intCast(m_);
            try file.unusedImport(&import_warnings, at, try diags.print("this file imports `{s}`, but never uses `{s}`", .{ modules.path(m), file.binds[m].? }));
        };
        if (file.c_import) |at| if (!unit.file.uses_c) try file.unusedImport(&import_warnings, at, "this file imports `c`, but never uses `c`");
    }
    try declarations.fixCallbackTypeParameters(table, diags);
    // A twin's errors that its `.` function's body hasn't.
    for (twin_diags.items) |d| {
        const seen = for (diags.items.items[start..]) |x| {
            if (x.line == d.line and x.col == d.col and std.mem.eql(u8, x.file, d.file) and std.mem.eql(u8, x.name, d.name)) break true;
        } else false;
        if (!seen) try diags.items.append(arena, d);
    }
    if (purpose == .fast and twin_diags.items.len > 0 and hasError(diags.items.items[start..])) return null;
    for (table.exports) |e| if (e.sig >= first) {
        (try functions.edit(arena, e.sig)).exported = e.info;
    };
    // The functions of interfaces and of constraints, which have no body: one of an
    // interface calls through a table, and one of a constraint, or one an interface requires
    // of the type itself, is never compiled, since each call names the type argument's
    // function once the instance is made.
    std.debug.assert(next_fn == table.written.end - table.written.start);
    for (table.localSigs(), table.written.start..) |sig, i| {
        if (table.written.contains(i)) continue;
        called[i] = true;
        if (sig.written) later.bodies[i - first] = .{ .file = for (files) |*file| {
            if (file.src == sig.src) break file;
        } else unreachable, .decl = null };
        (try functions.edit(arena, i)).* = .{
            .identity = if (options.emit) try body_identity.function(arena, table.types(), &table.list.packages, sig, false) else null,
            .owner = table.typeAt(sig.owner.?).name,
            .name = sig.short,
            .generic = sig.kind == .constraint or sig.kind == .required or (sig.written and sig.type_params.len > 0),
            .file = sig.src.name,
            .loc = sourceLoc(sig.src, sig.name_start),
            .params = @intCast(sig.params.len),
            .ret = sig.ret,
            .view = sig.view != null,
            .place = sig.place,
            .dispatch = sig.kind == .dispatch,
            .dispatch_signature = if (table.export_facts and sig.kind == .dispatch)
                try @import("checker/facts.zig").dispatchSignature(arena, table.list, sig)
            else
                null,
            .body = .{ .locals = try paramLocals(arena, sig), .stmts = &.{} },
        };
    }

    if (producing) |out| {
        out.* = try std_prefix.freeze(&later, input, std_modules, &functions);
        return null;
    }

    // The functions the tests and `main` reach through the calls their bodies write. What
    // else is compiled, the functions a table, an instance or `==`, a drop or `${}` of a
    // type calls, is found as the instances are made (see `instantiate`).
    const reached = try arena.alloc(bool, table.sigCount());
    @memset(reached, false);
    const walk = struct {
        /// With `unchecked`, each body of `std`'s reached is checked first; without, one
        /// still unchecked calls nothing, as `std` names no function of the build's.
        fn walk(a: Allocator, seen: []bool, from: *std.ArrayList(u32), calls: [][]const u32, unchecked: ?*Unchecked, fns: *C.Functions) !void {
            while (from.pop()) |i| {
                if (seen[i]) continue;
                seen[i] = true;
                // A closed library cannot call back into the package. Its
                // call lists already live with the immutable templates.
                const base = fns.frozen.len;
                if (i < base) {
                    const u = unchecked orelse continue;
                    if (u.pack != null and C.functionRow(fns, i).generic) continue;
                    if (u.pending(i)) _ = try u.check(fns, i);
                    if (u.loaded.isSet(i) and C.functionRow(fns, i).pack_flags == null)
                        try from.appendSlice(a, u.library.?.template(i).calls);
                    continue;
                }
                if (unchecked) |u| if (u.pending(i)) {
                    if (u.pack != null and C.functionRow(fns, i).generic and u.table.sigAt(i).src.in_std) continue;
                    calls[i - base] = try u.check(fns, i);
                };
                try from.appendSlice(a, calls[i - base]);
            }
        }
    }.walk;
    if (options.std_roots) |demand| {
        try @import("checker/std_demand.zig").resolve(demand, arena, table, &functions);
        for (C.functionRows(&functions), 0..) |f, i| if (!f.generic and !f.dispatch) try roots.append(arena, @intCast(i));
    }
    // A complete retry checks every body in selected modules as on the
    // source path, without making uncalled functions reachable.
    if (prefix != null and purpose == .complete) {
        for (table.prefix.?.localSigs()[0..table.written.prefix_end], 0..) |sig, i| {
            if (isOneOf(sig.src.module, options.std_link)) _ = try later.check(&functions, @intCast(i));
        }
    }
    const checking: ?*Unchecked = if (lazy or (prefix != null and purpose == .complete)) &later else null;
    try walk(arena, reached, &roots, fn_calls, checking, &functions);
    // `std`'s hashes, which the C calls where a body hashes (below), and what they call.
    if (prefix == null and checking != null) if (table.hashing) |h| {
        const seen = try arena.alloc(bool, table.sigCount());
        @memset(seen, false);
        var hashes: std.ArrayList(u32) = .empty;
        try hashes.appendSlice(arena, &.{ h.int, h.string, h.mix });
        try walk(arena, seen, &hashes, fn_calls, &later, &functions);
    };
    // For its errors, each function a table or an instance may call counts as reached, with
    // what it calls: whether a test reaches its type is known only once the instances are
    // made, from bodies checked. The errors in the body of any other function are marked,
    // but a missing import stays an error: it is the file's, reported at its first use; and
    // so do Go's `for … := range`, `x := v`, `return 0, err` and `a, b = b, a`, syntax
    // the parse reads only for the checker to pick its fix, as a parse error does.
    const kept = try arena.dupe(bool, reached);
    try roots.appendSlice(arena, table.implementing);
    try walk(arena, kept, &roots, fn_calls, null, &functions);
    for (kept[first..], fn_errors, table.localSigs(), C.functionRows(&functions)) |r, span, sig, *f| {
        f.reached = r;
        if (r) continue;
        // The function as its own file writes it, where its body's errors are.
        for (diags.items.items[span[0]..span[1]]) |*d| {
            if (!isOneOf(d.name, &.{ "missing-import", "range-loop", short_decl.name, go_forms.multi_return, go_forms.multi_assign })) d.unreached = ownName(sig);
        }
    }

    try unusedForLack(arena, table, diags, lacks, fn_calls, bodies.items);
    for (least_authority.items) |w| {
        if (table.function_values[w.fn_id]) continue;
        try diags.warn(table.sigAt(w.fn_id).src, w.name.start, "least-authority", try diags.print("`{s}` is used only to derive `cpu` or wait on channels; this function needs no I/O authority", .{w.name.text}), "take `cpu: std::Cpu` instead, use it for channel waits, and derive `let cpu = io.cpu()` in callers with `io`");
    }
    try endlessCalls(arena, table, &functions, generic_uses, diags);
    // A range the parser read as a generator's argument: its error's fix is the checker's,
    // with the conversions the types need.
    for (input) |unit| for (unit.file.range_draws) |r| if (r.fix) |fix| {
        const lc = unit.src.lineCol(r.at);
        for (diags.items.items) |*d| if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.file, unit.src.name) and std.mem.eql(u8, d.name, "range-value")) {
            d.fix = fix;
        };
    };

    // A range in a pattern the checker read as the pattern it is, and reported its own way.
    for (input) |unit| for (unit.file.range_draws) |r| if (r.claimed) {
        const lc = unit.src.lineCol(r.at);
        for (diags.items.items, 0..) |d, i| if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.file, unit.src.name) and std.mem.eql(u8, d.name, "range-value")) {
            _ = diags.items.orderedRemove(i);
            break;
        };
    };

    // A range as the argument of `drain`: on a list, its error is the checker's.
    for (input) |unit| for (unit.file.drain_ranges) |r| if (r.written) |w| {
        const lc = unit.src.lineCol(r.at);
        for (diags.items.items) |*d| if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.file, unit.src.name) and std.mem.eql(u8, d.name, "range-value")) {
            d.message = w.message;
            d.fix = w.fix;
            d.edit = w.edit;
        };
    };

    // A loop's fix that declares a counter: of the type of its bound, as the checker has it.
    for (input) |unit| for (unit.file.counters) |r| if (r.written) |w| {
        const lc = unit.src.lineCol(r.at);
        for (diags.items.items) |*d| if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.file, unit.src.name)) {
            const fix = d.fix orelse continue;
            if (std.mem.indexOf(u8, fix, r.init) == null) continue;
            d.fix = try std.mem.replaceOwned(u8, arena, fix, r.init, w);
            const edit = try arena.dupe(diag.Piece, if (r.fits) d.edit else &.{});
            for (edit) |*piece| piece.text = try std.mem.replaceOwned(u8, arena, piece.text, r.init, w);
            d.edit = edit;
        };
    };

    // `x ** y`: its error is the checker's, from the types.
    for (input) |unit| for (unit.file.powers) |r| if (r.written) |w| {
        const lc = unit.src.lineCol(r.at);
        for (diags.items.items) |*d| if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.file, unit.src.name) and std.mem.eql(u8, d.name, "power")) {
            d.message = w.message;
            d.fix = w.fix;
            d.edit = w.edit;
        };
    };

    // An anonymous function in another language's form, or with a type left out: its
    // error's fix is the checker's, with the types of the parameter it is passed for.
    for (input) |unit| for (unit.file.anon_errors) |r| if (r.fix) |fix| {
        const lc = unit.src.lineCol(r.at);
        for (diags.items.items) |*d| if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.file, unit.src.name) and std.mem.eql(u8, d.name, r.name)) {
            d.fix = fix;
        };
    };

    // What a module never uses is judged only when the whole module is free of errors, as
    // a use may be in code with an error.
    if (!hasError(diags.items.items)) {
        try diags.items.appendSlice(arena, import_warnings.items.items);
        for (table.localSigs(), called[first..], calls_itself[first..]) |sig, used, recursive| {
            // A `pub` function is there for other modules to call, and `std`'s for any.
            if (used or sig.public or sig.src.in_std) continue;
            // The `.f` of a pair is the body its twin runs.
            if (sig.pair) |p| if (!sig.twin and called[p]) continue;
            const name = ownName(sig);
            // An iterator is named by a loop, not called.
            const verb = if (sig.iterator) "loops over" else "calls";
            const message = if (recursive)
                try diags.print("nothing in the module {s} `{s}` but `{s}` itself", .{ verb, name, name })
            else
                try diags.print("nothing in the module {s} `{s}`", .{ verb, name });
            try diags.warn(sig.src, sig.name_start, "unused-function", message, if (sig.iterator) "remove it, or loop over it" else "remove it, or call it");
        }
        for (table.allTypes().local[0 .. table.nominal.end - table.nominal.start], type_used[table.nominal.start..]) |s, used| {
            if (used or s.public or s.src.in_std) continue;
            try diags.warn(s.src, s.name_start, "unused-type", try diags.print("nothing in the module refers to `{s}`", .{ownName(s)}), "remove it, or use it");
        }
        for (table.consts.local(), const_used[table.consts.frozen.len..]) |ct, used| {
            // C may read an `export const` that nothing here does.
            if (used or ct.public or ct.src.in_std or ct.decl.exported != null) continue;
            try diags.warn(ct.src, ct.decl.name.start, "unused-constant", try diags.print("nothing in the module uses `{s}`", .{ct.decl.name.text}), "remove it, or use it");
        }
    }
    try onceEachImport(diags);
    for (C.functionRows(&functions), reached[first..]) |*f, r| f.reached = r;
    for (functions.changed.keys(), functions.materialized()) |id, *f| f.reached = reached[id];
    const made = try instantiate(arena, table, &functions, tests.items, options.every, options.emit, &later, options.std_roots);
    // An error in a body the compiler wrote is the compiler's.
    try wire.provenance(arena, table, diags, start);
    // Finish layout before stopping on a bad C mark: the driver doesn't retry
    // a check whose only errors remove marks, so it would miss oversized types.
    var types = try layoutDecls(arena, table);
    C.layOut(types);
    try @import("checker/type_sizes.zig").report(arena, diags, table.types(), table.nominal, types);
    if (purpose == .errors) return null;
    if (purpose == .fast and hasError(diags.items.items[start..])) return null;
    if (audit) |dump| if (dump.cache) |summaries| summaries.publish(diags.items.items);
    if (!options.emit) return null;
    try layoutProperties(arena, table, types, made.hashes);
    var used = made.used.keyIterator();
    while (used.next()) |id| {
        const out = try types.edit(arena, id.*);
        out.used = true;
        if (!made.hashes) out.derived_hash = false;
    }
    for (made.fns) |x| {
        const out = try types.edit(arena, x.type);
        if (x.format) |f| {
            out.format = f;
            out.format_literal = table.formatIsLiteral(x.type);
            continue;
        }
        out.eq = x.eq;
        out.lt = x.lt;
        out.hash = x.hash;
        out.drop = x.drop;
        out.clone = x.clone;
    }
    // `std`'s hashes are compiled only where a body hashes, with what they call, none of it
    // generic: so a program that hashes nothing has none of them, and reads no seed.
    if (prefix == null and made.hashes) if (table.hashing) |h| {
        try roots.appendSlice(arena, &.{ h.int, h.string, h.mix });
        while (roots.pop()) |i| {
            if (C.functionRow(&functions, i).reached) continue;
            (try functions.edit(arena, i)).reached = true;
            try roots.appendSlice(arena, fn_calls[i]);
        }
    };
    const module: C.Module = .{ .pack = pack, .types = types, .functions = functions, .tests = tests.items, .main = entry, .tables = made.tables, .thunks = made.thunks, .fn_entries = try @import("checker/fn_pointers.zig").entries(arena, table.list), .hashing = table.hashing, .c_headers = try c_names.headers(arena, files, table.list, if (prefix != null) options.std_link else null), .constants = export_consts };
    if (audit) |dump| {
        // Keys by position read the table after checking instead of freezing every type.
        const readable = if (dump.cache) |cache| cache.summaries.count() != 0 or dump.world != null else false;
        if (readable) {
            const cache = dump.cache.?;
            // The growable type list is freed on return. A fragment miss still
            // needs the final, immutable prefix for a private body job.
            cache.table = table.*;
            cache.table.list = try arena.create(@import("checker/types.zig").Types);
            cache.table.list.* = table.list.*;
            cache.table.list.list = .initBuffer(try arena.dupe(TypeInfo, table.types().local));
            cache.table.list.list.items.len = table.types().local.len;
        }
        const keys = &dump.keys.?;
        try keys.freeze(readable);
        if (readable) {
            keys.graph.table = &dump.cache.?.table;
            var follower = keys.shadow;
            while (follower) |f| : (follower = f.shadow) f.graph.table = &dump.cache.?.table;
        } else if (dump.receipt) |l| {
            // Containment goes on into planning, and its receipt rows key
            // instances through the table the keys just dropped.
            if (dump.contain) l.cache_failed = true;
            dump.receipt = null;
        }
    }
    if (@import("checker/body_receipt.zig").core_keys) |keys| {
        keys.capture(table, units, &module, functions.changed.keys(), made.instances) catch {
            keys.failed = true;
        };
    }
    lowerBorrows(module);
    return module;
}

/// Whether the compiler writes the body of `sig`, a function of `src`, and how: each plain
/// function of `std::os` (`kova_os_`), each compiler-known `std::math` intrinsic
/// (`C.Function.MathIntrinsic`), and each `std` attaches to a vector or a mask
/// (`std/vectors/vectors.kova`), and a slice's `sum` (`std/slice.kova`), one per number
/// type, and each of `std::simd` (`std/simd/simd.kova`), one per vector type; null for any
/// other.
fn runtimeBody(src: *const diag.Source, sig: Signature) ?C.Function.Runtime {
    if (src.in_std and std.mem.eql(u8, src.module, "std") and std.mem.eql(u8, sig.name, "[]T.sum")) return .sum;
    if (!src.in_std or sig.owner != null) return null;
    if (sig.builtin()) |t| if (t.isLanes()) return .simd;
    if (std.mem.eql(u8, src.module, "std::os")) return .os;
    if (std.mem.eql(u8, src.module, "std::math") and std.meta.stringToEnum(C.Function.MathIntrinsic, sig.short) != null) return .math;
    if (std.mem.eql(u8, src.module, "std::simd")) return .lanes;
    return null;
}

/// The locals of a function whose body has none of its own: its parameters, as the C
/// passes them.
fn paramLocals(arena: Allocator, sig: Signature) ![]C.Local {
    const locals = try arena.alloc(C.Local, sig.params.len);
    for (sig.params, locals, 0..) |p, *l, k| {
        const in_place = !p.mut and sig.view == @as(u32, @intCast(k));
        l.* = .{ .name = p.name, .type = p.type, .mutable = false, .by_ref = p.mut or in_place, .read_only = in_place, .own = p.own };
    }
    return locals;
}

/// Marks each read-only parameter that C passes by its address (see `C.byPointer`) as
/// reached so, as the parameter `in` names is (see `C.Local.by_ref`), in every function the
/// module compiles and every anonymous function in them: a call takes its argument's
/// address, or the address carried by a view, and the body reads through it. A function
/// type's parameter follows the same rule, so its ABI matches a named function's.
fn lowerBorrows(module: C.Module) void {
    for ([_][]const C.Function{ module.libraryFunctions(), module.localFunctions() }, 0..) |run, side| for (run) |f| if (!f.generic and (if (f.dispatch) side != 0 else f.reached)) {
        lowerParams(module.typeDecls(), f.body.locals[0..f.params]);
        lowerAnons(module.typeDecls(), f.body.anons);
    };
    for (module.tests) |t| lowerAnons(module.typeDecls(), t.body.anons);
}

fn lowerAnons(types: C.Decls, anons: []const C.Anon) void {
    for (anons) |a| {
        lowerParams(types, a.body.locals[a.first_param..][0..a.params]);
        lowerAnons(types, a.body.anons);
    }
}

pub fn lowerParams(types: C.Decls, params: []C.Local) void {
    for (params) |*p| if (!p.by_ref and !p.own and !p.callback and C.byPointer(types, p.type)) {
        p.by_ref = true;
        p.read_only = true;
    };
}

/// Keeps one `missing-import` of each module in each file, the first in the file: the
/// declarations and the bodies each report their first use.
fn onceEachImport(diags: *diag.List) !void {
    const all = diags.items.items;
    var kept: usize = 0;
    for (all, 0..) |d, i| {
        const dropped = std.mem.eql(u8, d.name, "missing-import") and for (all, 0..) |x, j| {
            if (j == i or !std.mem.eql(u8, x.name, "missing-import") or !std.mem.eql(u8, x.file, d.file) or !std.mem.eql(u8, x.message, d.message)) continue;
            if (x.line < d.line or (x.line == d.line and (x.col < d.col or (x.col == d.col and j < i)))) break true;
        } else false;
        if (dropped) continue;
        all[kept] = d;
        kept += 1;
    }
    diags.items.shrinkRetainingCapacity(kept);
}

fn sourceLoc(src: *const diag.Source, offset: u32) C.Loc {
    const lc = src.lineCol(offset);
    return .{ .file = src.name, .line = lc.line, .col = lc.col, .in_std = src.in_std and !src.own_lines };
}

/// Project checker types to the common layout input without making any package changes.
pub fn layoutDecls(arena: Allocator, table: *const Table) !C.Decls {
    const frozen: C.Frozen(C.TypeDecl) = if (table.prefix) |p| p.layouts else .{};
    const types = try arena.alloc(C.TypeDecl, table.types().local.len);
    for (table.allTypes().local, types, frozen.len..) |s, *out, i| {
        var variants: ?[]const C.TypeDecl.Variant = null;
        if (s.variants) |vs| {
            const list = try arena.alloc(C.TypeDecl.Variant, vs.len);
            for (vs, list) |v, *o| o.* = .{ .name = v.name.text, .fields = try checkedFields(arena, v.fields) };
            variants = list;
        }
        var interface: ?C.TypeDecl.Interface = null;
        if (s.iface) |it| {
            const slots = try arena.alloc(u32, it.slots.len);
            for (it.slots, slots) |x, *o| o.* = x.sig;
            interface = .{ .slots = slots, .ancestors = it.ancestors };
        }
        const unbuilt = if (s.c_record) |r| r.unbuilt != null else false;
        out.* = .{
            .name = s.name,
            // A C struct not built, only pointed to, has no C of its own: a pointer is `void *`.
            .generic = s.open or unbuilt,
            .c_record = if (unbuilt) null else s.c_record,
            .c_signature = if (s.c_record) |record| record.function else null,
            .pointee = if (s.pointer and s.generic != @as(u32, @intCast(i))) s.args[0] else null,
            .func = if (table.list.funcOf(Type.ofNamed(@intCast(i)))) |f| try checkedFunc(arena, f) else null,
            .array = s.array,
            .null_field = if (s.open) null else table.list.handleGeneration(Type.ofNamed(@intCast(i))),
            .fields = try checkedFields(arena, s.fields),
            .variants = variants,
            .interface = interface,
        };
    }
    return .{ .local = types, .frozen = frozen, .len = frozen.len + types.len };
}

pub fn layoutProperties(arena: Allocator, table: *const Table, types: C.Decls, hashes: bool) !void {
    for (table.allTypes().local, @constCast(types.local), types.frozen.len..) |s, *out, i| {
        if (!s.open) out.identity = try body_identity.concreteType(arena, table.types(), &table.list.packages, .ofNamed(@intCast(i)));
        out.exported = s.exported;
        out.header = s.exported and if (table.list.packages.get(s.src.package)) |p| !p.dep and p.exports(s.src.module) else true;
        out.export_fn = if (s.c_record) |r| r.export_fn else null;
        out.mutex = table.list.mutexOf(Type.ofNamed(@intCast(i))) != null;
        if (!s.open and s.src.in_std and s.drops) {
            const base = table.typeAt(s.decl(@intCast(i))).name;
            const kinds = .{
                .{ "Map", .table_entries },      .{ "Set", .table_entries },           .{ "std::HandleMap", .handle_slots },
                .{ "std::Mutex", .mutex },       .{ "std::ReadWriteMutex", .rwmutex }, .{ "std::Sender", .sender },
                .{ "std::Receiver", .receiver },
            };
            inline for (kinds) |kind| if (std.mem.eql(u8, base, kind[0])) {
                out.drop_storage = kind[1];
            };
        }
        out.drops = s.drops;
        out.handle = !s.open and handlePointer(table.types(), s) != null;
        out.needs_drop = !s.open and !isPlainIn(table.types(), Type.ofNamed(@intCast(i))) and !table.list.isSlice(Type.ofNamed(@intCast(i)));
        out.primitive = table.list.primitive(Type.ofNamed(@intCast(i)));
        // Only aggregate leaves can use a copied view.
        const aggregate = !s.open and !s.param and !s.pointer and s.iface == null and !out.primitive and !table.list.isSlice(Type.ofNamed(@intCast(i)));
        out.copies_view = aggregate and viewCopiesIn(table.types(), Type.ofNamed(@intCast(i)));
        out.slice = if (s.open) null else table.list.sliceItem(Type.ofNamed(@intCast(i)));
        out.list = if (s.open) null else if (table.list.listOf(Type.ofNamed(@intCast(i)))) |l| .{ .items = l.items, .count = l.count } else null;
        out.equality = !s.open and !s.param and table.list.unequal(Type.ofNamed(@intCast(i))) == null;
        out.derived_hash = hashes and !s.open and !s.param and s.iface == null and (s.array != null or table.typeAt(s.decl(@intCast(i))).std_ifaces.contains(.hash) and !table.typeAt(s.decl(@intCast(i))).own_hash) and table.list.hashed(Type.ofNamed(@intCast(i)));
    }
}

/// The check of one body. It reads the table and its file, and writes only its own state
/// and its own list of errors.
/// A subject's own state is a field, `c.loop`, `c.views`, …, whose struct is the
/// `CheckerState` at the top of the subject's file. A new field must be listed in its
/// struct's `walk_state`, or the build fails (see `repeat`).
pub const Checker = struct {
    facts_key: @import("checked.zig").facts.BodyKey = .{ .root = .{ .ordinal = 0 } },
    facts_rows: ?*@import("checker/facts.zig").Rows = null,
    fact_intents: @import("checker/facts.zig").Intents = .empty,
    arena: Allocator,
    /// Temporary local records, flow arrays and rollback copies, reset after the
    /// outer body (including its anonymous functions). Only the containers are
    /// scratch: their referenced names, paths and checked payloads can outlive them.
    body_scratch: ?Allocator = null,
    diags: *diag.List,
    in_constant: bool = false,
    /// Where a constant first read while `diags` is a scratch list reports its own errors
    /// (see `exprs.missingType`); null: `diags`.
    const_diags: ?*diag.List = null,
    warnings: *diag.List,
    src: *const diag.Source,
    file: *const FileScope,
    table: *const Table,
    /// The function whose body this is; null outside a function body.
    sig: ?*const Signature,
    /// The enclosing struct's type parameters when checking a field default.
    field_scope: []const @import("checker/tables.zig").Scoped = &.{},
    err_expr: *C.Expr,
    /// Every parameter and local of the body, those of blocks that have ended included.
    locals: std.ArrayList(LocalDecl) = .empty,
    /// The functions the body calls.
    calls: std.ArrayList(u32) = .empty,
    generic_uses: std.ArrayList(GenericUse) = .empty,
    /// The structs and enums the body refers to.
    types: std.ArrayList(u32) = .empty,
    /// The types the body formats (see `C.Body.formats`).
    formats: std.ArrayList(Type) = .empty,
    /// The modules the body names.
    names: std.ArrayList(u32) = .empty,
    /// The constants the body uses (see `BodyResult.consts`).
    consts: std.ArrayList(u32) = .empty,
    /// The first C function the body calls, as `sqlite3_open_v2`: an `io` the body never
    /// reads can't have been for it.
    c_call: ?[]const u8 = null,
    foreign_call: ?C.ForeignCall = null,
    test_c_mark: ?ast.CCallMark = null,
    /// Whether the statements being checked can't be reached. They are checked like any
    /// others, but get no warning of their own: the one at their first line covers them.
    unreachable_code: bool = false,
    /// The mutexes the `lock` statements being checked hold, innermost last, with the
    /// offset of each `lock`, the name of its data, which is its place as written, and
    /// whether it is `lock mut`.
    locks: std.ArrayList(struct { path: Path, at: u32, data: []const u8, mut: bool, field: ?[]const u8 }) = .empty,
    /// The statements being checked, by their first: the block a statement is directly in.
    list: ?[*]const ast.Stmt = null,
    /// The type the expression or the pattern being checked has, where it is known: a
    /// generic type named there without type arguments gets them from it in its fix.
    type_hint: ?Type = null,
    cpu_initializer: ?*const ast.Expr = null,
    compute_uses: std.AutoArrayHashMapUnmanaged(*const ast.Expr, void) = .empty,
    /// The body is an anonymous function's (see `anonFunction`).
    anon: bool = false,
    /// The anonymous functions written in the body (see `C.Body.anons`).
    anons: std.ArrayList(C.Anon) = .empty,
    outline_count: u32 = 0,
    /// The name being checked may be a parameter of a function type: it is called, or
    /// passed where a function type is taken (see `callbackUse`).
    callback_ok: bool = false,
    /// The first local of the innermost block being checked, which the block's own
    /// locals follow.
    block_start: usize = 0,
    /// Where a fix changes the header of the body's function or test (see `headerEdit`);
    /// null in an anonymous function.
    header: ?Header = null,

    // Each subject's own state, declared at the top of its file.
    statement: @import("checker/statements.zig").CheckerState = .{},
    spawn: @import("checker/concurrency.zig").CheckerState = .{},
    views: @import("checker/views.zig").CheckerState = .{},
    places: @import("checker/places.zig").CheckerState = .{},
    flow: @import("checker/flow.zig").CheckerState = .{},
    loop: @import("checker/loops.zig").CheckerState = .{},
    match: @import("checker/match.zig").CheckerState = .{},
    ownership: @import("checker/moves.zig").CheckerState = .{},
    pointers: @import("checker/pointers.zig").CheckerState = .{},
    floats: @import("checker/floats.zig").CheckerState = .{},
    body_folds: ?*@import("checker/exprs.zig").BodyFolds = null,
    /// Alias declarations of explicitly typed expressions and type-preserving operators.
    expr_aliases: std.AutoArrayHashMapUnmanaged(*const C.Expr, u32) = .empty,
    capabilities: @import("checker/habits/io.zig").CheckerState = .{},
    math: @import("checker/habits/math.zig").CheckerState = .{},
    containers: @import("checker/habits/containers.zig").CheckerState = .{},
    call: @import("checker/calls.zig").CheckerState = .{},
    expect: @import("checker/expect.zig").CheckerState = .{},
    iter: @import("checker/iterators.zig").CheckerState = .{},
    twins: @import("checker/twins.zig").CheckerState = .{},

    // checker/iterators.zig
    pub const yieldStmt = @import("checker/iterators.zig").yieldStmt;
    pub const iteratorReturn = @import("checker/iterators.zig").iteratorReturn;
    pub const iteratorTry = @import("checker/iterators.zig").iteratorTry;
    pub const iteratorCall = @import("checker/iterators.zig").iteratorCall;

    // checker/calls.zig
    pub const applied = @import("checker/calls.zig").applied;
    pub const argsAlone = @import("checker/calls.zig").argsAlone;
    pub const asSlice = @import("checker/calls.zig").asSlice;
    pub const boundBy = @import("checker/calls.zig").boundBy;
    pub const callRet = @import("checker/calls.zig").callRet;
    pub const calleeName = @import("checker/calls.zig").calleeName;
    pub const checkArgs = @import("checker/calls.zig").checkArgs;
    pub const checkArgsOf = @import("checker/calls.zig").checkArgsOf;
    pub const checkCall = @import("checker/calls.zig").checkCall;
    pub const checkPathCall = @import("checker/calls.zig").checkPathCall;
    pub const constraintsMet = @import("checker/calls.zig").constraintsMet;
    pub const leaveValue = @import("checker/calls.zig").leaveValue;
    pub const memFix = @import("checker/calls.zig").memFix;
    pub const methodCall = @import("checker/calls.zig").methodCall;
    pub const moduleCall = @import("checker/calls.zig").moduleCall;
    pub const moduleConst = @import("checker/calls.zig").moduleConst;
    pub const moduleDotName = @import("checker/calls.zig").moduleDotName;
    pub const moduleFn = @import("checker/calls.zig").moduleFn;
    pub const moduleHas = @import("checker/calls.zig").moduleHas;
    pub const moduleFunctions = @import("checker/calls.zig").moduleFunctions;
    pub const moduleUnknown = @import("checker/calls.zig").moduleUnknown;
    pub const nearFunctions = @import("checker/calls.zig").nearFunctions;
    pub const otherModule = @import("checker/calls.zig").otherModule;
    pub const pathModule = @import("checker/calls.zig").pathModule;
    pub const placeLevels = @import("checker/calls.zig").placeLevels;
    pub const ptrCall = @import("checker/calls.zig").ptrCall;
    pub const packagePtrCall = @import("checker/pointers.zig").call;
    pub const packagePtrStmt = @import("checker/pointers.zig").stmt;
    pub const dereference = @import("checker/pointers.zig").dereference;
    pub const dereferenceIn = @import("checker/pointers.zig").dereferenceIn;
    pub const handleInPlace = @import("checker/pointers.zig").inPlace;
    pub const pointerField = @import("checker/pointers.zig").pointerField;
    pub const arrowField = @import("checker/pointers.zig").arrowField;
    pub const enterInPlace = @import("checker/pointers.zig").enter;
    pub const leaveInPlace = @import("checker/pointers.zig").leave;
    pub const exprInPlace = @import("checker/pointers.zig").exprInPlace;
    pub const voidBack = @import("checker/pointers.zig").voidBack;
    pub const voidFix = @import("checker/pointers.zig").voidFix;
    pub const cChanges = @import("checker/pointers.zig").changes;
    pub const returnedAddress = @import("checker/pointers.zig").returnedAddress;
    pub const borrowedByPointer = @import("checker/pointers.zig").borrowedByPointer;
    pub const stringFromC = @import("checker/habits/pointers.zig").stringFromC;
    pub const similarFunction = @import("checker/calls.zig").similarFunction;
    pub const stdFn = @import("checker/calls.zig").stdFn;
    pub const stdRet = @import("checker/calls.zig").stdRet;
    pub const stdFunctionFix = @import("checker/calls.zig").stdFunctionFix;
    pub const unbound = @import("checker/calls.zig").unbound;
    pub const unify = @import("checker/calls.zig").unify;
    pub const unknownTypeCall = @import("checker/calls.zig").unknownTypeCall;
    pub const untyped = @import("checker/calls.zig").untyped;
    pub const literalCall = @import("checker/calls.zig").literalCall;
    pub const literalLike = @import("checker/calls.zig").literalLike;
    pub const untypedCall = @import("checker/exprs.zig").untypedCall;
    pub const literalDefault = @import("checker/exprs.zig").literalDefault;
    pub const defaultedFix = @import("checker/exprs.zig").defaultedFix;
    pub const untypedC = @import("checker/calls.zig").untypedC;
    pub const wholeSlice = @import("checker/calls.zig").wholeSlice;

    // checker/concurrency.zig
    pub const atDest = @import("checker/concurrency.zig").atDest;
    pub const blockName = @import("checker/concurrency.zig").blockName;
    pub const channelArgCount = @import("checker/concurrency.zig").channelArgCount;
    pub const channelHabit = @import("checker/concurrency.zig").channelHabit;
    pub const channelKind = @import("checker/concurrency.zig").channelKind;
    pub const givenPlain = @import("checker/concurrency.zig").givenPlain;
    pub const givenWrong = @import("checker/concurrency.zig").givenWrong;
    pub const givenNew = @import("checker/concurrency.zig").givenNew;
    pub const groupNamed = @import("checker/concurrency.zig").groupNamed;
    pub const heldSender = @import("checker/concurrency.zig").heldSender;
    pub const innerBlock = @import("checker/concurrency.zig").innerBlock;
    pub const isGiven = @import("checker/concurrency.zig").isGiven;
    pub const borrowMet = @import("checker/concurrency.zig").borrowMet;
    pub const borrowMetIn = @import("checker/concurrency.zig").borrowMetIn;
    pub const lockFix = @import("checker/concurrency.zig").lockFix;
    pub const lockRead = @import("checker/concurrency.zig").lockRead;
    pub const lockStmt = @import("checker/concurrency.zig").lockStmt;
    pub const loopBorrows = @import("checker/concurrency.zig").loopBorrows;
    pub const misplacedSpawn = @import("checker/concurrency.zig").misplacedSpawn;
    pub const noWaitAll = @import("checker/concurrency.zig").noWaitAll;
    pub const reportClosed = @import("checker/concurrency.zig").reportClosed;
    pub const spawnCall = @import("checker/concurrency.zig").spawnCall;
    pub const spawnLocal = @import("checker/concurrency.zig").spawnLocal;
    pub const spawnStmt = @import("checker/concurrency.zig").spawnStmt;
    pub const taskArgsAlone = @import("checker/concurrency.zig").taskArgsAlone;
    pub const waitCapability = @import("checker/concurrency.zig").waitCapability;
    pub const taskGroupStmt = @import("checker/concurrency.zig").taskGroupStmt;

    // checker/exprs.zig
    pub const argAlone = @import("checker/exprs.zig").argAlone;
    pub const placeAround = @import("checker/exprs.zig").placeAround;
    pub const argAloneType = @import("checker/exprs.zig").argAloneType;
    pub const argAloneValue = @import("checker/exprs.zig").argAloneValue;
    pub const boolOf = @import("checker/exprs.zig").boolOf;
    pub const emptyTest = @import("checker/exprs.zig").emptyTest;
    pub const callValue = @import("checker/exprs.zig").callValue;
    pub const constOf = @import("checker/exprs.zig").constOf;
    pub const constRead = @import("checker/exprs.zig").constRead;
    pub const constVisible = @import("checker/exprs.zig").constVisible;
    pub const constant = @import("checker/exprs.zig").constant;
    pub const defaultSide = @import("checker/exprs.zig").defaultSide;
    pub const expr = @import("checker/exprs.zig").expr;
    pub const exprAny = @import("checker/exprs.zig").exprAny;
    pub const findConst = @import("checker/exprs.zig").findConst;
    pub const findFn = @import("checker/exprs.zig").findFn;
    pub const floatBits = @import("checker/exprs.zig").floatBits;
    pub const guardFix = @import("checker/exprs.zig").guardFix;
    pub const hidden = @import("checker/exprs.zig").hidden;
    pub const isHandle = @import("checker/exprs.zig").isHandle;
    pub const guardLeave = @import("checker/exprs.zig").guardLeave;
    pub const leaveWord = @import("checker/exprs.zig").leaveWord;
    pub const literalExample = @import("checker/exprs.zig").literalExample;
    pub const literalOf = @import("checker/exprs.zig").literalOf;
    pub const noError = @import("checker/exprs.zig").noError;
    pub const optionalCall = @import("checker/exprs.zig").optionalCall;
    pub const optionalUse = @import("checker/exprs.zig").optionalUse;
    pub const privateFn = @import("checker/exprs.zig").privateFn;
    pub fn scratchAlloc(c: *const Checker) Allocator {
        // A checker for a constant or field default has no enclosing body.
        return c.body_scratch orelse c.arena;
    }

    pub fn appendLocal(c: *Checker, local: LocalDecl) !void {
        try c.locals.append(c.scratchAlloc(), local);
    }

    pub const reaches = @import("checker/exprs.zig").reaches;
    pub const receiverText = @import("checker/exprs.zig").receiverText;
    pub const resultGuard = @import("checker/exprs.zig").resultGuard;
    pub const resultUse = @import("checker/exprs.zig").resultUse;
    pub const seesField = @import("checker/exprs.zig").seesField;
    pub const structCall = @import("checker/exprs.zig").structCall;
    pub const valueExample = @import("checker/exprs.zig").valueExample;
    pub const visible = @import("checker/exprs.zig").visible;

    // checker/vectors.zig
    pub const lanesBinary = @import("checker/vectors.zig").binary;
    pub const lanesMethod = @import("checker/vectors.zig").method;
    pub const lanesNotBool = @import("checker/vectors.zig").notBool;
    pub const lanesOpOk = @import("checker/vectors.zig").opOk;
    pub const lanesTypeCall = @import("checker/vectors.zig").typeCall;
    pub const lanesUnary = @import("checker/vectors.zig").unary;

    // checker/floats.zig
    pub const nanTest = @import("checker/floats.zig").nanTest;

    // checker/flow.zig
    pub const bindNarrowed = @import("checker/flow.zig").bindNarrowed;
    pub const bindUnlimited = @import("checker/flow.zig").bindUnlimited;
    pub const untimedWait = @import("checker/flow.zig").untimedWait;
    pub const Unlimited = @import("checker/flow.zig").Unlimited;
    pub const blockEnd = @import("checker/flow.zig").blockEnd;
    pub const blockStart = @import("checker/flow.zig").blockStart;
    pub const branches = @import("checker/flow.zig").branches;
    pub const branchesEnd = @import("checker/flow.zig").branchesEnd;
    pub const copiedPlace = @import("checker/flow.zig").copiedPlace;
    pub const endAssigned = @import("checker/flow.zig").endAssigned;
    pub const endNarrowing = @import("checker/flow.zig").endNarrowing;
    pub const endText = @import("checker/flow.zig").endText;
    pub const enter = @import("checker/flow.zig").enter;
    pub const exitLoop = @import("checker/flow.zig").exitLoop;
    pub const exprAt = @import("checker/flow.zig").exprAt;
    pub const letText = @import("checker/flow.zig").letText;
    pub const freshName = @import("checker/flow.zig").freshName;
    pub const freshNamed = @import("checker/flow.zig").freshNamed;
    pub const freshAvoiding = @import("checker/flow.zig").freshAvoiding;
    pub const nameFree = @import("checker/flow.zig").nameFree;
    pub const inPlace = @import("checker/flow.zig").inPlace;
    pub const lineOf = @import("checker/flow.zig").lineOf;
    pub const narrow = @import("checker/flow.zig").narrow;
    pub fn freshCpu(c: *Checker) ![]const u8 {
        return if (c.nameFree("cpu", &.{})) "cpu" else c.freshNamed("cpu_work");
    }

    pub fn noteComputeUse(c: *Checker, e: *const ast.Expr) !void {
        if (c.src.in_std or c.sig == null or c.anon or c.diags.trial) return;
        const inner = e.stripParens();
        if (inner.kind == .name) try c.compute_uses.put(c.body_scratch orelse c.arena, inner, {});
    }

    pub fn leastAuthority(c: *Checker, stmts: []const ast.Stmt, params: []const ast.Param) ?ast.Name {
        if (c.compute_uses.count() == 0) return null;
        for (params, c.sig.?.params) |p, sig_param| {
            if (!c.table.list.isIo(sig_param.type)) continue;
            var scan: ComputeUses = .{ .name = p.name.text, .uses = &c.compute_uses };
            ast.walk(stmts, &scan);
            if (scan.compute and !scan.other) return p.name;
        }
        return null;
    }

    const ComputeUses = struct {
        name: []const u8,
        uses: *const std.AutoArrayHashMapUnmanaged(*const ast.Expr, void),
        compute: bool = false,
        other: bool = false,

        pub fn expr(v: *ComputeUses, e: *const ast.Expr) void {
            if (v.other) return;
            if (e.kind == .name and std.mem.eql(u8, e.kind.name, v.name)) {
                if (v.uses.contains(e)) v.compute = true else v.other = true;
            } else e.children(v);
        }
    };

    pub const narrowCall = @import("checker/flow.zig").narrowCall;
    pub const narrowPlace = @import("checker/flow.zig").narrowPlace;
    pub const narrowedBy = @import("checker/flow.zig").narrowedBy;
    pub const narrowedOf = @import("checker/flow.zig").narrowedOf;
    pub const narrowingText = @import("checker/flow.zig").narrowingText;
    pub const narrowings = @import("checker/flow.zig").narrowings;
    pub const notNarrowed = @import("checker/flow.zig").notNarrowed;
    pub const notesHere = @import("checker/flow.zig").notesHere;
    pub const pathOf = @import("checker/flow.zig").pathOf;
    pub const resultLeave = @import("checker/flow.zig").resultLeave;
    pub const viewPlace = @import("checker/flow.zig").viewPlace;
    pub const whereFails = @import("checker/flow.zig").whereFails;
    pub const whyNarrowed = @import("checker/flow.zig").whyNarrowed;

    // checker/format.zig
    pub const byteList = @import("checker/format.zig").byteList;
    pub const debugPrint = @import("checker/format.zig").debugPrint;
    pub const formatCall = @import("checker/format.zig").formatCall;
    pub const formatted = @import("checker/format.zig").formatted;
    pub const interpolation = @import("checker/format.zig").interpolation;
    pub const ownFormat = @import("checker/format.zig").ownFormat;

    // checker/functions.zig
    pub const anonArg = @import("checker/functions.zig").anonArg;
    pub const anonPlace = @import("checker/functions.zig").anonPlace;
    pub const callbackKept = @import("checker/functions.zig").callbackKept;
    pub const callbackUse = @import("checker/functions.zig").callbackUse;
    pub const captureChange = @import("checker/functions.zig").captureChange;
    pub const capturedLater = @import("checker/functions.zig").capturedLater;
    pub const capturedTwice = @import("checker/functions.zig").capturedTwice;
    pub const funcValue = @import("checker/functions.zig").funcValue;
    pub const ownKept = @import("checker/functions.zig").ownKept;
    pub const ownRead = @import("checker/functions.zig").ownRead;

    // checker/held.zig
    pub const discardedCleanup = @import("checker/held.zig").discardedCleanup;
    pub const heldEnd = @import("checker/held.zig").heldEnd;
    pub const heldOnly = @import("checker/held.zig").heldOnly;
    pub const holdFix = @import("checker/held.zig").holdFix;
    pub const holdOf = @import("checker/held.zig").holdOf;
    pub const testedHold = @import("checker/held.zig").testedHold;
    pub const lockProbe = @import("checker/held.zig").lockProbe;
    pub const holdsHeldOnly = @import("checker/held.zig").holdsHeldOnly;
    pub const holdStmt = @import("checker/held.zig").holdStmt;
    pub const holdsCleanup = @import("checker/held.zig").holdsCleanup;

    // checker/habits/containers.zig
    pub const resliceFix = @import("checker/habits/containers.zig").resliceFix;
    pub const inPlaceValue = @import("checker/habits/containers.zig").inPlaceValue;

    // checker/habits/io.zig
    pub const holdsNone = @import("checker/habits/io.zig").holdsNone;
    pub const headerEdit = @import("checker/habits/io.zig").headerEdit;
    pub const missingCapability = @import("checker/habits/io.zig").missingCapability;
    pub const ioFix = @import("checker/habits/io.zig").ioFix;
    pub const fixedBy = @import("checker/habits/io.zig").fixedBy;
    pub const isGenerator = @import("checker/habits/io.zig").isGenerator;
    pub const isStdType = @import("checker/habits/io.zig").isStdType;
    pub const sigWithout = @import("checker/habits/io.zig").sigWithout;
    pub const droppedUsedUp = @import("checker/habits/io.zig").droppedUsedUp;
    pub const bindAndEnd = @import("checker/habits/io.zig").bindAndEnd;
    pub const bindTestAndEnd = @import("checker/habits/io.zig").bindTestAndEnd;
    pub const readUsedUp = @import("checker/habits/io.zig").readUsedUp;
    pub const reportEnded = @import("checker/habits/io.zig").reportEnded;
    pub const reportUnfinished = @import("checker/habits/io.zig").reportUnfinished;
    pub const unfinished = @import("checker/habits/io.zig").unfinished;
    pub const unfinishedAt = @import("checker/habits/io.zig").unfinishedAt;
    pub const usedUpOf = @import("checker/habits/io.zig").usedUpOf;
    pub const writerEnded = @import("checker/habits/io.zig").writerEnded;
    pub const writerIn = @import("checker/habits/io.zig").writerIn;

    // checker/habits/crypto.zig
    pub const hashVariantHabit = @import("checker/habits/crypto.zig").variantHabit;

    // checker/habits/net.zig
    pub const bodyForText = @import("checker/habits/net.zig").bodyForText;
    pub const httpFieldHabit = @import("checker/habits/net.zig").httpFieldHabit;
    pub const httpShapeFix = @import("checker/habits/net.zig").httpShapeFix;
    pub const peerHabit = @import("checker/habits/net.zig").peerHabit;

    // checker/habits/process.zig
    pub const processFieldHabit = @import("checker/habits/process.zig").processFieldHabit;
    pub const stdinVariantHabit = @import("checker/habits/process.zig").stdinVariantHabit;
    pub const signatureVariantHabit = @import("checker/habits/crypto.zig").signatureVariant;
    pub const environHabit = @import("checker/habits/process.zig").environHabit;
    pub const selfFieldHabit = @import("checker/habits/process.zig").selfFieldHabit;

    // checker/habits/tty.zig
    pub const ttyFieldHabit = @import("checker/habits/tty.zig").ttyFieldHabit;
    pub const streamFieldHabit = @import("checker/habits/tty.zig").streamFieldHabit;
    pub const environFieldHabit = @import("checker/habits/process.zig").environFieldHabit;
    pub const environIndexHabit = @import("checker/habits/process.zig").environIndexHabit;

    // checker/habits/time.zig
    pub const deadlineFix = @import("checker/habits/time.zig").deadlineFix;
    pub const refusedSignals = @import("checker/habits/time.zig").refusedSignals;

    // checker/loops.zig
    pub const forStmt = @import("checker/loops.zig").forStmt;
    pub const checkReturn = @import("checker/statements.zig").checkReturn;
    pub const leave = @import("checker/loops.zig").leave;
    pub const pullValue = @import("checker/loops.zig").pullValue;

    // checker/match.zig
    pub const bareVariant = @import("checker/match.zig").bareVariant;
    pub const choiceStmt = @import("checker/match.zig").choiceStmt;
    pub const condition = @import("checker/match.zig").condition;
    pub const doesntFit = @import("checker/match.zig").doesntFit;
    pub const nullArmInPlace = @import("checker/match.zig").nullArmInPlace;
    pub const rejectChoiceValue = @import("checker/match.zig").rejectChoiceValue;
    pub const variantFix = @import("checker/match.zig").variantFix;
    pub const variantList = @import("checker/match.zig").variantList;
    pub const variantOf = @import("checker/match.zig").variantOf;

    // checker/members.zig
    pub const arrayLit = @import("checker/members.zig").arrayLit;
    pub const borrowedLiteral = @import("checker/members.zig").borrowedLiteral;
    pub const letBorrow = @import("checker/calls.zig").letBorrow;
    pub const arrayReceiver = @import("checker/members.zig").arrayReceiver;
    pub const arraySlice = @import("checker/members.zig").arraySlice;
    pub const arrayTypeCall = @import("checker/members.zig").arrayTypeCall;
    pub const attached = @import("checker/members.zig").attached;
    pub const attachedList = @import("checker/members.zig").attachedList;
    pub const ownersOf = @import("checker/members.zig").ownersOf;
    pub const byteLiteral = @import("checker/members.zig").byteLiteral;
    pub const chunksForm = @import("checker/members.zig").chunksForm;
    pub const typeConstant = @import("checker/members.zig").typeConstant;
    pub const typeConstantText = @import("checker/members.zig").typeConstantText;
    pub const f64ConstantText = @import("checker/members.zig").f64ConstantText;
    pub const copyCall = @import("checker/members.zig").copyCall;
    pub const fieldOf = @import("checker/members.zig").fieldOf;
    pub const fieldRead = @import("checker/members.zig").fieldRead;
    pub const habitFix = @import("checker/habits/containers.zig").habitFix;
    pub const entryAssign = @import("checker/habits/containers.zig").entryAssign;
    pub const indexRead = @import("checker/members.zig").indexRead;
    pub const indexStep = @import("checker/members.zig").indexStep;
    pub const indexable = @import("checker/members.zig").indexable;
    pub const laterIndex = @import("checker/members.zig").laterIndex;
    pub const listAsSlice = @import("checker/members.zig").listAsSlice;
    pub const sliceOf = @import("checker/members.zig").sliceOf;
    pub const sliceBounds = @import("checker/members.zig").sliceBounds;
    pub const sliceRead = @import("checker/members.zig").sliceRead;
    pub const stringMethod = @import("checker/members.zig").stringMethod;
    pub const structLit = @import("checker/members.zig").structLit;
    pub const madeByFix = @import("checker/members.zig").madeByFix;
    pub const structOf = @import("checker/members.zig").structOf;
    pub const uncloned = @import("checker/members.zig").uncloned;
    pub const valueCall = @import("checker/members.zig").valueCall;
    pub const writeFields = @import("checker/members.zig").writeFields;

    // checker/moves.zig
    pub const arrive = @import("checker/moves.zig").arrive;
    pub const coerce = @import("checker/moves.zig").coerce;
    pub const copyInto = @import("checker/moves.zig").copyInto;
    pub const copyOf = @import("checker/moves.zig").copyOf;
    pub const noCopy = @import("checker/moves.zig").noCopy;
    pub const pathType = @import("checker/views.zig").pathType;
    pub const copyType = @import("checker/moves.zig").copyType;
    pub const fnExample = @import("checker/moves.zig").fnExample;
    pub const implementFix = @import("checker/moves.zig").implementFix;
    pub const keepCopyFix = @import("checker/moves.zig").keepCopyFix;
    pub const causedBy = @import("checker/moves.zig").causedBy;
    pub const borrowedAs = @import("checker/moves.zig").borrowedAs;
    pub const misfit = @import("checker/moves.zig").misfit;
    pub const move = @import("checker/moves.zig").move;
    pub const moveOut = @import("checker/moves.zig").moveOut;
    pub const moveResult = @import("checker/moves.zig").moveResult;
    pub const moveValue = @import("checker/moves.zig").moveValue;
    pub const checkOwnCall = @import("checker/moves.zig").checkOwnCall;
    pub const checkMark = @import("checker/moves.zig").checkMark;
    pub const judge = @import("checker/moves.zig").judge;
    pub const ownNothing = @import("checker/moves.zig").ownNothing;
    pub const judgeWithin = @import("checker/moves.zig").judgeWithin;
    pub const ownUntaken = @import("checker/moves.zig").ownUntaken;
    pub const ownsJudged = @import("checker/moves.zig").ownsJudged;
    pub const takenText = @import("checker/moves.zig").takenText;
    pub const givenText = @import("checker/moves.zig").givenText;
    pub const neverAssigned = @import("checker/moves.zig").neverAssigned;
    pub const outlivesFixes = @import("checker/moves.zig").outlivesFixes;
    pub const reportMoved = @import("checker/moves.zig").reportMoved;
    pub const reportPart = @import("checker/moves.zig").reportPart;
    pub const reportUnset = @import("checker/moves.zig").reportUnset;
    pub const restore = @import("checker/moves.zig").restore;
    pub const save = @import("checker/moves.zig").save;
    pub const saveWhereFails = @import("checker/moves.zig").saveWhereFails;
    pub const settle = @import("checker/moves.zig").settle;
    pub const sigType = @import("checker/moves.zig").sigType;
    pub const skippable = @import("checker/moves.zig").skippable;
    pub const standsFor = @import("checker/moves.zig").standsFor;
    pub const unmet = @import("checker/moves.zig").unmet;
    pub const unmetFix = @import("checker/moves.zig").unmetFix;
    pub const usePart = @import("checker/moves.zig").usePart;
    pub const withCopy = @import("checker/moves.zig").withCopy;

    // checker/operators.zig
    pub const arrayConversion = @import("checker/operators.zig").arrayConversion;
    pub const binary = @import("checker/operators.zig").binary;
    pub const compilerHashes = @import("checker/operators.zig").compilerHashes;
    pub const conversion = @import("checker/operators.zig").conversion;
    pub const literalSteps = @import("checker/operators.zig").literalSteps;
    pub const cValue = @import("checker/c_names.zig").value;
    pub const cStmt = @import("checker/c_names.zig").stmt;
    pub const cAssigned = @import("checker/c_names.zig").assigned;
    pub const cEnumResult = @import("checker/c_names.zig").enumResult;
    pub const cArgs = @import("checker/c_borrow.zig").args;
    pub const converted = @import("checker/operators.zig").converted;
    pub const hashCall = @import("checker/operators.zig").hashCall;
    pub const ifaceFunction = @import("checker/operators.zig").ifaceFunction;
    pub const joinPart = @import("checker/operators.zig").joinPart;
    pub const nanosOf = @import("checker/operators.zig").nanosOf;
    pub const neverNullFix = @import("checker/operators.zig").neverNullFix;
    pub const notOf = @import("checker/operators.zig").notOf;
    pub const numberTypeCall = @import("checker/operators.zig").numberTypeCall;
    pub const operatorCall = @import("checker/operators.zig").operatorCall;
    pub const recursiveFormat = @import("checker/operators.zig").recursiveFormat;
    pub const rustIntCall = @import("checker/operators.zig").rustIntCall;
    pub const powerHabit = @import("checker/habits/math.zig").powerHabit;
    pub const powerLoop = @import("checker/habits/math.zig").powerLoop;
    pub const spanLiteral = @import("checker/operators.zig").spanLiteral;
    pub const stringTypeCall = @import("checker/operators.zig").stringTypeCall;
    pub const testOf = @import("checker/operators.zig").testOf;
    pub const compoundOperandType = @import("checker/operators.zig").compoundOperandType;
    pub const timeScaleError = @import("checker/operators.zig").timeScaleError;
    pub const timeError = @import("checker/operators.zig").timeError;
    pub const spanOf = @import("checker/operators.zig").spanOf;
    pub const timeSide = @import("checker/operators.zig").timeSide;
    pub const isPoint = @import("checker/operators.zig").isPoint;
    pub const wideShift = @import("checker/operators.zig").wideShift;

    // checker/statements.zig
    pub const GuardTry = @import("checker/statements.zig").GuardTry;
    pub const callFix = @import("checker/statements.zig").callFix;
    pub const checkAssign = @import("checker/statements.zig").checkAssign;
    pub const coalesce = @import("checker/statements.zig").coalesce;
    pub const dropsMarked = @import("checker/statements.zig").dropsMarked;
    pub const dropsResult = @import("checker/statements.zig").dropsResult;
    pub const guardTry = @import("checker/statements.zig").guardTry;
    pub const isStop = @import("checker/statements.zig").isStop;
    pub const leadFix = @import("checker/statements.zig").leadFix;
    pub const mayTryIo = @import("checker/statements.zig").mayTryIo;
    pub const borrowedNarrowed = @import("checker/statements.zig").borrowedNarrowed;
    pub const reportGuardTry = @import("checker/statements.zig").reportGuardTry;
    pub const stmt = @import("checker/statements.zig").stmt;
    pub const typeFixes = @import("checker/typed_locals.zig").typeFixes;
    pub const tryApplies = @import("checker/statements.zig").tryApplies;
    pub const tryAtBinding = @import("checker/statements.zig").tryAtBinding;
    pub const tryValue = @import("checker/statements.zig").tryValue;
    pub const unusedFix = @import("checker/statements.zig").unusedFix;
    pub const unusedValue = @import("checker/statements.zig").unusedValue;
    pub const wrapFix = @import("checker/statements.zig").wrapFix;

    // checker/views.zig
    pub const bindView = @import("checker/views.zig").bindView;
    pub const boundView = @import("checker/views.zig").boundView;
    pub const copiedView = @import("checker/views.zig").copiedView;
    pub const endBorrowed = @import("checker/views.zig").endBorrowed;
    pub const endViews = @import("checker/views.zig").endViews;
    pub const changedPlace = @import("checker/views.zig").changedPlace;
    pub const writeBacking = @import("checker/views.zig").writeBacking;
    pub const noteIndirectWrite = @import("checker/views.zig").noteIndirectWrite;
    pub const fixedCall = @import("checker/views.zig").fixedCall;
    pub const givenOf = @import("checker/views.zig").givenOf;
    pub const givenTwice = @import("checker/views.zig").givenTwice;
    pub const heldPaths = @import("checker/views.zig").heldPaths;
    pub const literalView = @import("checker/views.zig").literalView;
    pub const heldRead = @import("checker/views.zig").heldRead;
    pub const heldReadValue = @import("checker/views.zig").heldReadValue;
    pub const inCall = @import("checker/views.zig").inCall;
    pub const inFix = @import("checker/views.zig").inFix;
    pub const inBorrowedPlace = @import("checker/views.zig").inBorrowedPlace;
    pub const laterUse = @import("checker/views.zig").laterUse;
    pub const laterChanges = @import("checker/views.zig").laterChanges;
    pub const borrowArg = @import("checker/views.zig").borrowArg;
    pub const borrowFirst = @import("checker/views.zig").borrowFirst;
    pub const mutArgFix = @import("checker/views.zig").mutArgFix;
    pub const borrowable = @import("checker/views.zig").borrowable;
    pub const borrowedChange = @import("checker/views.zig").borrowedChange;
    pub const borrowedRef = @import("checker/views.zig").borrowedRef;
    pub const mayFail = @import("checker/views.zig").mayFail;
    pub const narrowedMismatch = @import("checker/views.zig").narrowedMismatch;
    pub const ownedVar = @import("checker/views.zig").ownedVar;
    pub const ownerType = @import("checker/views.zig").ownerType;
    pub const placeExpr = @import("checker/views.zig").placeExpr;
    pub const reportHeld = @import("checker/views.zig").reportHeld;
    pub const shapeFix = @import("checker/views.zig").shapeFix;
    pub const shapeMismatch = @import("checker/views.zig").shapeMismatch;
    pub const unnarrowed = @import("checker/views.zig").unnarrowed;
    pub const viewFirst = @import("checker/views.zig").viewFirst;
    pub const viewIn = @import("checker/views.zig").viewIn;
    pub const namePlace = @import("checker/views.zig").namePlace;
    pub const writableLet = @import("checker/views.zig").writableLet;
    pub const viewMoved = @import("checker/views.zig").viewMoved;
    pub const viewReturn = @import("checker/views.zig").viewReturn;
    pub const placeReturn = @import("checker/places.zig").placeReturn;
    pub const isPlaceCall = @import("checker/places.zig").isPlaceCall;
    pub const namedCall = @import("checker/places.zig").namedCall;
    pub const readOnlyPlace = @import("checker/places.zig").readOnlyPlace;
    pub const resultText = @import("checker/places.zig").resultText;
    pub const standPlace = @import("checker/places.zig").standPlace;
    pub const triedPlace = @import("checker/places.zig").triedPlace;
    pub const standBorrowed = @import("checker/places.zig").standBorrowed;
    pub const madeAt = @import("checker/places.zig").madeAt;
    pub const madeFor = @import("checker/places.zig").madeFor;
    pub const callNoteSince = @import("checker/places.zig").callNoteSince;
    pub const viewsHere = @import("checker/views.zig").viewsHere;
    pub const viewsOwnedToo = @import("checker/views.zig").viewsOwnedToo;
    pub const withinOf = @import("checker/views.zig").withinOf;

    // checker/written_types.zig
    pub const isParam = @import("checker/written_types.zig").isParam;
    pub const lengthOf = @import("checker/written_types.zig").lengthOf;
    pub const moves = @import("checker/written_types.zig").moves;
    pub const namesType = @import("checker/written_types.zig").namesType;
    pub const primitive = @import("checker/written_types.zig").primitive;
    pub const resolveType = @import("checker/written_types.zig").resolveType;
    pub const resolveTypeOver = @import("checker/written_types.zig").resolveTypeOver;
    pub const typeNamed = @import("checker/written_types.zig").typeNamed;
    pub const typeScope = @import("checker/written_types.zig").typeScope;
    pub const viewType = @import("checker/written_types.zig").viewType;

    /// A parameter or a local of the body. What one subject alone knows of it is a field,
    /// `l.loop`, `l.views`, …, whose struct is the `LocalState` at the top of the subject's
    /// file.
    pub const LocalDecl = struct {
        name: []const u8,
        type: Type,
        /// Offset of the name.
        start: u32,
        line: u32,
        /// A `var`, or a `mut` or `own` parameter: what can be assigned and borrowed with `mut`.
        mutable: bool,
        /// A parameter that doesn't own its value: one taken read-only or `mut`. An `own`
        /// parameter is not one: it is checked as a local the function owns.
        param: bool,
        /// A parameter taken `mut`, whose value the function borrows from the caller, who sees the changes. It is
        /// `mutable` too.
        mut_param: bool = false,
        /// A parameter taken `own`, whose value the caller gave away: `mutable`, and not
        /// `param`. Dropping it is a use, so it gets no warning when it is never read.
        own_param: bool = false,
        /// A parameter named `_`, which binds nothing.
        discard: bool = false,
        /// Offset of the `var` of a local declared with one.
        var_start: ?u32 = null,
        /// Declared with Go's `x := v`, reported once the body is checked, when whether it
        /// changes says `let` or `var`.
        short_decl: ?short_decl.Pending = null,
        /// The end of the declaration of a local.
        decl_end: u32 = 0,
        /// The text of the call that is the local's value, if it is one.
        call: ?[]const u8 = null,
        /// A local's declaration and checked value, for the fix when it is never read.
        bound: ?struct { decl: ast.Local, value: *const C.Expr } = null,
        assigned_call: ?[]const u8 = null,
        /// Where it is first read or written, for an error at a read an anonymous function
        /// makes (see `anonFunction`).
        first_use: ?u32 = null,
        /// Declared in code that can't be reached.
        in_unreachable_code: bool = false,
        /// The number of expressions checked so far that use its value.
        reads: u32 = 0,
        /// Declared in a block that has ended, so not visible.
        hidden: bool = false,
        /// The number of assignments to it checked so far, and of borrows of it, or of a
        /// part of it, with `mut` or `->`.
        writes: u32 = 0,
        /// Changes through a different name, or inside a shared mutex. These are
        /// capture effects, not evidence that this name itself needs to be writable.
        indirect_writes: u32 = 0,
        /// The number of moves out of it checked so far, of the whole or of a part.
        moves: u32 = 0,
        /// The state of its value at the point being checked.
        flow: Flow = .{},
        /// Set for a writable `let`, a name of a place in another value (see `Binding`).
        binding: ?Binding = null,
        /// Declared `let name: Type`, with no value: assigned once on each path after it
        /// (see `Unset`).
        once: bool = false,
        /// For such a `let`: it has had an error about its one assignment, so it gets no
        /// more.
        once_failed: bool = false,
        /// Every part of it moved out anywhere in the body, by its path (see `C.Local`).
        parts: []const []const C.Part = &.{},
        /// The statements it is declared in, by their first, for the error when it is
        /// assigned there with no branch between.
        list: ?[*]const ast.Stmt = null,
        /// For such a `let`: the statements after it in its block, where a fix finds it
        /// given away (see `moves.refuse`).
        after: []const ast.Stmt = &.{},
        /// The error at a read where nothing had assigned it, by its index in the list, to
        /// say so if nothing assigns it anywhere.
        read_error: ?usize = null,
        /// The last `unassigned` error at a read of it, by its index in the list; and
        /// whether that read borrows it with `mut` or `->`, which that error's fix says it
        /// needs `var` for.
        unset_error: ?usize = null,
        unset_borrowed: bool = false,
        /// A local given a copy of plain data read out of a place the function can change,
        /// as `entries[i]` in `let e = entries[i]`: the place as written. A change to the
        /// local is not a change to the place (design/memory.md, Costs accepted), so the
        /// fix of a change to a `let` of it, or of a `var` of it changed and never read,
        /// changes the place instead. `first_change` is the first assignment to the local,
        /// rewritten to change the place, as `entries[i].val = 5`.
        copied_from: ?[]const u8 = null,
        first_change: ?[]const u8 = null,
        /// An `io` known to have no time limit on its chain, as `main`'s (see `unlimitedIo`).
        unlimited: ?Unlimited = null,
        /// The first local of the block it is declared in (see `Checker.block_start`).
        block_start: usize = 0,

        // What a subject knows of the local, declared at the top of its file.
        loop: @import("checker/loops.zig").LocalState = .{},
        views: @import("checker/views.zig").LocalState = .{},
        tasks: @import("checker/concurrency.zig").LocalState = .{},
        anon: @import("checker/functions.zig").LocalState = .{},
        held: @import("checker/held.zig").LocalState = .{},
        unfinished: @import("checker/habits/io.zig").LocalState = .{},
        literal: @import("checker/literal_uses.zig").LocalState = .{},

        pub fn uses(l: LocalDecl) u32 {
            return l.reads + l.writes + l.moves;
        }

        /// Whether it is the value of `for let x = value` (see `ast.For.pull`).
        pub fn pulled(l: LocalDecl) bool {
            return l.bound != null and l.bound.?.decl.pull;
        }
    };

    /// A name bound by a pattern of a `match`: a view of a field of the value matched, or a
    /// copy if the field is a number, a `bool` or a function value (see `boundInPlace`).
    pub const Binding = struct {
        /// The named writable place and the position of its `let` or call.
        subject: []const u8,
        match_at: u32,
        /// Of a writable `let` of a call that hands out a place (see `C.Place`), the
        /// function, by index in the table's signatures; with `maybe`, of a `?mut V`.
        call: ?u32 = null,
        maybe: bool = false,
        /// Named by nothing: the place a call hands out, changed where it stands, as
        /// `tree->at(k).n += 1` (see `places.standPlace`); `subject` is the call as written.
        stands: bool = false,
        /// The locals moved, or with a part moved, on some path to the `let`: no copy of
        /// one made before it stands in for a read of it.
        missing: []const u32 = &.{},

        pub fn binder(_: Binding) []const u8 {
            return "a writable `let`";
        }

        pub fn binderLine(b: Binding) []const u8 {
            return if (b.stands) "the call" else "the `let`";
        }
    };

    /// A use of `local` whose value came unchanged from the head of the loop at `depth`
    /// and of each loop inside it. It is an error if a pass of one of them ends with the
    /// value moved, or a part it uses (`names`, and see `meets`) moved.
    pub const PendingUse = struct { local: u32, at: u32, depth: u32, names: []const []const u8 = &.{}, assign: bool = false, capture: bool = false };

    /// A loop being checked, at `depth` (the outermost is 1).
    pub const LoopFlow = struct {
        /// A direct receive in this loop's null test, if it has one.
        receive_drain: ?@import("checker/concurrency.zig").ReceiveDrain = null,
        depth: u32,
        /// The offset of its `for`.
        at: u32,
        /// The changes checked before it (see `change_log`).
        changes: usize = 0,
        /// What each task spawned in it borrows, for a block it is the outermost loop of, with the
        /// block as a message names it and its group's local (see `loopBorrows`).
        borrows: []const struct { group: []const u8, gi: u32 = 0, borrow: TaskBorrow } = &.{},
        /// The locals declared before the loop.
        locals: usize,
        /// The first of `pending_uses` made in the loop.
        uses: usize,
        /// The state at each `break`, and at each `continue`, joined.
        breaks: ?State = null,
        continues: ?State = null,
        /// Its narrowing, which each `break` adds a path out to, and for a range loop,
        /// each `continue` too: it ends the last pass.
        exits: *Branches,
        is_range: bool,
        /// The paths to its next pass, or to its step: the end of the body and each
        /// `continue` (see `repeat`).
        passes: *std.ArrayList(Pass),
        /// The buffered writers declared before it that hold no value as it starts: a pass
        /// that ends with one holding a value would give it to the next unfinished (see
        /// `loopEnd`).
        ended: []const u32 = &.{},
        /// Of those, the ones that may hold a writer and hold their null or their error
        /// as it starts, which a later pass may test: one that a pass ends holding a
        /// writer is added to `held`, and the loop is walked again (see `repeat`).
        none: []const u32 = &.{},
        held: *std.ArrayList(u32),
    };

    /// Whether an error, not a warning, was reported since there were `n`.
    pub fn erredSince(c: *Checker, n: usize) bool {
        for (c.diags.items.items[n..]) |d| if (!d.warning) return true;
        return false;
    }

    pub fn report(c: *Checker, offset: u32, name: []const u8, message: []const u8, fix: ?[]const u8) !void {
        try c.diags.add(c.src, offset, name, message, fix);
    }

    /// The compiler recognizes the call, but a replacement std may lack its implementation.
    pub fn requiredMethod(c: *Checker, t: Type, name: ast.Name) !?u32 {
        const found = if (t.namedIndex()) |s| c.table.findAttached(s, name.text) else c.table.findBuiltin(t, name.text);
        if (found == null) try missingBuiltin(c.diags, c.src, name.start, try c.print("{s}.{s}", .{ try c.tn(t), name.text }));
        return found;
    }

    pub fn warn(c: *Checker, offset: u32, name: []const u8, message: []const u8, fix: ?[]const u8) !void {
        try c.warnings.warn(c.src, offset, name, message, fix);
    }

    /// Warns with the fix `e` (see `fixOf`).
    pub fn warnEdit(c: *Checker, offset: u32, name: []const u8, message: []const u8, e: Edit) !void {
        try c.warnFix(offset, name, message, try c.fixOf(e));
    }

    /// Warns with the fix `f`, words and the edit where it is one.
    pub fn warnFix(c: *Checker, offset: u32, name: []const u8, message: []const u8, f: Fix) !void {
        try c.warnings.addEdit(c.src, offset, name, message, f.text, f.edit);
        c.warnings.items.items[c.warnings.items.items.len - 1].warning = true;
        c.warnings.items.items[c.warnings.items.items.len - 1].typed_fix = f.typed;
        c.warnings.items.items[c.warnings.items.items.len - 1].kept = f.kept;
    }

    /// A fix that is an edit: `text` in place of the bytes `start..end`, which the fix says
    /// to write, and the import and the `io` it needs (see `diag.Diagnostic.edit`).
    pub const Edit = struct {
        start: u32,
        end: u32,
        text: []const u8,
        /// The module `text` names, as `std::fs`, by its last name, `fs::`: `fixOf` writes
        /// it as the file binds it (`FileScope.fixModule`), imported where the file doesn't
        /// import it, under an alias where another import has its last name. Any module
        /// the file imports under an alias is written so too.
        import: ?[]const u8 = null,
        /// A second module, when the replacement calls into two modules.
        import_also: ?[]const u8 = null,
        /// `text` passes `io`, which the body declares where it has none.
        io: bool = false,
        /// `text` passes `cpu`, which the body derives from its `io`, or declares, where it
        /// has none.
        cpu: bool = false,
        /// `text` passes a `std::IoError` up with `try`, to a result the function declares
        /// where it has none. Set by `callFix`, which decides the `try`.
        fails: bool = false,
        /// What the fix says before the code, and after it, before the import: "write ",
        /// ", with the longest line the stream may send for 4096".
        lead: []const u8 = "write ",
        note: []const u8 = "",
        /// More of the edit, which `note` says in words.
        also: []const diag.Piece = &.{},
        /// `text` is a product, as `x * x`, which needs parentheses only after `*`, `/` or
        /// `%`, which would take its left side first, before `.` or `[`, and beside a bitwise
        /// operator, which takes no arithmetic beside it unparenthesised.
        product: bool = false,
        /// A piece of a signature or of a statement, as the `let x =` of one, not an
        /// expression to parenthesize in its context.
        fragment: bool = false,
        /// Each `let` and `var` it writes was typed where it was built (see `Fix.typed`).
        typed: bool = false,
        /// Code of the file the fix keeps as it is, as `x` in `i64.parse(x)` for `atoi(x)`:
        /// `text` is what it writes before that code and `after` what it writes after, and
        /// the edit is the pieces around it (see `around`).
        keep: ?[2]u32 = null,
        after: []const u8 = "",

        /// An edit that writes `text` in place of `e`.
        pub fn of(e: *const ast.Expr, written: []const u8) Edit {
            return .{ .start = e.start, .end = e.end, .text = written };
        }

        /// An edit that writes `before`, `kept` as it is and `after` in place of `e`. A fix
        /// of a value nested in its own error, `atoi(atoi(…))`, keeps the code of the next,
        /// so each fix costs what it writes, not a copy of the code it keeps: errors along
        /// one long line cost what they cost on short lines.
        pub fn around(e: *const ast.Expr, before: []const u8, kept: *const ast.Expr, after: []const u8) Edit {
            return .{ .start = e.start, .end = e.end, .text = before, .keep = .{ kept.start, kept.end }, .after = after };
        }
    };

    /// Where a fix declares `io` on the body's function or test, and the span of its result,
    /// empty after its `)` for none; a function's header as declared, for a fix that writes
    /// it, or a test's declaration; and the start of its first statement, where a fix writes
    /// a line the body starts with.
    pub const Header = struct { io: diag.Piece, ret: [2]u32, decl: ?ast.FnHeader = null, test_decl: ?ast.Test = null, first: ?u32 = null };

    /// A fix in words, and as an edit where it is one (see `Edit`).
    pub const Fix = struct {
        text: []const u8,
        edit: []const diag.Piece = &.{},
        /// Each `let` and `var` it writes was typed where it was built, from the type its
        /// value has (`typed_locals.binding`), so the scan of fixes (`typeFixes`) leaves it.
        typed: bool = false,
        /// The code of the file `edit` keeps (`diag.Diagnostic.kept`).
        kept: ?[2]u32 = null,
    };

    /// `e` as a fix: "write `…`", its note, then the import and the `io` it needs, each with
    /// its piece of the edit.
    pub fn fixOf(c: *Checker, edit: Edit) !Fix {
        var e = edit;
        const file = c.src.text;
        // Each module the edit names, by the name the file binds it to, or will.
        var lines: [3][]const u8 = undefined;
        var n: usize = 0;
        var renames: std.ArrayList(Rename) = .empty;
        for ([_]?[]const u8{ e.import, e.import_also }) |import| {
            const m = c.file.modules.find(import orelse continue).?;
            const bind = try c.file.fixModule(c.arena, m);
            if (try bind.importLine(c.arena)) |line| {
                lines[n] = line;
                n += 1;
            }
            try renames.append(c.arena, .{ .m = m, .to = bind.name });
        }
        // A module the file imports under an alias, which the code names by its last name,
        // as a type's name does: `http::SameSite` of `std::http` imported as `h`.
        for (c.file.binds, 0..) |b, k| {
            const bind = b orelse continue;
            const m: u32 = @intCast(k);
            for (renames.items) |r| {
                if (r.m == m or std.mem.eql(u8, c.file.modules.last(r.m), c.file.modules.last(m))) break;
            } else try renames.append(c.arena, .{ .m = m, .to = bind });
        }
        // Code kept that would be written otherwise is written out whole: a module it names
        // by a last name the fix writes otherwise, a `try` it may start with, a `let`'s
        // value the fix may write again, or a `let` or `var` of its own, as in an anonymous
        // function's body, which the fix's words and edit show typed (`typeFixes`).
        const kept = if (e.keep) |k| file[k[0]..k[1]] else "";
        if (e.keep != null) {
            const holds = @import("checker/typed_locals.zig").holds;
            const declares = holds(kept, "let ") or holds(kept, "var ");
            const renamed = for (renames.items) |r| {
                const last = c.file.modules.last(r.m);
                if (!std.mem.eql(u8, last, r.to) and (try qualifiedBy(c.arena, kept, last)).len > 0) break true;
            } else false;
            const value = if (c.statement.untyped_let) |u| e.start == u.value.start and e.end == u.value.end else false;
            const starts_try = e.text.len < 4 and std.mem.startsWith(u8, "try ", e.text) and std.mem.startsWith(u8, kept, "try "[e.text.len..]);
            if (renamed or value or starts_try or declares) {
                e.text = try c.print("{s}{s}{s}", .{ e.text, kept, e.after });
                e.keep = null;
                e.after = "";
            }
        }
        // Where it names a module whose last name another module the file imports has,
        // and can't tell which it names, it is no edit.
        var unsure: ?*const Rename = null;
        e.text = try c.requalify(e.text, file[e.start..e.end], renames.items, &unsure);
        e.after = try c.requalify(e.after, file[e.start..e.end], renames.items, &unsure);
        const also = try c.arena.dupe(diag.Piece, e.also);
        for (also) |*p| p.text = try c.requalify(p.text, file[p.start..p.end], renames.items, &unsure);
        e.also = also;
        // The note's words, which may name either.
        var either: ?*const Rename = null;
        e.note = try c.requalify(e.note, "", renames.items, &either);
        if (unsure) |r| e.note = try c.print("{s}, in which each `{s}::` that names `{s}` is `{s}::`", .{ e.note, c.file.modules.last(r.m), c.file.modules.path(r.m), r.to });
        // A `try` the code already stands after isn't written again.
        const before = std.mem.trimEnd(u8, file[0..e.start], " ");
        if (std.mem.startsWith(u8, e.text, "try ") and std.mem.endsWith(u8, before, "try") and (before.len == 3 or !isNameByte(before[before.len - 4]))) e.text = e.text[4..];
        // The value of a `let` without a type made a literal given one, `u32(3)`, is written
        // as the formatter writes it, the type on the name: `let a: u32 = 3`.
        if (c.statement.untyped_let) |u| if (e.start == u.value.start and e.end == u.value.end) if (try typedLiteralText(c, e.text)) |t| {
            e.start = u.span[0];
            e.end = u.span[1];
            e.text = try c.print("{s}: {s} = {s}", .{ u.decl, t.type, t.literal });
        };
        // An operation in place of an operand is put in parentheses.
        const after = std.mem.trimStart(u8, file[e.end..], " ");
        const wrap = if (e.product)
            (before.len > 0 and std.mem.indexOfScalar(u8, "*/%", before[before.len - 1]) != null) or (after.len > 0 and (after[0] == '.' or after[0] == '[')) or bitwiseBeside(before, after)
        else
            afterOperator(before) or beforeOperator(after);
        if (!e.fragment and wrap and writesOperator(e.text, kept, e.keep != null, e.after)) {
            if (e.keep != null) {
                e.text = try c.print("({s}", .{e.text});
                e.after = try c.print("{s})", .{e.after});
            } else e.text = try c.print("({s})", .{e.text});
        }
        var pieces: std.ArrayList(diag.Piece) = .empty;
        if (e.keep) |k| {
            if (e.start < k[0] or e.text.len > 0) try pieces.append(c.arena, .{ .start = e.start, .end = k[0], .text = e.text });
            if (k[1] < e.end or e.after.len > 0) try pieces.append(c.arena, .{ .start = k[1], .end = e.end, .text = e.after });
        } else try pieces.append(c.arena, .{ .start = e.start, .end = e.end, .text = e.text });
        try pieces.appendSlice(c.arena, e.also);
        const header = try c.headerEdit(if (e.io) .io else if (e.cpu) .cpu else null, e.fails);
        // A header that can't take the `io` the code passes leaves it nowhere to be written.
        if (header.instead) |words| return .{ .text = words, .typed = e.typed };
        // First, so that a line the body starts with, `let cpu = io.cpu()`, goes before
        // an edit that starts where its first statement does (`diag.applyEdit` keeps the
        // order of pieces at one offset).
        try pieces.insertSlice(c.arena, 0, header.pieces);
        // The imports the edit needs, in one piece, so that two don't meet at one place:
        // The modules the expression names, and `std` for a changed header.
        if (header.pieces.len > 0 and !c.file.imported(Modules.root) and !std.mem.eql(u8, e.import orelse "", "std")) {
            lines[n] = "import std";
            n += 1;
        }
        const import = switch (n) {
            0 => "",
            1 => try c.print(", with `{s}` at the top of the file", .{lines[0]}),
            2 => try c.print(", with `{s}` and `{s}` at the top of the file", .{ lines[0], lines[1] }),
            3 => try c.print(", with `{s}`, `{s}` and `{s}` at the top of the file", .{ lines[0], lines[1], lines[2] }),
            else => unreachable,
        };
        if (n > 0) try pieces.append(c.arena, try c.file.importPiece(c.arena, try std.mem.join(c.arena, "\n", lines[0..n])));
        // An import whose last use the edit removes goes with it, or it is unused.
        var unused: []const u8 = "";
        if (try c.file.leftUnused(c.arena, pieces.items)) |gone| {
            try pieces.append(c.arena, gone.piece);
            unused = try c.print(", and remove `{s}`: nothing else in this file uses `{s}`", .{ gone.line, gone.bind });
        }
        // Code kept is shown as the renderer cuts it (`List.quote`), not copied whole.
        const code = if (e.keep != null) try c.diags.quoteParts(&.{ e.text, kept, e.after }) else e.text;
        const words = try c.print("{s}`{s}`{s}{s}{s}{s}", .{ e.lead, code, e.note, import, unused, header.text });
        // Code with a part left to the writer, as `if x { … }`, or a header fixed from
        // outside, is no edit. Code kept from the file is the writer's own.
        if (std.mem.indexOf(u8, e.text, "…") != null or std.mem.indexOf(u8, e.after, "…") != null or !header.edit or unsure != null) return .{ .text = words, .typed = e.typed };
        return .{ .text = words, .edit = pieces.items, .typed = e.typed, .kept = e.keep };
    }

    /// A module code a fix writes names by its last name, written `to::` (see `fixOf`).
    const Rename = struct { m: u32, to: []const u8 };

    /// `code` a fix writes in place of `kept`, with each module of `renames` named by its
    /// `to`, where `code` names it by its last name. Where another module the file imports
    /// has that name, `last::x` is `renames`' module's when only it has `x`, and stays as it
    /// is when only the other has `x`, as code kept from the file does; where both have it,
    /// it is `renames`' module's unless `kept` writes `last::`, which leaves it as it is and
    /// sets `unsure`.
    fn requalify(c: *Checker, code: []const u8, kept: []const u8, renames: []const Rename, unsure: *?*const Rename) ![]const u8 {
        const At = struct { k: u32, r: *const Rename };
        var at: std.ArrayList(At) = .empty;
        for (renames) |*r| {
            const last = c.file.modules.last(r.m);
            if (std.mem.eql(u8, last, r.to)) continue;
            const other = c.file.lookup(last);
            for (try qualifiedBy(c.arena, code, last)) |k| {
                if (other != null and other.? != r.m) {
                    const after = code[k + last.len + 2 ..];
                    var end: usize = 0;
                    while (end < after.len and isNameByte(after[end])) end += 1;
                    const mine = c.moduleHas(r.m, after[0..end]);
                    if (mine == c.moduleHas(other.?, after[0..end])) {
                        if ((try qualifiedBy(c.arena, kept, last)).len > 0) {
                            unsure.* = r;
                            continue;
                        }
                    } else if (!mine) continue;
                }
                try at.append(c.arena, .{ .k = k, .r = r });
            }
        }
        if (at.items.len == 0) return code;
        std.mem.sort(At, at.items, {}, struct {
            fn less(_: void, a: At, b: At) bool {
                return a.k < b.k;
            }
        }.less);
        var out: std.ArrayList(u8) = .empty;
        var k: usize = 0;
        for (at.items) |x| {
            try out.print(c.arena, "{s}{s}", .{ code[k..x.k], x.r.to });
            k = x.k + c.file.modules.last(x.r.m).len;
        }
        try out.appendSlice(c.arena, code[k..]);
        return out.items;
    }

    /// The type and the literal of `code` when it is a literal given a type by a conversion,
    /// as `u32(3)`, which the formatter moves to a `let`'s name (`parser.typedLiteral`).
    fn typedLiteralText(c: *Checker, code: []const u8) !?struct { type: []const u8, literal: []const u8 } {
        if (std.mem.indexOfScalar(u8, code, '(') == null) return null;
        const line = try c.print("let x = {s}", .{code});
        const lexed = try lexer.tokenize(c.arena, line);
        var src: diag.Source = try .init(c.arena, c.src.name, line);
        var diags: diag.List = .{ .arena = c.arena, .trial = true };
        const l = (try @import("parser.zig").parseLocalAlone(c.arena, &src, lexed.tokens, &diags)) orelse return null;
        const v = l.value orelse return null;
        if (v.end != line.len) return null;
        const call = @import("parser.zig").typedLiteral(v) orelse return null;
        const arg = call.args[0].stripParens();
        return .{ .type = call.callee.text, .literal = line[arg.start..arg.end] };
    }

    /// `e` as a fix, an edit only where `exact`: where the code has every value it needs, and
    /// no name that stands for one, as `n` in `xs->reserve(n)`.
    pub fn fixIf(c: *Checker, exact: bool, e: Edit) !Fix {
        const f = try c.fixOf(e);
        return if (exact) f else .{ .text = f.text };
    }

    /// Reports an error whose fix is `e` (see `fixOf`).
    pub fn reportEdit(c: *Checker, offset: u32, name: []const u8, message: []const u8, e: Edit) !void {
        try c.reportFix(offset, name, message, try c.fixOf(e));
    }

    pub fn reportFix(c: *Checker, offset: u32, name: []const u8, message: []const u8, f: Fix) !void {
        try c.diags.addEdit(c.src, offset, name, message, f.text, f.edit);
        c.diags.items.items[c.diags.items.items.len - 1].typed_fix = f.typed;
        c.diags.items.items[c.diags.items.items.len - 1].kept = f.kept;
    }

    /// Declares parameter `sp` of the body's function, named `name`. One named `_` binds
    /// nothing, so it is never visible.
    pub fn declareParam(c: *Checker, name: ast.Name, sp: Signature.Param) !void {
        const callback = sp.borrowedCallback(c.table.list);
        if (std.mem.eql(u8, name.text, "_")) {
            try c.appendLocal(.{ .name = "_", .type = sp.type, .start = name.start, .line = c.src.lineCol(name.start).line, .mutable = false, .param = !sp.own, .mut_param = sp.mut, .own_param = sp.own, .hidden = true, .discard = true, .anon = .{ .callback = callback }, .block_start = c.block_start });
            return;
        }
        const i = try c.declare(name, sp.type, sp.mut or sp.own, .parameter);
        c.locals.items[i].mut_param = sp.mut;
        // An `own` parameter is a local the function owns, as a `var` is.
        c.locals.items[i].param = !sp.own;
        c.locals.items[i].own_param = sp.own;
        c.locals.items[i].anon.callback = callback;
        c.locals.items[i].anon.param = c.anon;
        if (sp.own) if (c.writerIn(sp.type)) |wraps| {
            c.locals.items[i].unfinished.writer = true;
            c.locals.items[i].unfinished.wraps = wraps;
        };
    }

    /// Checks the end of the body of `s`, its statements `stmts`, which ends at `end`: one
    /// that returns a value returns on every path, and the end of a `!E` one returns
    /// success, which is added to `out`.
    pub fn bodyEnd(c: *Checker, s: *const Signature, stmts: []const ast.Stmt, end: u32, out: *std.ArrayList(C.Stmt)) !void {
        const ret = s.ret orelse .err;
        const t = try c.tn(ret);
        if (ret.isUnion() and ret.unionValue() == .void) {
            try out.append(c.arena, .{ .ret = .{ .value = try c.new(ret, .{ .ok = null }), .loc = c.loc(end) } });
        } else if (ret != .err) if (fallOff(c.match.dead_arms.items, stmts, end)) |f| switch (f.kind) {
            .no_else => try c.report(f.at, "missing-return", try c.print("`{s}` returns {f}, but when no condition of this `if` holds, its body ends without a `return`", .{ try c.named(s), diag.an(t) }), try c.print("add `return` and {f} value after the `if`", .{diag.an(t)})),
            .loop_ends => try c.report(f.at, "missing-return", try c.print("`{s}` returns {f}, but when this loop ends, its body ends without a `return`", .{ try c.named(s), diag.an(t) }), try c.print("add `return` and {f} value after the loop", .{diag.an(t)})),
            .loop_breaks => try c.report(f.at, "missing-return", try c.print("`{s}` returns {f}, but when a `break` leaves this loop, its body ends without a `return`", .{ try c.named(s), diag.an(t) }), try c.print("add `return` and {f} value after the loop", .{diag.an(t)})),
            .arm_end => try c.report(f.at, "missing-return", try c.print("`{s}` returns {f}, but this arm of the `match` ends without a `return`", .{ try c.named(s), diag.an(t) }), try c.print("end the arm with `return` and {f} value", .{diag.an(t)})),
            .block_end => if (f.at != end) {
                try c.report(f.at, "missing-return", try c.print("`{s}` returns {f}, but this block of an `if` ends without a `return`", .{ try c.named(s), diag.an(t) }), try c.print("end the block with `return` and {f} value", .{diag.an(t)}));
            } else {
                try c.report(end, "missing-return", try c.print("`{s}` returns {f}, but its body doesn't end in a `return`", .{ try c.named(s), diag.an(t) }), try c.print("end it with `return` and {f} value", .{diag.an(t)}));
            },
        };
    }

    /// Whether the local `d` is a name a loop gives that isn't a copy, read where it
    /// lies: C holds its address. A piece of a string, worked out each pass, is held by
    /// value.
    fn readInPlace(c: *Checker, d: LocalDecl) bool {
        return !d.mut_param and !writable(d) and d.loop.item != null and !isRun(d) and d.loop.role != .yielded and c.viewType(d.type);
    }

    /// Whether C holds the local `d` as the address of the caller's place: a `mut`
    /// parameter, or the item of a `for x in mut xs`. A run of `chunks` is a slice held by value.
    fn mutByRef(d: LocalDecl) bool {
        return d.mut_param and !isRun(d);
    }

    pub fn mutItem(d: LocalDecl) bool {
        return if (d.loop.each) |x| x.mut else false;
    }

    pub fn isRun(d: LocalDecl) bool {
        return if (d.loop.each) |x| x.run else false;
    }

    /// The names of the loop that binds the item `d`, for a fix that rewrites its header:
    /// `x`, or `i, x` where it names the index too.
    pub fn loopNamesOf(c: *Checker, d: LocalDecl) ![]const u8 {
        return if (d.loop.other) |o| c.print("{s}, {s}", .{ o, d.name }) else d.name;
    }

    /// Whether a spawned task in group `gi` can borrow `x` through an interface until the
    /// group's closing brace: a local declared before the group, a local reached by address,
    /// or a projection of one. The interface would outlive a temporary or a local of the block.
    pub fn keptForTask(c: *Checker, x: *const C.Expr, gi: u32) bool {
        return switch (x.kind) {
            .local => |i| i <= gi or writable(c.locals.items[i]) or mutByRef(c.locals.items[i]) or c.readInPlace(c.locals.items[i]),
            .field => |f| c.keptForTask(f.object, gi),
            .list_index => |ix| ix.at.of != .array or c.keptForTask(ix.object, gi),
            .payload => |inner| c.keptForTask(inner, gi),
            else => false,
        };
    }

    /// The body's locals for lowering. Copy values, not addresses of
    /// local records. The name and part paths already have program lifetime.
    pub fn checkedLocals(c: *Checker) ![]C.Local {
        const locals = try c.arena.alloc(C.Local, c.locals.items.len);
        for (c.locals.items, locals, 0..) |d, *l, i| {
            const in_place = c.readInPlace(d);
            // The data of a `lock` is named as its mutex is written, which C can't name.
            l.* = .{ .type = d.type, .mutable = d.mutable, .once = d.once, .by_ref = mutByRef(d) or writable(d) or in_place, .read_only = in_place, .own = d.own_param, .parts = d.parts, .callback = d.anon.callback, .group = d.tasks.group != null, .lock = d.tasks.lock, .name = if (d.tasks.locked != null) try c.print("{d}data", .{i}) else if (d.binding != null and d.binding.?.stands) try c.print("{d}place", .{i}) else d.name };
        }
        // The parameter a returned view lies in is the caller's place, reached through its
        // address: a view of an array it holds in place then outlives the call.
        if (!c.anon) if (c.sig) |s| if (s.view) |k| if (!locals[k].by_ref) {
            locals[k].by_ref = true;
            locals[k].read_only = true;
        };
        return locals;
    }

    /// The warnings about the body's parameters and locals, once it is checked: one that is
    /// never read, and a `var` that never changes. A local in code that can't be reached
    /// has its warning there.
    pub fn warnUnused(c: *Checker) !void {
        for (c.locals.items, 0..) |l, i| {
            // The body an anonymous function is written in warns about its own locals. An
            // anonymous function's parameters are as its function type gives them, so only
            // one never read has a warning.
            if (l.anon.capture) continue;
            if (c.anon and (l.own_param or l.mut_param)) continue;
            if (c.anon and l.param and !l.discard and l.reads == 0) {
                // Its header, with `_` for each parameter never read.
                const sig = c.sig.?;
                var header: std.ArrayList(u8) = .empty;
                try header.appendSlice(c.arena, "fn(");
                for (c.locals.items[c.block_start..][0..sig.params.len], sig.params, 0..) |p, q, k| {
                    const mode = if (q.mut) "mut " else if (q.own) "own " else "";
                    try header.print(c.arena, "{s}{s}: {s}{s}", .{ if (k > 0) ", " else "", if (p.discard or p.start == l.start) "_" else p.name, mode, try c.tn(q.type) });
                }
                try header.append(c.arena, ')');
                if (sig.ret) |r| try header.print(c.arena, " {s}", .{try c.tn(r)});
                try c.warn(l.start, "unused-parameter", try c.print("the parameter `{s}` is never read", .{l.name}), try c.print("name it `_`, as the function type it is passed for gives it: `{s} {{`", .{header.items}));
                continue;
            }
            if (l.own_param) {
                try c.warnUnusedOwn(@intCast(i));
                continue;
            }
            // Go's `x := v`: an error, so in code that can't be reached too.
            if (l.short_decl != null) try short_decl.report(c, l);
            if (l.discard or l.in_unreachable_code) continue;
            // A value held only for its drop, never held: an error, not a warning.
            if (try c.heldEnd(@intCast(i))) continue;
            const name = l.name;
            // The item of a `for x in mut xs` is used when it changes.
            if (l.loop.each) |x| if (x.mut) {
                if (l.writes == 0) try c.warn(l.start, "unchanged-mut", try c.print("this loop's `mut` changes no {s}: the body never assigns `{s}`, nor passes it with `mut` or `->`", .{ if (x.run) "run" else "item", name }), try c.print("write `for {s} in {s} {{`, whose {s} are read-only", .{ try c.loopNamesOf(l), l.loop.item.?, if (x.run) "runs" else "items" }));
                continue;
            };
            // The data of a `lock` is used when it is read or changed: a read needs the lock
            // as a change does. A `lock mut` changes it.
            if (l.tasks.locked) |k| {
                if (l.reads == 0 and l.writes == 0) {
                    try c.warn(l.start, "unused-local", try c.print("this `lock` holds the mutex, but the block never uses its data, `{s}`", .{name}), try c.print("put the shared resource itself in `{s}` and use it under the lock; for output, use a `std::Mutex<fs::FileWriter>` and call `->write` on its data", .{name}));
                } else if (k.mut != null and l.writes == 0 and l.type != .err) {
                    const reads = if (c.locals.items[i - 1].tasks.lock == .write) "reads beside other tasks that read" else "only reads";
                    try c.warn(k.mut.?, "unchanged-mut", try c.print("this `lock mut` changes nothing: the block never assigns `{s}`, nor passes it with `mut` or `->`", .{name}), try c.print("write `lock {s} {{`, which {s}", .{ name, reads }));
                }
                continue;
            }
            // A `mut` parameter is used when it is read or changed, and the caller sees a
            // change. One that never changes would be read-only.
            if (l.mut_param and (l.reads > 0 or l.writes > 0)) {
                if (l.writes > 0) continue;
                const sig = c.sig.?;
                // A place handed out in it is changed by the caller.
                if (sig.place != .none and sig.view == @as(u32, @intCast(i))) continue;
                // An interface asks for `mut`, which some types need and others don't. A
                // value whose type had an error may change through any call it is passed to.
                if (sig.fixed_by != null or l.type == .err) continue;
                const t = try c.tn(l.type);
                const fix = if (i == 0 and sig.on_value)
                    try c.print("declare it on a read-only value, with a dot: `fn ({s}: {s}).{s}({s})`, and call it with `.`", .{ name, t, sig.short, if (sig.params.len > 1) "…" else "" })
                else if (sig.c_call_mark == .blocks and c.table.list.funcOf(l.type) != null)
                    try c.print("take `{s}: own {s}` and pass a declared function without `mut`", .{ name, t })
                else
                    try c.print("take it read-only: `{s}: {s}`, and pass it without `mut`", .{ name, t });
                try c.warn(l.start, "unchanged-mut", try c.print("`{s}` is taken as `mut`, but never changes", .{name}), fix);
                continue;
            }
            // The value of `for let`, read only by the null test the loop means, is the
            // `for let _` its `pull-form` names: the loop with a condition. A binding
            // pulled with `try` may be left unread (control-flow.md).
            if (l.pulled() and l.reads <= 1 and l.moves == 0 and l.writes == 0 and l.type != .err) {
                const value = l.bound.?.decl.value.?;
                if (value.stripParens().kind == .@"try") continue;
                const head = std.mem.trimEnd(u8, c.src.text[0..l.bound.?.decl.start], " ");
                if (std.mem.endsWith(u8, head, "for")) {
                    try c.warnFix(l.start, "unused-item", try c.print("`{s}`, the value of this `for let`, is never read: the loop only tests it for null", .{name}), try c.fixOf(.{ .start = @intCast(head.len - "for".len), .end = value.end, .text = try c.print("for {s} != null", .{c.source(value)}), .lead = "loop on the test alone: write " }));
                    continue;
                }
            }
            // A writable `let` is used when it is changed, as a `mut` parameter is.
            if (writable(l) and l.writes > 0) continue;
            // A writable `let` that is only read says the place may change where nothing
            // does: the read-only `let` names it.
            if (l.binding) |b| if (!b.stands and l.reads > 0 and l.type != .err) {
                const value = l.bound.?.decl.value.?;
                const place = value.kind.borrow_mut;
                const decl = if (l.bound.?.decl.place != null)
                    try c.print("let {s}: {s} = ", .{ name, l.bound.?.decl.type_name.?.text })
                else
                    c.src.text[b.match_at..value.start];
                try c.warnEdit(l.start, "unchanged-mut", try c.print("`{s}` is a writable view of `{s}`, but nothing changes through it", .{ name, b.subject }), .{ .start = b.match_at, .end = value.end, .text = try c.print("{s}{s}", .{ decl, c.source(place) }), .lead = "drop the `mut`, which names it read-only: write " });
                continue;
            };
            if (l.reads > 0) {
                if (l.var_start) |at| if (l.writes == 0 and l.type != .err and l.short_decl == null) {
                    try c.warn(at, "unchanged-var", try c.print("`{s}` is declared with `var`, but never changes", .{name}), try c.print("declare it with `let`: `let{s}`", .{c.src.text[at + "var".len .. l.decl_end]}));
                };
                continue;
            }
            if (l.param and c.sig == null) {
                try c.warn(l.start, "unused-parameter", try c.print("the test's parameter `{s}` is never read", .{name}), "remove it, and the parentheses: a test that takes no `io` can't reach the OS");
                continue;
            }
            if (l.param and c.sig != null and c.sig.?.is_main) {
                try c.warn(l.start, "unused-parameter", try c.print("the parameter `{s}` is never read", .{name}), try c.print("leave it out, `{s}`: start-up passes `main` only what it declares", .{try c.sigWithout(i)}));
                continue;
            }
            if (l.param and c.sig.?.fixed_by != null) {
                const sig = c.sig.?;
                try c.warn(l.start, "unused-parameter", try c.print("the parameter `{s}` is never read", .{name}), try c.print("name it `_`: `{s}` gives `{s}` its signature, which keeps the parameter", .{ sig.fixed_by.?, try c.named(sig) }));
                continue;
            }
            if (l.param and runtimeBody(c.src, c.sig.?.*) != null) {
                // The compiler writes the body, which reads each parameter.
            } else if (l.param and i == 0 and c.sig.?.on_value and l.type == .err) {
                // The type it is declared on erred, and its error is the function's.
            } else if (l.param and i == 0 and c.sig.?.on_value) {
                // Removing the value a function is declared on changes how it is called.
                const sig = c.sig.?;
                const word = if (sig.iterator) "iterator" else "fn";
                try c.warn(l.start, "unused-parameter", try c.print("the parameter `{s}` is never read", .{name}), try c.print("declare the {s} on the type, `{s} {s}.{s}(…)`, or name it `_` if the signature is fixed from outside: `{s} (_: {s}).{s}(…)`", .{ if (sig.iterator) "iterator" else "function", word, try c.tn(l.type), sig.short, word, try c.tn(l.type), sig.short }));
            } else if (l.param and c.c_call != null and c.table.list.isIo(l.type)) {
                // C can't be handed it: no `_`.
                try c.warn(l.start, "unused-parameter", try c.print("the parameter `{s}` is never read: `c::{s}` is C and can't be handed it, so no limit, stop or simulated world of `{s}` reaches that call", .{ name, c.c_call.?, name }), try c.print("remove it, here and at each call: `{s}`. A limit for the C call is a value C takes, as a `std::Duration`; a loop that should end with its `{s}` asks `{s}.cancelled()` where the loop is", .{ try c.sigWithout(i), name, name }));
            } else if (l.param) {
                const ty = try c.tn(l.type);
                try c.warn(l.start, "unused-parameter", try c.print("the parameter `{s}` is never read", .{name}), try c.print("remove it, or name it `_` if the signature is fixed from outside{s}", .{if (l.type == .err) "" else try c.print(": `_: {s}`", .{ty})}));
            } else if (l.loop.item) |list| {
                // A loop whose other name is `_` binds nothing more without this one.
                const other = if (l.loop.other) |o| (if (std.mem.eql(u8, o, "_")) null else o) else null;
                const fix = switch (l.loop.role) {
                    .item => if (other) |o| try c.print("count the indices with a range: `for {s} in 0..<{s}.len() {{`", .{ o, list }) else try c.print("name it `_`: `for _ in {s} {{`", .{list}),
                    .index => try c.print("remove it: `for {s} in {s} {{`", .{ l.loop.other.?, list }),
                    .yielded => if (other) |o| try c.print("name it `_`: `for {s}, _ in {s} {{`", .{ o, list }) else try c.print("name it `_`: `for _ in {s} {{`", .{list}),
                };
                try c.warn(l.start, "unused-item", try c.print("the {s} `{s}` is never read", .{ if (l.loop.role == .yielded) "item" else @tagName(l.loop.role), name }), fix);
            } else if (l.loop.counter) |k| {
                try c.warn(l.start, "unused-counter", try c.print("the counter `{s}` is never read", .{name}), try c.print("name it `_`: `for _ in {s}{s}{s}{s}{s} {{`", .{ if (k.reversed) "(" else "", k.start, if (k.inclusive) "..=" else "..<", k.end, if (k.reversed) ").reversed()" else "" }));
            } else {
                const message = if (l.writes > 0)
                    try c.print("`{s}` is assigned, but its value is never read", .{name})
                else
                    try c.print("`{s}` is never read", .{name});
                // A `var` copy of a place, changed and never read: the change was most
                // likely meant for the place.
                if (l.copied_from) |from| if (l.writes > 0) {
                    const change = if (l.first_change) |f| try c.print(", `{s}`", .{f}) else "";
                    try c.warn(l.start, "unused-local", try c.print("`{s}` holds a copy of `{s}`, plain data copied where it is bound, and is changed but never read, so the change is lost: `{s}` stays as it was", .{ name, from, from }), try c.print("change `{s}` where it lies{s}, and remove `{s}`; or, if the change isn't needed, remove `{s}` and the assignments to it", .{ from, change, name, name }));
                    continue;
                };
                try c.warnFix(l.start, "unused-local", message, try c.unusedFix(l));
            }
        }
    }

    /// The warning `unused-own` for `own` parameter `i`, one named `_` included, when the
    /// body never moves it or a part of it, never assigns it or a field of it, and never
    /// passes it with `mut` or `->`: the caller gave the value away for nothing, and a borrow
    /// would do. Reading it, or passing it to a parameter that borrows, is no use of `own`;
    /// dropping it is one when its type, or a value it holds, implements `std::Cleanup`
    /// (`holdsCleanup`): an `own ?net::WriteHalf` closes the half, an `own List<u8>` frees it.
    fn warnUnusedOwn(c: *Checker, i: u32) !void {
        const l = c.locals.items[i];
        const sig = c.sig.?;
        // C gives a handle up to an `export fn` with `own`, which frees its box.
        if (l.moves > 0 or l.writes > 0 or try c.holdsCleanup(l.type) or sig.exported) return;
        // An interface asks for `own`, which some types need and others don't: a borrow
        // here wouldn't match it.
        if (sig.fixed_by != null) return;
        const function = c.table.list.funcOf(l.type) != null;
        // Transport uses `own fn` even when the wrapper only calls it.
        if (function and sig.c_call_mark == .blocks) return;
        const t = try c.tn(l.type);
        const fix = if (i == 0 and sig.on_value)
            try c.print("borrow it: declare `{s}` on a borrowed value, `fn ({s}: {s}).{s}({s})`, and drop `(own …)` where its callers call it", .{ sig.short, l.name, t, sig.short, if (sig.params.len > 1) "…" else "" })
        else if (function)
            try c.print("borrow it: `{s}: {s}`", .{ l.name, t })
        else
            try c.print("borrow it: `{s}: {s}`, and drop the `own` its callers write before it", .{ l.name, t });
        const what = if (l.discard) "this parameter" else try c.print("`{s}`", .{l.name});
        // A function type taken with `own` is kept only by a read (see `ownRead`).
        if (function) {
            try c.warn(l.start, "unused-own", try c.print("{s} is taken with `own`, but the function never keeps it: it never binds, stores or returns it, or gives it on with `own` or to a task with `spawn`, so `own` only stops its callers from passing an anonymous function", .{what}), try c.print("{s}, and its callers may pass an anonymous function", .{fix}));
            return;
        }
        try c.warn(l.start, "unused-own", try c.print("{s} is taken with `own`, but the function never moves it, assigns it or passes it with `mut` or `->`, so the caller gives it away for nothing", .{what}), fix);
    }

    /// The C data model of the target the check is for.
    pub fn model(c: *const Checker) @import("target.zig").Target.DataModel {
        return c.table.list.target.cDataModel();
    }

    /// A type's name as the source of the file being checked writes it.
    pub fn tn(c: *Checker, t: Type) ![]const u8 {
        return c.table.typeName(c.arena, t, c.src);
    }

    /// The name of `x`, a `TypeInfo` or a `Signature`, as the file being checked writes it
    /// (see `namedIn`).
    pub fn named(c: *Checker, x: anytype) ![]const u8 {
        return namedIn(c.arena, c.table.types(), x, c.src);
    }

    /// `name: T`, as a fix declares a local of type `t` written `written`; `name` alone when
    /// `t` had an error, whose own fix writes the type.
    pub fn typed(c: *Checker, name: []const u8, t: Type, written: []const u8) ![]const u8 {
        return if (t == .err) name else c.print("{s}: {s}", .{ name, written });
    }

    /// The fix that declares the function `short` on a `mut` value, as its parameter
    /// `name`, of type `t`.
    pub fn mutValue(c: *Checker, short: []const u8, name: []const u8, t: Type) ![]const u8 {
        if (t == .err) return c.print("declare `{s}` on a `mut` value, with `mut` before the type of `{s}` and `->` before `{s}`", .{ short, name, short });
        return c.print("declare `{s}` on a `mut` value, `fn ({s}: mut {s})->{s}(…)`", .{ short, name, try c.tn(t), short });
    }

    pub fn print(c: *Checker, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return c.diags.print(fmt, args);
    }

    pub fn foreignCall(c: *Checker, at: u32, name: ?[]const u8) void {
        // Arguments are checked before the call itself. Keep the first by source order.
        if (c.foreign_call) |first| if (first.at <= at) return;
        c.foreign_call = .{ .at = at, .name = name };
    }

    /// Advice for a fix that introduces a call to C rather than just changing an existing one.
    pub fn cCallFixNote(c: *const Checker) []const u8 {
        if (c.anon or c.iter.sig != null)
            return "; put the C call in a named `fn` marked `#c(…)`; use `#c(thread_bound)` if unsure";
        const mark = if (c.sig) |sig| sig.c_call_mark else c.test_c_mark;
        return if (mark == null) "; add a `#c(…)` mark on the line above the declaration, `#c(thread_bound)` if unsure" else "";
    }

    pub fn requireCMark(c: *Checker, test_name: ?ast.Name) !void {
        const call = c.foreign_call orelse return;
        const written = if (call.name) |name| try c.print("c::{s}", .{name}) else "ptr::call";
        if (c.anon or c.iter.sig != null) {
            try c.report(call.at, "c-call-mark", try c.print("{s} calls C (`{s}`), but can't carry a `#c(…)` mark", .{ if (c.anon) "an anonymous function" else "an iterator", written }), "move the C call into a named `fn` that carries `#c(…)`; use `#c(thread_bound)` if unsure");
        } else {
            const what, const at = if (c.sig) |sig| named: {
                if (sig.twin or sig.c_call_mark != null) return;
                break :named .{ try c.print("`{s}`", .{ownName(sig.*)}), sig.name_start };
            } else if (test_name) |t| .{ try c.print("test \"{s}\"", .{t.text}), t.start } else return;
            try c.report(at, "c-call-mark", try c.print("{s} calls C (`{s}`, line {d}) with no `#c(…)` mark", .{ what, written, c.src.lineCol(call.at).line }), "add on the line above: " ++ ast.CCallMark.choose);
        }
    }

    pub fn loc(c: *Checker, offset: u32) C.Loc {
        var location = sourceLoc(c.src, offset);
        if (location.in_std and c.sig != null and c.sig.?.operator != null) location.in_std = false;
        return location;
    }

    /// The source text of an expression, without its outer parentheses. An `if` or a
    /// `match` is shortened to its first line, as in `if n < 3 { … } else { … }`.
    pub fn text(c: *Checker, e: *const ast.Expr) ![]const u8 {
        const inner = if (e.kind == .paren) e.kind.paren else e;
        switch (inner.kind) {
            .@"if" => |i| return c.print("if {s} {{ … }}{s}", .{ try c.text(i.branches[0].cond), if (i.len() > 1) " else { … }" else "" }),
            .match => |m| return c.print("match {s} {{ … }}", .{try c.text(m.subject)}),
            // Go's `b[i:]`, which has its own error, as a fix that quotes it writes it.
            .slice => |x| return if (x.colon != null) @import("checker/members.zig").colonSliceText(c, inner, false) else c.src.text[inner.start..inner.end],
            else => return c.src.text[inner.start..inner.end],
        }
    }

    pub fn boundText(c: *Checker, e: *const ast.Expr) ![]const u8 {
        return @import("format.zig").rangeBoundText(c.arena, c.src.text, e);
    }

    pub fn new(c: *Checker, ty: Type, kind: C.Expr.Kind) !*C.Expr {
        const e = try c.arena.create(C.Expr);
        e.* = .{ .type = ty, .kind = kind, .intent = .{
            .static_string = kind == .string,
            .take = switch (kind) {
                .payload, .error_of => |inner| inner.intent.take,
                else => false,
            },
            .write_back = switch (kind) {
                .ref => |r| r.copied,
                .place_bound => |p| p.then.intent.write_back,
                else => false,
            },
        } };
        return e;
    }

    /// The visible local or parameter named `name`: the last declared, for the one name
    /// declared twice, a mutex and its data in the block of its `lock` (see `lockStmt`).
    pub fn findLocal(c: *Checker, name: []const u8) ?u32 {
        var i = c.locals.items.len;
        while (i > 0) {
            i -= 1;
            const l = c.locals.items[i];
            if (!l.hidden and std.mem.eql(u8, l.name, name)) return @intCast(i);
        }
        return null;
    }

    /// Reports a name that is not declared here. If a block that has ended declared it,
    /// says so.
    pub fn unknownName(c: *Checker, offset: u32, name: []const u8, keyword: []const u8) !void {
        if (std.mem.eql(u8, name, "_")) {
            try c.report(offset, "unknown-name", "`_` binds nothing, so it can't be read or assigned", "to use the value, give it a name in place of `_`, as in `n: u32`");
            return;
        }
        // A type, function or constant whose declaration failed to parse: that error is
        // the use's. A module the file doesn't import is still the use's own error.
        if (c.file.erred(name)) {
            const k = std.mem.lastIndexOf(u8, name, "::") orelse return;
            const m = c.file.lookup(name[0..k]).?;
            if (!c.file.imported(m)) try c.file.missingImport(c.diags, c.src, offset, try c.print("`{s}` is not imported in this file", .{name[0..k]}), m);
            return;
        }
        var locked: ?@TypeOf(c.locks.items[0]) = null;
        for (c.locks.items) |lock| {
            if (!std.mem.eql(u8, name, lock.field orelse continue)) continue;
            if (locked != null) {
                locked = null; // Two locked paths end in this name; don't guess.
                break;
            }
            locked = lock;
        }
        if (locked) |lock| {
            const message = try c.print("inside `lock`, the data is named by its full place, `{s}`; the lock does not bind `{s}`", .{ lock.data, name });
            const writes = std.mem.eql(u8, keyword, "var") or if (c.views.borrowed_place) |place|
                @import("checker/places.zig").placeRoot(place).start == offset
            else
                false;
            if (!lock.mut and writes) {
                return c.report(offset, "unknown-name", message, try c.print("to change the data, write `lock mut {s}` and use `{s}` in its block", .{ lock.data, lock.data }));
            }
            return c.reportEdit(offset, "unknown-name", message, .{ .start = offset, .end = offset + @as(u32, @intCast(name.len)), .text = lock.data });
        }
        var i = c.locals.items.len;
        while (i > 0) {
            i -= 1;
            const l = c.locals.items[i];
            if (!std.mem.eql(u8, l.name, name)) continue;
            if (l.tasks.group) |_| {
                try c.report(offset, "taskgroup-form", try c.print("`{s}` cannot name the `taskgroup` block ending on line {d}: a `taskgroup` block has no name and produces no value", .{ name, l.tasks.group.?.end_line orelse l.line }), "remove it: the block's `}` waits for its tasks, and writes each result to a place declared above the block");
                return;
            }
            if (l.loop.in_header) {
                try c.report(offset, "unknown-name", try c.print("`{s}` is the counter of the loop on line {d}, and is not visible after the loop", .{ name, l.line }), try c.print("to use its last value, declare a `var` before the loop, as in `var last: {s} = …`, and assign it in the body", .{if (l.type == .err) "u32" else try c.tn(l.type)}));
                return;
            }
            if (l.pulled()) {
                try c.report(offset, "unknown-name", try c.print("`{s}` is the value of the `for let` on line {d}, and is not visible after the loop", .{ name, l.line }), try c.print("to keep the last one, declare a `var` before the loop, as in `var last: {s} = null`, and assign it in the body", .{if (l.type == .err) "?u32" else try c.tn(l.type)}));
                return;
            }
            try c.report(offset, "unknown-name", try c.print("`{s}` is declared inside a block, on line {d}, and is not visible after the block ends", .{ name, l.line }), try c.print("declare it before the block, as in `var {s} = …`, and assign it inside", .{try c.typed(name, l.type, try c.tn(l.type))}));
            return;
        }
        // `io` or `cpu`, a capability the body's function or test doesn't take.
        if (std.meta.stringToEnum(Capability, name)) |cap| return c.missingCapability(offset, cap);
        // A type `std` doesn't have, as `std::Vec<u8>.new()`, or a built-in container named
        // through it.
        const written = name[0 .. std.mem.indexOfScalar(u8, name, '<') orelse name.len];
        if (c.file.stdBuiltin(written)) |bare| return builtinPath(c.diags, c.src, offset, bare);
        if (std.mem.startsWith(u8, name, "std::") and name.len > "std::".len and std.ascii.isUpper(name["std::".len])) {
            try c.report(offset, "unknown-type", try c.print("there is no type `{s}`", .{written}), try stdTypeFix(c.arena, written, c.table.types()));
            return;
        }
        // A name of a module, which no `let` can declare.
        if (std.mem.lastIndexOf(u8, name, "::")) |k| {
            const modules = c.file.modules;
            const module = name[0..k];
            const last = name[k + 2 ..];
            if (c.file.rejectedImport(module)) |bad| if (bad.handles_uses) return;
            const flags = @import("checker/habits/flags.zig");
            // A misspelt type used as a constructor or variant's receiver, not an annotation.
            if (c.file.lookup(module)) |m| if (flags.typeReplacement(modules.path(m), last)) |to| {
                return c.reportEdit(offset, "unknown-type", try c.print("`std::flags` has no type `{s}`", .{last}), .{ .start = offset, .end = @intCast(offset + name.len), .text = try c.print("{s}::{s}", .{ module, to }), .import = flags.path });
            };
            const found = modules.find(module);
            const fs = if (found) |m| std.mem.eql(u8, modules.path(m), "std::fs") else std.mem.eql(u8, module, "fs") or std.mem.eql(u8, module, "filepath");
            if (fs and std.mem.eql(u8, last, "SkipDir")) {
                return @import("checker/habits/paths.zig").skipDirName(c, offset, name);
            }
            // Go's `bufio::Reader` where no module is `bufio`, or `fs::BufferedWriter`.
            if (c.file.lookup(module) == null and std.mem.eql(u8, module, "pseudorandom") and std.mem.eql(u8, last, "Generator")) {
                return c.report(offset, "unknown-type", "there is no type `pseudorandom::Generator`", @import("checker/habits/io.zig").generator_fix);
            }
            if (found == null or std.mem.eql(u8, modules.path(found.?), "std::fs")) if (std.mem.lastIndexOf(u8, written, "::")) |j| if (try streamHabit(c.diags, c.src, offset, written, written[0..j], written[j + 2 ..], false)) return;
            // Go's `math.Pi` written `math::Pi`, and Rust's `std::f64::consts::PI`.
            if (try math_habits.constantHabit(c, offset, @intCast(offset + name.len), offset, module, last)) return;
            const m = found orelse {
                try c.report(offset, "unknown-module", try c.print("there is no module `{s}`", .{module}), try modules.near(c.arena, module));
                return;
            };
            if (isRandomModule(modules.path(m)) and c.moduleFn(m, last) == null) return randomName(c.diags, c.src, c.file, offset, "unknown-name", m, last);
            // Zig's `fs.AtomicFile`: a file replaced whole is an `fs::Draft`.
            if (std.mem.eql(u8, modules.path(m), "std::fs") and isDraftHabit(last)) {
                try c.reportEdit(offset, "unknown-name", try c.print("`{s}` has no `{s}`: {s}", .{ module, last, draft_what }), .{ .start = offset, .end = @intCast(offset + name.len), .text = try c.print("{s}::Draft", .{module}) });
                return;
            }
            if (std.mem.eql(u8, modules.path(m), "std::fs") and std.mem.eql(u8, last, "OpenOptions")) {
                const io = @import("checker/habits/io.zig");
                return c.report(offset, "unknown-name", io.open_options_why, try io.openOptionsFix(c.file, c.arena));
            }
            // `std::crypto`'s names before, as `crypto::Hash`.
            if (std.mem.eql(u8, modules.path(m), "std::crypto")) if (renamedCryptoType(last)) |r| {
                try c.reportEdit(offset, "unknown-name", try c.print("there is no `{s}`: {s}", .{ name, r.why }), .{ .start = offset, .end = @intCast(offset + name.len), .text = try c.print("{s}::{s}", .{ module, r.name }) });
                return;
            };
            // Suggest `std::crypto` for `x509::PublicKey` and `x509::SignatureAlgorithm`.
            if (std.mem.eql(u8, modules.path(m), "std::x509")) if (movedX509Type(last)) |r| {
                const message = try c.print("there is no `{s}`: {s}", .{ name, r.why });
                try c.reportEdit(offset, "unknown-name", message, .{ .start = offset, .end = @intCast(offset + name.len), .text = try c.print("crypto::{s}", .{r.name}), .import = "std::crypto" });
                return;
            };
            const fix = if (m == Modules.root)
                try c.stdFunctionFix(last, null)
            else if (std.mem.eql(u8, modules.path(m), "std::time") and isOneOf(last, &.{ "Duration", "Instant", "Timestamp" }))
                try c.print("spans and points of time are types of `std`: write `std::{s}`", .{last})
            else if (std.mem.eql(u8, modules.path(m), "std::http") and std.mem.eql(u8, last, "Error"))
                "every failure of `std::http` is a `std::IoError`, so a status is data, never an error: write `std::IoError`, as `std::IoError.TimedOut`"
            else if (isTestIoHabit(modules.path(m), last))
                test_io_fix
            else if (c.moduleFn(m, last) != null)
                try c.print("`{s}` is a function: call it, as in `{s}(…)`", .{ name, name })
            else near: {
                // A function's name or a type's, as `testing::SimulatedI`.
                var near: Nearest = .{ .name = last };
                try nearModuleTypes(c.arena, &near, &c.table.type_by_name, c.table.types(), c.file, m);
                try c.nearFunctions(&near, m);
                break :near try near.fix(c.arena);
            };
            try c.report(offset, "unknown-name", try c.print("`{s}` has no `{s}`", .{ module, last }), fix);
            return;
        }
        // Another module's constant, read bare: `MAX` for `limits::MAX`.
        if (c.otherModule(name, .constant)) |m| {
            try c.reportEdit(offset, "unknown-name", try c.print("there is no `{s}` here, and `{s}` has a constant of that name", .{ name, c.file.modules.path(m) }), .{ .start = offset, .end = @intCast(offset + name.len), .text = try c.print("{s}::{s}", .{ c.file.modules.last(m), name }), .import = c.file.modules.path(m) });
            return;
        }
        // Another module's type, named bare: `Price.of(1)` for `money::Price.of(1)`.
        if (otherModuleType(c.file, &c.table.type_by_name, c.table.types(), name)) |m| {
            try c.reportEdit(offset, "unknown-name", try c.print("there is no `{s}` here, and `{s}` has a type of that name", .{ name, c.file.modules.path(m) }), .{ .start = offset, .end = @intCast(offset + name.len), .text = try c.print("{s}::{s}", .{ c.file.modules.last(m), name }), .import = c.file.modules.path(m) });
            return;
        }
        if (std.mem.eql(u8, name, "SkipDir")) return @import("checker/habits/paths.zig").skipDirName(c, offset, name);
        if (floatConstantOf(name)) |k| {
            try c.reportEdit(offset, "unknown-name", try c.print("there is no `{s}` here: a constant of a number type is read on the type", .{name}), .{ .start = offset, .end = @intCast(offset + name.len), .text = k });
            return;
        }
        // C's `M_PI` and `HUGE_VAL`, JavaScript's `Infinity`.
        if (try math_habits.constantHabit(c, offset, @intCast(offset + name.len), offset, "", name)) return;
        if (ast.isConstantName(name)) {
            const fix = try c.print("declare it at the top level of a file, as in `const {s}: usize = 1000`", .{name});
            try c.report(offset, "unknown-name", try c.print("there is no `{s}` here", .{name}), fix);
            return;
        }
        // Another language's name for a type, as `HashSet<u32>.new()`: the type position's fix.
        // A lowercase one without type arguments, as `list`, is more likely a local's name.
        if (std.ascii.isUpper(name[0]) or written.len < name.len) {
            if (try typeHabit(c.diags, c.src, .{ .text = written, .start = offset }, c.file.imported(Modules.root))) return;
        }
        if (std.ascii.isUpper(name[0])) {
            try c.report(offset, "unknown-name", try c.print("there is no `{s}` here", .{name}), try c.print("a capitalised name is a type, and the module has no struct `{s}`; declare one, as in `{s}`", .{ written, try structExample(c.arena, written, typeArity(name)) }));
            return;
        }
        // This module's constant, written in lowercase: `max_conns` for `MAX_CONNS`.
        const spelled = try ast.toConstantName(c.arena, name);
        if (c.findConst(spelled)) |k| if (c.constVisible(k)) {
            try c.reportEdit(offset, "unknown-name", try c.print("there is no `{s}` here: a constant's name is in capitals, `{s}`", .{ name, spelled }), .{ .start = offset, .end = @intCast(offset + name.len), .text = spelled });
            return;
        };
        // Before a `.`, as `os.Getenv(k)` or `sys.argv`: another language's module, or a
        // value of a type no `u32` guesses.
        const end = offset + name.len;
        const file = c.src.text;
        if (end + 1 < file.len and std.mem.eql(u8, file[offset..end], name) and ((file[end] == '.' and file[end + 1] != '.') or (file[end] == '-' and file[end + 1] == '>'))) {
            if (try @import("checker/habits.zig").receiver(c, offset, name)) return;
            try c.report(offset, "unknown-name", try c.print("there is no `{s}` here", .{name}), try c.print("declare it on an earlier line, as in `{s} {s} = …`", .{ keyword, name }));
            return;
        }
        try c.report(offset, "unknown-name", try c.print("there is no `{s}` here", .{name}), try c.print("declare it on an earlier line, as in `{s} {s}: u32 = 0`", .{ keyword, name }));
    }

    /// Checks the statements of a block, in a scope of its own.
    pub fn block(c: *Checker, b: ast.Block) ![]C.Stmt {
        const scope = c.locals.items.len;
        const outer = c.block_start;
        c.block_start = scope;
        defer c.block_start = outer;
        const notes = c.flow.notes.items.len;
        var out: std.ArrayList(C.Stmt) = .empty;
        _ = try c.statements(b.stmts, &out);
        try c.unfinished(scope, b.end, .end);
        c.closeScope(scope);
        c.flow.notes.shrinkRetainingCapacity(notes);
        return out.items;
    }

    /// Checks statements in order, into `out`, and warns at the first one that follows a
    /// statement that always leaves. Returns that statement, if there is one. What an `if`
    /// in them narrows, or leaves behind for its errors, holds until the caller ends the
    /// block, after the value it may end with.
    pub fn statements(c: *Checker, stmts: []const ast.Stmt, out: *std.ArrayList(C.Stmt)) !?Leave {
        return c.statementsWithPrefix(stmts, out, null);
    }

    pub fn statementsWithPrefix(c: *Checker, stmts: []const ast.Stmt, out: *std.ArrayList(C.Stmt), prefix: ?*@import("checker/loops.zig").PrefixPass) !?Leave {
        const was_unreachable = c.unreachable_code;
        defer c.unreachable_code = was_unreachable;
        const was_list = c.list;
        defer c.list = was_list;
        c.list = stmts.ptr;
        const first_checked = out.items.len;
        const errors = c.diags.items.items.len;
        var left: ?Leave = null;
        var guards: std.ArrayList(GuardTry) = .empty;
        const before = c.statement.before;
        defer c.statement.before = before;
        const after = c.statement.after;
        defer c.statement.after = after;
        for (stmts, 0..) |s, k| {
            if (left) |l| try c.warnUnreachable(stmtStart(s), l);
            const guard = if (k > 0) try c.guardTry(stmts[k - 1], s) else null;
            c.statement.before = if (k > 0) stmts[k - 1] else null;
            c.statement.after = stmts[k + 1 ..];
            const reported: [2]usize = .{ c.diags.items.items.len, c.warnings.items.items.len };
            const checked_stmt = try c.stmt(s);
            if (checked_stmt) |checked| {
                if (prefix) |pass| if (out.items.len == 0) pass.enter(c, checked);
                try out.append(c.arena, checked);
            }
            try c.typeFixes(reported, false);
            if (guard) |g| try guards.append(c.arena, .{ .at = g.at, .local = g.local, .reads = c.locals.items[g.local].reads, .message = g.message, .binding = g.binding, .call = g.call });
            if (left == null) left = leaves(c.match.dead_arms.items, s);
        }
        for (guards.items) |g| try c.reportGuardTry(g);
        if (!c.erredSince(errors)) try @import("checker/branch_let.zig").check(c, stmts, out.items[first_checked..]);
        return left;
    }

    /// Warns that the code at `at` can't be reached because of `l`, unless it is inside code
    /// that already can't be, and marks the code from `at` on as unreachable.
    fn warnUnreachable(c: *Checker, at: u32, l: Leave) !void {
        if (c.unreachable_code) return;
        c.unreachable_code = true;
        const line = c.src.lineCol(l.at).line;
        const message = switch (l.kind) {
            .@"return", .@"break", .@"continue" => try c.print("this line can't be reached: the `{s}` on line {d} leaves before it", .{ @tagName(l.kind), line }),
            .panic => try c.print("this line can't be reached: the `panic` on line {d} stops the program before it", .{line}),
            .loop => try c.print("this line can't be reached: no `break` leaves the loop on line {d}", .{line}),
            .@"if" => try c.print("this line can't be reached: every block of the `if` on line {d} leaves", .{line}),
            .match => try c.print("this line can't be reached: every arm of the `match` on line {d} leaves", .{line}),
        };
        const what = switch (l.kind) {
            .@"return", .@"break", .@"continue", .panic => try c.print("`{s}`", .{@tagName(l.kind)}),
            .loop => "loop",
            .@"if" => "`if`",
            .match => "`match`",
        };
        try c.warn(at, "unreachable", message, try c.print("remove it, or move it before the {s} on line {d}", .{ what, line }));
    }

    /// The place `p`, a part of a writable `let` or of the item of a `for x in mut xs`,
    /// lies in when that place meets `other`, for a message: "`s`"; else null.
    pub fn placeHeld(c: *Checker, p: Path, other: Path) ?[]const u8 {
        const i = p.local orelse return null;
        if (other.local == i) return null;
        const l = c.locals.items[i];
        if (!placeIn(l)) return null;
        for (l.views.holds) |w| if (w == .place and (w.place.holds(other) or other.holds(w.place))) return w.place.text;
        return null;
    }

    /// Whether `l` is a writable `let`, a name of a place that can be changed.
    pub fn writable(l: LocalDecl) bool {
        return l.binding != null;
    }

    /// Whether `l` names a place in another value, which a change through it changes:
    /// a writable `let`, or the item of a `for x in mut xs` (a run of one too). Its
    /// `holds` is that place, which every check of two places that overlap meets.
    pub fn placeIn(l: LocalDecl) bool {
        return writable(l) or mutItem(l);
    }

    /// `ws` and the place `p`, with what `p` lies in when it is a part of such a name
    /// (see `placeIn`): every place a change to `p` changes, for the `holds` of a name
    /// for a place in `p`, so that one inside another holds what the outer holds too.
    pub fn withPlace(c: *Checker, ws: []const Within, p: Path) ![]const Within {
        const i = p.local orelse return ws;
        const outer: []const Within = if (placeIn(c.locals.items[i])) c.locals.items[i].views.holds else &.{};
        var out: std.ArrayList(Within) = .empty;
        try out.appendSlice(c.arena, ws);
        for ([_][]const Within{ &.{.{ .place = p }}, outer }) |more| for (more) |w| {
            for (out.items) |o| {
                if (sameWithin(o, w)) break;
            } else try out.append(c.arena, w);
        };
        return out.items;
    }

    /// Hides the locals declared since `scope`, when their block ends.
    pub fn closeScope(c: *Checker, scope: usize) void {
        for (c.locals.items[scope..]) |*l| l.hidden = true;
        for (c.locals.items[0..scope]) |*l| if (l.views.outlives) |*o| if (o.uses == null and o.owner >= scope) {
            o.uses = l.uses();
        };
    }

    /// Declares a parameter or a local, after the rules for its name. It is declared even
    /// when it breaks one, so its uses give no more errors.
    pub fn declare(c: *Checker, name: ast.Name, ty: Type, mutable: bool, what: enum { parameter, local }) !u32 {
        const param = what == .parameter;
        // A capability's name is required: `io`, or `io_` and a suffix. A type with an
        // error has had it, and may be the capability meant.
        if (c.table.list.capability(ty)) |cap| {
            const word = if (cap == .capability) name.text else ast.capabilityWord(name.text) orelse "";
            if (!std.mem.eql(u8, word, cap.word()) and !std.mem.eql(u8, name.text, "_")) try c.report(name.start, "capability-name", try c.print("`{s}` holds {f}, a capability, so it is named `{s}`, or `{s}_` and a suffix: a reader sees by the name what a call can reach", .{ name.text, diag.an(try c.tn(ty)), cap.word(), cap.word() }), if (param) try c.print("rename it `{s}`", .{cap.word()}) else try c.print("use `{s}` itself, or rename this one `{s}_` and a suffix, as `{s}_main`", .{ cap.word(), cap.word(), cap.word() }));
        } else if (ty != .err or ast.capabilityWord(name.text) == null) try checkName(c.diags, c.src, name, @tagName(what));
        // A name that is a type has had its error, whatever else it clashes with.
        if (Type.fromName(name.text) != null) {} else if (c.findLocal(name.text)) |i| {
            const go = if (c.locals.items[i].short_decl) |*p| if (p.header) p else null else null;
            const body = if (c.sig == null) "test" else "function";
            // Go's `if x := v; …`, whose `x` is for the `if` only: its error renames it.
            if (go) |p| {
                if (p.again == null) p.again = .{ .line = c.src.lineCol(name.start).line, .rename = try c.freshNamed(name.text) };
            } else try c.report(name.start, "shadowing", try c.print("`{s}` is already declared on line {d}", .{ name.text, c.locals.items[i].line }), try c.print("choose another name: a name means one thing throughout {s} {s}", .{ diag.article(body), body }));
        } else if (c.findFn(name.text)) |i| {
            // A function of a test file is not visible in an ordinary file, so it isn't shadowed there.
            const f = c.table.sigAt(i).*;
            // The two public random jobs use the word seed: the constructor takes one,
            // the free function draws one. Keep this std spelling out of the general rule.
            const random_seed = param and c.src.in_std and std.mem.eql(u8, f.name, "random::seed") and
                (if (c.sig) |sig| std.mem.eql(u8, sig.name, "random::PredictableGenerator.new") else false);
            if (c.visible(i) and !random_seed) try c.report(name.start, "shadowing", try c.print("`{s}` is the name of a function, at {s}:{d}", .{ name.text, f.src.name, f.line }), "choose another name: a name means one thing throughout a module");
        }
        var t = ty;
        if (what == .local) if (c.table.list.ifaceIn(ty)) |i| {
            const iface = try c.named(c.table.typeAt(i).*);
            try c.report(name.start, "interface-place", try c.print("`{s}` can't hold {f}: an interface value is a borrow of a value that implements `{s}`, which only a parameter holds", .{ name.text, diag.an(try c.tn(ty)), iface }), try c.print("pass the value on itself where {f} is taken: the call borrows it as one", .{diag.an(iface)}));
            t = .err;
        };
        // A type written on a local has had its error; this is one an expression gives
        // (see `resolveWritten`).
        if (!param and !c.src.in_std and t != .err and c.table.list.capability(ty) == null) if (c.table.list.capabilityIn(ty)) |cap| {
            try c.report(name.start, "capability-place", try c.print("`{s}` can't hold {f}: `{s}` is a capability, which only a parameter or a local holds, whole", .{ name.text, diag.an(try c.tn(ty)), cap.typeName() }), try c.print("use `{s}` itself where it is needed, and pass `{s}` down", .{ cap.word(), cap.word() }));
            t = .err;
        };
        try c.appendLocal(.{
            .name = name.text,
            .type = t,
            .start = name.start,
            .line = c.src.lineCol(name.start).line,
            .mutable = mutable,
            .param = param,
            .in_unreachable_code = c.unreachable_code,
            .block_start = c.block_start,
        });
        if (what == .local) if (c.writerIn(t)) |wraps| {
            c.locals.items[c.locals.items.len - 1].unfinished.writer = true;
            c.locals.items[c.locals.items.len - 1].unfinished.wraps = wraps;
        };
        return @intCast(c.locals.items.len - 1);
    }

    /// Whether a value of type `t` is plain data, copied without a word: a number, a
    /// `bool`, a function value, a raw pointer, or a struct or an enum whose every field is
    /// plain data and none `indirect` and that doesn't implement `std::Cleanup`, or an
    /// optional, an array or a `T!E` of plain data. A field with an error does not
    /// establish that its type is plain data.
    pub fn isPlain(c: *const Checker, t: Type) bool {
        return isPlainIn(c.table.types(), t);
    }

    /// The source text of an expression as written, parentheses included.
    pub fn source(c: *Checker, e: *const ast.Expr) []const u8 {
        return c.src.text[e.start..e.end];
    }

    /// Records a resolved call or function value for the open type-parameter graph
    /// or to refine a declaration's `interface-parameter` advice.
    pub fn genericUse(c: *Checker, callee: u32, args: []const Type, callback: bool) !void {
        const sig = c.table.sigAt(callee).*;
        if (args.len == 0 or sig.kind != .declared) return;
        const open = if (c.sig) |caller| caller.type_params.len != 0 else false;
        if (!open and sig.single_type_params.len == 0) return;
        try c.generic_uses.append(c.arena, .{ .callee = callee, .args = args, .callback = callback });
    }

    /// Everything a walk of a loop can change, to undo it (see `repeat`).
    pub const Snapshot = struct {
        grown: [grown_fields.len]usize,
        saved: SavedWalk,
    };

    const SavedWalk = struct {
        locals: []const LocalDecl,
        notes: []const Note,
        pending_uses: []const PendingUse,
        flows: []const LoopFlow,
        c_call: ?[]const u8,
        foreign_call: ?C.ForeignCall,
        held_read: ?u32,
        met_err: bool,
        diags: usize,
        warnings: usize,
        /// Of the loop's narrowing.
        paths: usize,
        narrowed: usize,
        dead: bool,
        unreachable_code: bool,
        outline_count: u32,
        lacks: std.EnumSet(Capability),
    };

    /// Every field (including each subject's fields) declares how speculative checks
    /// affect it. `.saved` fields are handled by `snapshot` / `rollback`. `.grown`
    /// lists and ordered maps are rewound together here: only the suffix added
    /// since the snapshot may change. The keys of these maps belong to the syntax
    /// being checked: a loop checks its own subtree, and a trial check parses fresh
    /// syntax. A key may be updated or removed within that new suffix.
    /// `.unchanged` means read-only or restored by its setter. A field holding a map
    /// (`holdsMap`) that doesn't rewind must instead say `.fixed` (built before checking)
    /// or `.scoped` (entries consumed or removed in the check that writes them), with why
    /// in a comment.
    const walk_state = .{
        .facts_key = .fixed,
        .facts_rows = .unchanged, // each seal finishes before another begins
        .fact_intents = .scoped, // only the surviving checked nodes are read at finalization
        .arena = .unchanged,
        .body_scratch = .unchanged, // set once
        .body_folds = .unchanged, // exprAny restores it; values describe immutable checked nodes
        .expr_aliases = .grown,
        .diags = .saved, // the list it points to grows
        .in_constant = .unchanged,
        .const_diags = .unchanged, // set only around a constant's value, which has no loop
        .warnings = .saved, // the list it points to grows
        .src = .unchanged, // set once
        .file = .unchanged, // set once
        .table = .unchanged, // set once
        .sig = .unchanged, // set once
        .field_scope = .unchanged, // set once
        .err_expr = .unchanged, // set once, and the expression is never written
        .locals = .saved,
        .calls = .grown,
        .generic_uses = .grown,
        .types = .grown,
        .formats = .grown,
        .names = .grown,
        .consts = .grown,
        .c_call = .saved,
        .foreign_call = .saved,
        .test_c_mark = .unchanged, // set once
        .unreachable_code = .saved,
        .locks = .unchanged, // `lockStmt` restores it
        .list = .unchanged, // `statements` restores it
        .compute_uses = .grown,
        .cpu_initializer = .unchanged, // checkedLocal restores it
        .type_hint = .unchanged, // `exprAny` and `variantPattern` restore it
        .anon = .unchanged, // set once
        .anons = .grown,
        .outline_count = .saved,
        .callback_ok = .unchanged, // its setters restore it
        .block_start = .unchanged, // each block restores it
        .header = .unchanged, // set once
    };

    const WalkKind = enum { saved, grown, unchanged, fixed, scoped };
    const WalkField = struct {
        subject: ?[]const u8,
        name: []const u8,

        fn ptr(comptime f: WalkField, c: *Checker) *fieldType(f) {
            if (f.subject) |part| return &@field(@field(c, part), f.name);
            return &@field(c, f.name);
        }

        fn fieldType(comptime f: WalkField) type {
            const S = if (f.subject) |part| @FieldType(Checker, part) else Checker;
            return @FieldType(S, f.name);
        }
    };

    const grown_fields = walkFields(Checker, walk_state, null);

    pub fn grownCounts(c: *Checker) [grown_fields.len]usize {
        var counts: [grown_fields.len]usize = undefined;
        inline for (grown_fields, 0..) |f, i| {
            const field = f.ptr(c);
            counts[i] = if (@hasField(f.fieldType(), "items")) field.items.len else field.count();
        }
        return counts;
    }

    pub fn rewindGrown(c: *Checker, counts: [grown_fields.len]usize) void {
        inline for (grown_fields, counts) |f, count| f.ptr(c).shrinkRetainingCapacity(count);
    }

    /// Whether a value of `T` holds a hash map in itself: as `T`, or in a field, an
    /// optional or an array of it. A map behind a pointer or a slice is another field's.
    fn holdsMap(comptime T: type) bool {
        @setEvalBranchQuota(100_000);
        return switch (@typeInfo(T)) {
            .@"struct" => |s| @hasDecl(T, "getOrPut") or for (s.field_types) |F| {
                if (holdsMap(F)) break true;
            } else false,
            .@"union" => |u| for (u.field_types) |F| {
                if (holdsMap(F)) break true;
            } else false,
            .optional => |o| holdsMap(o.child),
            .array => |a| holdsMap(a.child),
            else => false,
        };
    }

    /// Check the schema and collect fields automatically rewound by count.
    fn walkFields(comptime S: type, comptime walk: anytype, comptime subject: ?[]const u8) []const WalkField {
        comptime var grown: []const WalkField = &.{};
        const owner = if (subject) |part| "Checker." ++ part else "Checker";
        for (std.meta.fieldNames(S)) |name| {
            const T = @FieldType(S, name);
            const field = owner ++ "." ++ name;
            if (S == Checker and @typeInfo(T) == .@"struct" and @hasDecl(T, "walk_state")) {
                if (@hasField(@TypeOf(walk), name)) @compileError(field ++ " has a walk_state of its own");
                grown = grown ++ walkFields(T, T.walk_state, name);
                continue;
            }
            if (!@hasField(@TypeOf(walk), name)) @compileError(field ++ " is missing from walk_state: list it with how a walk that is undone changes it (see `Checker.walk_state`)");
            const kind: WalkKind = @field(walk, name);
            const map = holdsMap(T);
            if (map and kind != .grown and kind != .fixed and kind != .scoped)
                @compileError(field ++ " must rewind (.grown) or have a documented .fixed or .scoped lifetime");
            if ((kind == .saved) != @hasField(SavedWalk, name))
                @compileError(field ++ " must have a field in Snapshot exactly when marked .saved");
            if (kind == .grown) {
                if (!@hasDecl(T, "shrinkRetainingCapacity") or (map and !@hasDecl(T, "orderedRemove")))
                    @compileError(field ++ " must be a list or an insertion-ordered map to mark it .grown");
                grown = grown ++ &[_]WalkField{.{ .subject = subject, .name = name }};
            }
        }
        for (std.meta.fieldNames(@TypeOf(walk))) |name| {
            if (!@hasField(S, name)) @compileError(owner ++ ".walk_state lists unknown field " ++ name);
        }
        return grown;
    }

    comptime {
        _ = grown_fields;
    }
};

const body_identity = @import("checker/body_identity.zig");
