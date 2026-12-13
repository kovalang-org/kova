//! Interfaces and constraints: signatures, conformance, `std::Equality`, `std::Order` and
//! `std::Hash`, derived `==` and hash, fixes for an unmet constraint.
//!
//! An interface is a type of its own (see `Iface`), whose functions are signatures attached
//! to it, with no body: a call of one on an interface value goes through the table of the
//! type borrowed as it. A type parameter that interfaces constrain has a copy of each of their
//! functions attached to it, which an instance replaces with the type argument's own. Pass
//! 1 checks that every struct and enum gives each interface it implements every function,
//! with its signature, so neither replacement checks anything again.
//!
//! `std::Equality`, `std::Order` and `std::Hash` attach nothing (see `StdIface`): they
//! grant a type parameter `==`, `<` and `.hash()`, which an
//! instance compiles for its type argument as for any other type. A struct or an enum has
//! `==` only when it names `std::Equality`, and a hash only when it names `std::Hash`, which
//! needs `std::Equality` beside it; the compiler writes `==` and `hash` from its fields
//! unless it writes its own, and a type that writes `hash` writes `==` too (see
//! `Types.unequal`, `derivedFields`); of a generic one, which type parameters its fields
//! need `==` and a hash from is worked out from its declaration (`derivedNeeds`). One that
//! names `std::Order` writes `<`. `==`, `<` and `.hash()` lower to calls of those functions (see
//! `C.TypeDecl.eq`).

const allInfos = @import("tables.zig").allInfos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const report = @import("../checker.zig").report;
const Resolver = @import("declarations.zig").Resolver;
const builtinName = @import("declarations.zig").builtinName;
const checkFieldName = @import("declarations.zig").checkFieldName;
const checkName = @import("declarations.zig").checkName;
const checkTypeName = @import("declarations.zig").checkTypeName;
const isTestFile = @import("declarations.zig").isTestFile;
const signature = @import("declarations.zig").signature;
const classifyPlain = @import("helpers.zig").classifyPlain;
const Plain = @import("helpers.zig").Plain;
const handlePointer = @import("helpers.zig").handlePointer;
const cOwner = @import("helpers.zig").cOwner;
const namesC = @import("helpers.zig").namesC;
const holdsPointer = @import("helpers.zig").holdsPointer;
const TypePath = @import("helpers.zig").TypePath;
const Visited = @import("helpers.zig").Visited;
const missing_std_message = @import("helpers.zig").missing_std_message;
const Nearest = @import("helpers.zig").Nearest;
const valueName = @import("helpers.zig").valueName;
const operators = @import("declared_operators.zig");
const editableSource = @import("tables.zig").editableSource;
const FileScope = @import("tables.zig").FileScope;
const Runs = @import("tables.zig").Runs;
const Iface = @import("tables.zig").Iface;
const Modules = @import("tables.zig").Modules;
const Record = @import("tables.zig").Record;
const Scoped = @import("tables.zig").Scoped;
const Signature = @import("tables.zig").Signature;
const lastName = @import("tables.zig").lastName;
const twins = @import("twins.zig");
const Capability = @import("types.zig").Capability;
const TypeInfo = @import("types.zig").TypeInfo;
const Target = @import("types.zig").Target;
const Condition = @import("types.zig").Condition;
const BuiltinLine = @import("types.zig").BuiltinLine;
const Types = @import("types.zig").Types;
const namedIn = @import("types.zig").namedIn;
const slice_decl = @import("types.zig").slice_decl;
const typeArgsText = @import("types.zig").typeArgsText;
const typeIndex = @import("types.zig").typeIndex;
const typeNameIn = @import("types.zig").typeNameIn;
const isBuiltinName = @import("written_types.zig").isBuiltinName;
const moduleType = @import("written_types.zig").moduleType;
const privateType = @import("written_types.zig").privateType;
const seesType = @import("written_types.zig").seesType;
const testOnlyType = @import("written_types.zig").testOnlyType;
const ownName = @import("written_types.zig").ownName;
const spelledIn = @import("written_types.zig").spelledIn;
const Numeric = @import("numeric.zig").Numeric;

/// A type parameter that takes any type implementing interface `name`, for a fix: `<W:
/// Shape>`, or `<W>` for `std::Format`, which every type implements and no constraint names.
pub fn anyOf(diags: *diag.List, name: []const u8) ![]const u8 {
    if (std.mem.eql(u8, name, StdIface.format.name())) return "<W>";
    return diags.print("<W: {s}>", .{name});
}

/// The fix for type `t`, which doesn't implement interface `i`, in the file `reader`. An
/// instance of a type that implements it for some instances names the condition, and the
/// fix of the type argument that doesn't meet it, the innermost where they nest:
/// "`List` implements `serde::Serialize` if `T: serde::Serialize`, and `Wrap` doesn't: …".
pub fn unmetFixIn(diags: *diag.List, ts: *const Types, t: Type, i: u32, reader: ?*const diag.Source) ![]const u8 {
    const types = ts.typeSlice();
    if (ts.unmetFor(t, i)) |first| {
        var u = first;
        while (u.cond.bound == .iface and !u.nested) u = ts.unmetFor(u.arg, u.cond.bound.iface) orelse break;
        const d_src = if (u.line) |l| l.src else infoAt(types, u.decl).src;
        if (u.nested) {
            const inner = try typeNameIn(diags.arena, types, u.arg, reader);
            // Past two nulls, a struct holding the inner optional has the same hole: an enum.
            const states = if (u.arg.depth() == 1)
                try diags.print("tell the two nulls apart in a type of its own, a struct holding the inner optional as a field (`value: {s}`) or an enum with a variant for each state, or, for a field whose key may be left out, `serde::Presence<{s}>` (absent, null or a value)", .{ inner, try typeNameIn(diags.arena, types, u.arg.item(), reader) })
            else
                "tell the nulls apart in a type of its own, an enum with a variant for each state";
            return diags.print("`?{s}` is an optional of an optional, which has no form on the wire: a null is one null there, so the inner optional's null would read back as the outer's; {s}", .{ inner, states });
        }
        const bound = targetName(types, u.cond.bound, reader orelse d_src);
        const arg = try typeNameIn(diags.arena, types, u.arg, reader);
        const fix = switch (u.cond.bound) {
            .iface => |k| try unmetFixIn(diags, ts, u.arg, k, reader),
            .std => |si| (try stdUnmetFixOnly(diags, ts, u.arg, si, reader)) orelse "",
        };
        const on = targetName(types, u.cond.on, reader orelse d_src);
        const who = if (u.line) |l| l.name else spelledIn(reader, d_src, infoAt(types, u.decl).name);
        const said = if (u.line) |l| try lineSaid(diags, types, l, u.cond.on) else try saidText(diags, types, u.decl, u.cond.on);
        return diags.print("`{s}` implements `{s}` if `{s}`, and `{s}` doesn't implement `{s}`: {s}", .{ who, on, said, arg, bound, fix });
    }
    // A map's key on the wire is text: `String` is the one built-in `serde::MapKey`.
    if (t.namedIndex() == null and infoAt(types, i).src.in_std and std.mem.eql(u8, infoAt(types, i).name, "serde::MapKey")) {
        return diags.print("a map's keys are text on the wire, and `String` is the one built-in `{s}`: make its keys `String`s, written from each key with `${{k}}` and read back with its type's `parse`", .{spelledIn(reader, infoAt(types, i).src, infoAt(types, i).name)});
    }
    // `u8` has no line of `std::serde`'s: a `List<u8>` is bytes (design/encoding.md, The walk: `std::serde`).
    if (t == .u8 and infoAt(types, i).src.in_std and std.mem.startsWith(u8, infoAt(types, i).name, "serde::")) {
        const where = if (ts.lineOf(.u8)) |l| try diags.print(" ({s}:{d})", .{ l.line.src.name, l.line.src.lineCol(l.line.at).line }) else "";
        return diags.print("`u8` is bytes{s}: it implements no `{s}`, so that a struct's `List<u8>` field is written as bytes, not as numbers; hold `u16`s for numbers, or the bytes in a field of a struct of your own", .{ where, spelledIn(reader, infoAt(types, i).src, infoAt(types, i).name) });
    }
    const name = spelledIn(reader, infoAt(types, i).src, infoAt(types, i).name);
    // Only `std` implements one, and a function is handed it as a parameter.
    if (infoAt(types, i).src.in_std) if (Capability.named(name)) |cap| return cap.passFix(diags);
    const errors = infoAt(types, i).iface.?.errors;
    if (t.namedIndex()) |k| {
        const info = infoAt(types, k).*;
        if (info.param) return diags.print("constrain `{s}` by it, as in `{s}: {s}` where `{s}` is declared", .{ info.name, info.name, name, info.name });
        if (info.iface == null) {
            const d = infoAt(types, info.decl(k)).*;
            // Only its own declaration says what a type implements, and `std`'s is not
            // the program's to change.
            if (d.src.in_std) {
                if (infoAt(types, i).src.in_std and std.mem.eql(u8, infoAt(types, i).name, "std::Writer") and
                    std.mem.eql(u8, d.name, "http::ClientStream"))
                {
                    const upload = spelledIn(reader, d.src, "http::Upload");
                    return diags.print("write directly to the client stream and check each result for `{s}.Refused`, then use `finish` to get the response; a `Writer` would hide the refusal", .{upload});
                }
                const held = try typeNameIn(diags.arena, types, t, reader);
                if (errors) return diags.print("hold it in an error type of your own, as in `struct Failure implements std::Error {{ held: {s} }}`", .{held});
                return diags.print("hold it in a struct of your own that implements `{s}`, as in `struct Held implements {s} {{ inner: {s} }}`, and give it `{s}`'s functions", .{ name, name, held, name });
            }
            // The declaration's line names the interface as the declaration's file does.
            const there = spelledIn(d.src, infoAt(types, i).src, infoAt(types, i).name);
            if (errors) return diags.print("declare `{s}` an error type, `{s}`", .{ spelledIn(reader, d.src, d.name), try implementsLine(diags, types, info.decl(k), there) });
            // The compiler writes a `serialize` and a `deserialize` from the marks
            // (`checker/wire.zig`).
            if (infoAt(types, i).src.in_std and (std.mem.eql(u8, infoAt(types, i).name, "serde::Serialize") or std.mem.eql(u8, infoAt(types, i).name, "serde::Deserialize"))) {
                return diags.print("add `{s}` to what `{s}` implements, `{s}`{s}: the compiler writes its `{s}` from {s}", .{ name, spelledIn(reader, d.src, d.name), try implementsLine(diags, types, info.decl(k), there), @import("wire.zig").marksOf(d), if (std.mem.eql(u8, infoAt(types, i).name, "serde::Serialize")) "serialize" else "deserialize", if (d.marks_whole) "its marks" else "them" });
            }
            return diags.print("add `{s}` to what `{s}` implements, `{s}`, and give it `{s}`'s functions", .{ name, spelledIn(reader, d.src, d.name), try implementsLine(diags, types, info.decl(k), there), name });
        }
    }
    if (errors) return "give an error type, an enum or a struct that declares `implements std::Error`";
    return diags.print("give a struct or an enum that implements `{s}`", .{name});
}

/// Explains why a field forces type `i` to be an owner on every target
/// (see `helpers.cOwner`), for a diagnostic in `reader`.
pub fn cOwnerWhy(diags: *diag.List, types: []const TypeInfo, i: u32, o: @import("helpers.zig").COwner, reader: ?*const diag.Source) error{OutOfMemory}![]const u8 {
    const info = infoAt(types, i);
    const name = try namedIn(diags.arena, types, info, reader);
    return switch (o) {
        .field => |f| diags.print("`{s}` holds a type of `c.h`, `{s}: {s}`, so it has one owner on every target: a C type may hold a pointer on one target and not on the next", .{ name, f.name, f.c_written.? }),
        .arg => |k| diags.print("`{s}` is given a C struct, `{s}`, for `{s}`, so it has one owner on every target: a C type may hold a pointer on one target and not on the next", .{ name, try typeNameIn(diags.arena, types, info.args[k], reader), try typeNameIn(diags.arena, types, infoAt(types, info.generic.?).args[k], reader) }),
    };
}

/// Renders a definite witness from `classifyPlain`, following only the selected edges.
pub fn plainWhy(diags: *diag.List, types: []TypeInfo, t: Type, p: Plain, reader: ?*const diag.Source) error{OutOfMemory}![]const u8 {
    switch (p) {
        .plain, .unknown, .cycle => unreachable, // The caller has a definite witness.
        .string => return "a `String` owns its bytes",
        .result => |arm| return plainWhy(diags, types, arm, classifyPlain(types, arm), reader),
        .items => |item| {
            const name = try typeNameIn(diags.arena, types, item, reader);
            const child = classifyPlain(types, item);
            if (child == .string) return diags.print("its items are `{s}`s, which own their bytes", .{name});
            return diags.print("its items are `{s}`s, and {s}", .{ name, try plainWhy(diags, types, item, child, reader) });
        },
        .field, .indirect => |site| {
            const record = site.record(infoAt(types, t.base().namedIndex().?));
            const owner = try namedIn(diags.arena, types, record, reader);
            const f = record.fields[site.index];
            if (p == .indirect) return diags.print("`{s}.{s}` is `indirect`", .{ owner, f.name });
            const field = diag.an(try typeNameIn(diags.arena, types, f.type, reader));
            const child = classifyPlain(types, f.type);
            if (child == .string) return diags.print("`{s}.{s}` is {f}, which owns its bytes", .{ owner, f.name, field });
            return diags.print("`{s}.{s}` is {f}, and {s}", .{ owner, f.name, field, try plainWhy(diags, types, f.type, child, reader) });
        },
        .c_owner => |o| return cOwnerWhy(diags, types, t.base().namedIndex().?, o, reader),
        .parameter, .cleanup, .slice, .handle => {
            const name = try namedIn(diags.arena, types, infoAt(types, t.base().namedIndex().?), reader);
            return switch (p) {
                .parameter => diags.print("`{s}` is a type parameter, which may be any type", .{name}),
                .cleanup => diags.print("`{s}` implements `std::Cleanup`, with a `cleanup` of its own", .{name}),
                .slice => diags.print("`{s}` is a view of items it doesn't own", .{name}),
                .handle => |f| diags.print("`{s}` holds a raw pointer, `{s}`, so it has one owner, as the C object it reaches has", .{ name, f.name }),
                else => unreachable,
            };
        },
    }
}

/// Why `t`, a type argument, given for a type parameter that `s` constrains, doesn't meet
/// it, and the fix, in the file `reader`; null when it does. An interface has had its error.
pub fn stdUnmetFix(diags: *diag.List, ts: *const Types, t: Type, s: StdIface, reader: ?*const diag.Source) !?Unmet {
    const fix = try stdUnmetFixOnly(diags, ts, t, s, reader) orelse return null;
    const why = if (s == .eq or s == .hash or s == .clone)
        (if (try lackText(diags, ts, t, s, reader)) |l| try diags.print(": {s}", .{l}) else "")
    else if (s == .any_thread)
        try diags.print(": {s}", .{try threadWhy(diags, ts, t, ts.threadBound(t).?, reader)})
    else
        "";
    return .{ .why = why, .fix = fix };
}

/// Of a type argument that doesn't meet a constraint: `why`, said after "and `T` doesn't",
/// empty or starting ": ", and the fix.
const Unmet = struct { why: []const u8, fix: []const u8 };

/// Why `t`, a struct or an enum of a generic declaration that names `si`'s interface
/// (`.eq` or `.hash`), lacks its function here, for a message: "`Duo` has `==` if `B:
/// std::Equality`, and its `B` is a `Socket`, which has none"; or an array: "its items are
/// `List<u8>`s, which have no hash". Null when no condition or item of it is the reason.
pub fn lackText(diags: *diag.List, ts: *const Types, t: Type, si: StdIface, reader: ?*const diag.Source) !?[]const u8 {
    const types = ts.typeSlice();
    const none = switch (si) {
        .eq => "`==`",
        .clone => "`clone`",
        else => "hash",
    };
    if (ts.arrayOf(t)) |a| return try diags.print("its items are `{s}`s, which have no {s}", .{ try typeNameIn(diags.arena, types, a.item, reader), none });
    if (ts.whyLacks(t, si)) |u| return try conditionWhy(diags, ts, u, reader);
    if (si == .clone) if (ts.uncloned(t)) |u| {
        if (u != t.base()) return try diags.print("it holds {f}, which has no `clone`", .{diag.an(try typeNameIn(diags.arena, types, u, reader))});
        return try unclonedWhy(diags, ts, u, reader);
    };
    return null;
}

/// Why `u`, itself the blocker of a clone, has none: a lock, a C handle or a resource,
/// the reasons a concrete `.clone()` gives (`members.copyCall`). Null for a type parameter.
fn unclonedWhy(diags: *diag.List, ts: *const Types, u: Type, reader: ?*const diag.Source) !?[]const u8 {
    const i = u.namedIndex() orelse return null;
    const types = ts.typeSlice();
    const info = infoAt(types, i).*;
    if (info.param or info.iface != null) return null;
    if (ts.mutexOf(u) != null) return "a copy of a lock is never wanted";
    const helpers = @import("helpers.zig");
    if (helpers.handlePointer(types, info)) |f| return try diags.print("it holds a raw pointer, `{s}`, and a copy would be a second way into the C object it reaches", .{f.name});
    if (helpers.cOwner(types, info)) |o| return try cOwnerWhy(diags, types, i, o, reader);
    if (info.drops) return "it implements `std::Cleanup` and writes no `clone`: a resource has no meaningful copy";
    return null;
}

/// Why an instance lacks an interface, `u`, a condition of its line its type arguments
/// don't meet, for a message in the file `reader`: "`Duo` has `==` if `B: std::Equality`,
/// and its `B` is a `Socket`, which has none".
pub fn conditionWhy(diags: *diag.List, ts: *const Types, u: Types.Unmet, reader: ?*const diag.Source) ![]const u8 {
    const types = ts.typeSlice();
    const d = infoAt(types, u.decl).*;
    const has = switch (u.cond.on) {
        .std => |si| switch (si) {
            .eq => "has `==`",
            .hash => "has a hash",
            .clone => "has `clone`",
            .ord => "has `<`",
            else => "has it",
        },
        .iface => |k| try diags.print("implements `{s}`", .{spelledIn(reader, infoAt(types, k).src, infoAt(types, k).name)}),
    };
    const lacks = switch (u.cond.bound) {
        .std => |si| switch (si) {
            .eq => "has no `==`",
            .hash => "has no hash",
            .clone => "has no `clone`",
            .ord => "has no order",
            else => "lacks it",
        },
        .iface => |k| try diags.print("doesn't implement `{s}`", .{spelledIn(reader, infoAt(types, k).src, infoAt(types, k).name)}),
    };
    const p = infoAt(types, d.args[u.cond.parameter].namedIndex().?).name;
    const arg = try typeNameIn(diags.arena, types, u.arg, reader);
    const is = if (u.arg.namedIndex()) |k| (if (infoAt(types, k).param) try diags.print("the type parameter `{s}`", .{arg}) else try diags.print("{f}", .{diag.an(arg)})) else try diags.print("{f}", .{diag.an(arg)});
    const holds = if (u.blocker != u.arg) try diags.print(": it holds {f}", .{diag.an(try typeNameIn(diags.arena, types, u.blocker, reader))}) else "";
    return diags.print("`{s}` {s} if `{s}`, and its `{s}` is {s}, which {s}{s}", .{ spelledIn(reader, d.src, d.name), has, try saidText(diags, types, u.decl, u.cond.on), p, is, lacks, holds });
}

/// The fix of `stdUnmetFix`.
fn stdUnmetFixOnly(diags: *diag.List, ts: *const Types, t: Type, s: StdIface, reader: ?*const diag.Source) !?[]const u8 {
    const types = ts.typeSlice();
    const blocker: ?Type = switch (s) {
        .format => return null,
        .any_thread => return try threadFix(diags, ts, ts.threadBound(t) orelse return null, reader),
        .eq => ts.unequal(t) orelse return null,
        .ord => if (ts.ordered(t)) return null else t,
        .hash => ts.unhashed(t) orelse return null,
        .clone => ts.uncloned(t) orelse return null,
    };
    if (blocker) |p| if (p.namedIndex()) |i| if (infoAt(types, i).param) {
        const name = infoAt(types, i).name;
        if (s == .hash and infoAt(types, i).numeric.count() > 0) return try @import("numeric.zig").hashFix(diags, infoAt(types, i).numeric, name);
        const bound = if (s == .clone) targetName(types, ts.cloneBlocker(t, &.{}).?.bound, reader orelse infoAt(types, i).src) else s.name();
        if (s != .clone) return try diags.print("constrain `{s}` by it, as in `{s}: {s}` where `{s}` is declared", .{ name, name, s.name(), name });
        return try diags.print("write `{s}: {s}` where `{s}` is declared", .{ name, bound, name });
    };
    switch (s) {
        .format, .any_thread => unreachable,
        .eq => return try equalityFix(diags, types, blocker.?, reader),
        .hash => return try hashFix(diags, types, blocker.?, reader),
        .clone => return "pass a value that has `clone`, or borrow or move the original where it is needed instead of copying it",
        .ord => {
            if (t.isVector()) return try diags.print("{f}'s `<` gives a mask, one `bool` per lane, so it has no order: pass a number of its lanes, as `v.max()`, or test them, `(a < b).all()`", .{diag.an(@tagName(t))});
            if (t.isMask()) return try diags.print("{f} has no order: pass a number of it, as `m.count()`", .{diag.an(@tagName(t))});
            if (t.namedIndex()) |i| return try orderFix(diags, ts, i, reader);
            return "`std::Order` is implemented by the numbers, `String`, and each struct or enum that names it and writes `<`: pass one of those";
        },
    }
}

/// The fix that gives `t`, a struct or an enum without `==`, or the generic one it is an
/// instance of, `==`: it names `std::Equality`, and the compiler writes `==`. In the file
/// `reader`.
pub fn equalityFix(diags: *diag.List, types: []const TypeInfo, t: Type, reader: ?*const diag.Source) ![]const u8 {
    if (t.isLanes()) return diags.print("{f}'s `==` gives a mask, one `bool` per lane: two are equal where `(a == b).all()`", .{diag.an(@tagName(t))});
    const i = t.namedIndex() orelse return "`==` works on the numbers, `bool`, `String`, and each struct or enum that names `std::Equality`: pass one of those";
    const name = try namedIn(diags.arena, types, infoAt(types, i).*, reader);
    if (infoAt(types, i).func != null) return diags.print("`{s}` is a function type, which has no `==`: to tell functions apart, hold an enum with a variant for each, and `match` on it", .{name});
    // Its padding is whatever C left there (design/c-abi.md, C structs, unions and function pointers).
    if (infoAt(types, i).c_record != null) return if (infoAt(types, i).fields.len > 0) diags.print("a C struct has no `==`, its padding being whatever C left there: compare the fields that decide, as `a.{s} == b.{s}`", .{ infoAt(types, i).fields[0].name, infoAt(types, i).fields[0].name }) else "a C struct has no `==`, its padding being whatever C left there: compare what decides";
    const d = infoAt(types, i).decl(i);
    if (infoAt(types, i).iface != null) return diags.print("`{s}` is an interface, whose value has only its functions: compare what one of them gives", .{name});
    if (infoAt(types, d).src.in_std and infoAt(types, d).isEnum()) return diags.print("`{s}` has no `==`: tell its variants apart with `match`, an arm for each, as `match x {{ {s}.{s} => … }}`", .{ name, name, infoAt(types, d).variants.?[0].name.text });
    if (!editableSource(infoAt(types, d).src)) return diags.print("`{s}` has no `==`: compare what its functions give", .{name});
    const fields = if (infoAt(types, d).variants) |vs| for (vs) |v| {
        if (v.fields.len > 0) break true;
    } else false else true;
    const how = if (!infoAt(types, d).isEnum()) "the fields" else if (fields) "the variants and their fields" else "the variants";
    return diags.print("add `std::Equality` to `{s}`'s line: `{s}`; the compiler then writes its `==`, which compares {s}", .{ spelledIn(reader, infoAt(types, d).src, infoAt(types, d).name), try implementsLine(diags, types, d, "std::Equality"), how });
}

/// The fix that gives `t`, a type without `.hash()`, a hash: a struct or an enum names
/// `std::Hash`, and the compiler writes `hash`, unless it writes its own `==`. In the file
/// `reader`.
pub fn hashFix(diags: *diag.List, types: []const TypeInfo, t: Type, reader: ?*const diag.Source) ![]const u8 {
    const pass = "`std::Hash` is implemented by the integers, `bool`, `String`, each struct or enum that names it, and arrays of these";
    if (t.isFloat()) return pass ++ "; not by a float, which isn't equal to itself when it is NaN: pass one of those, as an integer that counts what the float measures";
    if (t.isLanes()) return diags.print("{f} is no key: its `==` gives a mask, one `bool` per lane; key on what decides, a number of its lanes, or a struct of the package's whose fields hold them", .{diag.an(@tagName(t))});
    // A field hashes an optional's item.
    if (t.isOptional()) return diags.print("an optional has no hash of its own, but a field of one hashes its item: hold it in a struct that names `std::Hash`, as `struct Slot implements std::Equality, std::Hash {{ value: {s} }}`", .{try typeNameIn(diags.arena, types, t, reader)});
    const i = t.namedIndex() orelse return pass ++ ": pass one of those";
    // Its padding is whatever C left there (design/c-abi.md, C structs, unions and function pointers).
    if (infoAt(types, i).c_record != null) return if (infoAt(types, i).fields.len > 0) diags.print("a C struct has no hash, its padding being whatever C left there: key on the fields that decide, as `{s}`, or on a struct of the package's that holds them", .{infoAt(types, i).fields[0].name}) else "a C struct has no hash, its padding being whatever C left there: key on what decides";
    const d = infoAt(types, i).decl(i);
    if (infoAt(types, d).src.in_std and std.mem.eql(u8, infoAt(types, d).name, "List") and infoAt(types, i).generic != i) {
        const item = infoAt(types, i).args[0];
        return diags.print("a `List` has no hash: hold the items in an array, `[N]{s}`, when every value has the same count, N{s}", .{ try typeNameIn(diags.arena, types, item, reader), if (item == .u8) "; or in a `String` when they are text" else "" });
    }
    if (!editableSource(infoAt(types, d).src) or infoAt(types, i).iface != null or infoAt(types, i).func != null) return pass ++ ": pass one of those";
    if (infoAt(types, d).own_eq) return diags.print("give `{s}` a hash: `{s}`, and, since it writes its own `==`, `{s} {{ … }}`, {s}", .{ spelledIn(reader, infoAt(types, d).src, infoAt(types, d).name), try implementsLine(diags, types, d, "std::Hash"), try stdFnHeader(diags, types, d, .hash), try hashHow(diags, types, d) });
    // A key needs `==` too, which the compiler writes from the same fields.
    const add = if (infoAt(types, d).std_ifaces.contains(.eq)) "std::Hash" else "std::Equality, std::Hash";
    return diags.print("add `{s}` to `{s}`'s line: `{s}`; the compiler then writes its `{s}` from the fields", .{ add, spelledIn(reader, infoAt(types, d).src, infoAt(types, d).name), try implementsLine(diags, types, d, add), if (infoAt(types, d).std_ifaces.contains(.eq)) "hash" else "==` and `hash" });
}

/// How the `hash` of struct or enum `d`, which writes its own `==`, is written, for a fix:
/// from the hashes of the fields its `==` compares, each halved, since a sum of two may
/// overflow, which panics.
fn hashHow(diags: *diag.List, types: []const TypeInfo, d: u32) ![]const u8 {
    const fields = if (infoAt(types, d).isEnum()) &.{} else infoAt(types, d).fields;
    const what = "equal for the values its `==` finds equal, so from the fields it compares and no others";
    if (fields.len == 1) return diags.print(what ++ ", as `a.{s}.hash()`", .{fields[0].name});
    if (fields.len > 1) return diags.print(what ++ ", as `a.{s}.hash() / 2 + a.{s}.hash() / 2` where it compares those two: halved, since a sum of two hashes may overflow, which panics", .{ fields[0].name, fields[1].name });
    if (infoAt(types, d).isEnum()) return what ++ ", as a `match` that returns another number's `.hash()` in each arm";
    return what;
}

/// The first line of the declaration of struct or enum `i`, with `add`, one interface or a
/// list, beside what it implements already, which stays on the line:
/// `struct Pair<A, B> implements Shape, std::Equality, std::Order {`.
fn implementsLine(diags: *diag.List, types: []const TypeInfo, i: u32, add: []const u8) ![]const u8 {
    const d = infoAt(types, i).*;
    // A `std` interface in `add` takes its place among the type's own, as `std::Equality`
    // before `std::Hash`, and `std::Error` first; any other goes last.
    var std_ifaces = d.std_ifaces;
    var is_error = d.is_error;
    var others: std.ArrayList(u8) = .empty;
    var added = std.mem.splitSequence(u8, add, ", ");
    while (added.next()) |name| {
        if (std.mem.eql(u8, name, "std::Error")) {
            is_error = true;
            continue;
        }
        const si = for (std.enums.values(StdIface)) |x| {
            if (std.mem.eql(u8, x.name(), name)) break x;
        } else null;
        if (si) |x| std_ifaces.insert(x) else try others.print(diags.arena, ", {s}", .{name});
    }
    var list: std.ArrayList(u8) = .empty;
    if (is_error) try list.appendSlice(diags.arena, ", std::Error");
    if (d.drops) try list.appendSlice(diags.arena, ", std::Cleanup");
    // Each with the condition its line writes after it.
    for (d.implements, d.implements_at) |k, p| try list.print(diags.arena, ", {s}{s}", .{ p.text, try saidIf(diags, types, i, .{ .iface = k }) });
    // One it adds, with what the compiler's `==` or `hash` needs: `std::Hash if T: std::Hash`.
    for (std.enums.values(StdIface)) |x| if (std_ifaces.contains(x)) try list.print(diags.arena, ", {s}{s}", .{ x.name(), if (d.std_ifaces.contains(x)) try saidIf(diags, types, i, .{ .std = x }) else try neededIf(diags, types, i, x) });
    try list.appendSlice(diags.arena, others.items);
    // As its declaration is written, in its own module: `pub struct Span`, not `scan::Span`.
    return diags.print("{s}{s} {s}{s} implements {s} {{", .{ if (d.public) "pub " else "", if (d.isEnum()) "enum" else "struct", if (d.src.in_std) d.name else lastName(d.name), try declParams(diags, types, i), list.items[2..] });
}

/// The type parameters of struct or enum `i` as its declaration writes them, as `<A, B>`,
/// or nothing.
fn declParams(diags: *diag.List, types: []const TypeInfo, i: u32) ![]const u8 {
    const d = infoAt(types, i).*;
    if (d.generic == null) return "";
    return diags.print("<{s}>", .{try typeArgsText(diags.arena, types, d.args, d.src)});
}

/// The header of the function struct or enum `i` writes to implement `s`, as its own
/// module writes it: `fn (a: Point) < (b: Point) bool`.
fn stdFnHeader(diags: *diag.List, types: []const TypeInfo, i: u32, s: StdIface) ![]const u8 {
    const t = try diags.print("{s}{s}", .{ ownName(infoAt(types, i).*), try declParams(diags, types, i) });
    if (s == .hash) return diags.print("fn (a: {s}).hash() u64", .{t});
    if (s == .format) return diags.print("fn (x: {s}).format(out: mut String)", .{t});
    return diags.print("fn (a: {s}) {s} (b: {s}) bool", .{ t, s.function(), t });
}

fn stdImport(diags: *diag.List, types: *const Types, src: *const diag.Source) ![]const u8 {
    const files = if (types.input) |input| input.files else types.files;
    for (files) |f| if (f.src == src) return f.importIt(diags.arena, Modules.root);
    return "";
}

/// The fix that gives struct or enum `i`, or the generic one it is an instance of, an
/// order: it names `std::Order`, and writes `<`. In the file `reader`.
pub fn orderFix(diags: *diag.List, store: *const Types, i: u32, reader: ?*const diag.Source) ![]const u8 {
    const types = store.typeSlice();
    const d = infoAt(types, i).decl(i);
    if (!editableSource(infoAt(types, d).src) or infoAt(types, d).iface != null or infoAt(types, d).pointer or infoAt(types, d).func != null or infoAt(types, d).array != null or infoAt(types, d).c_record != null)
        return diags.print("`{s}` has no order: compare the values its functions or fields give, or wrap it in a type with `std::Order`", .{try namedIn(diags.arena, types, infoAt(types, i).*, reader)});
    return diags.print("give `{s}` an order: `{s}`{s}, and `{s} {{ … }}`, true when `a` comes before `b`", .{ spelledIn(reader, infoAt(types, d).src, infoAt(types, d).name), try implementsLine(diags, types, d, "std::Order"), try stdImport(diags, store, infoAt(types, d).src), try stdFnHeader(diags, types, d, .ord) });
}

/// Gives each interface its functions, as signatures attached to it, with the interface
/// as the type of the value each is called on: its own, then each it inherits that it
/// doesn't declare, from the nearest interface it extends first. Reports a function that
/// isn't declared on a value of `Self`.
pub fn interfaceSigs(arena: Allocator, diags: *diag.List, r: *Resolver, sigs: *std.ArrayList(Signature)) !void {
    const nominal = r.nominal;
    for (nominal.start..nominal.end) |k| {
        const t = r.types.typeAt(k).*;
        const it = t.iface orelse continue;
        const src = t.src;
        var list: std.ArrayList(Iface.Slot) = .empty;
        for (it.decl.fns) |f| {
            if (f.operator == null) try checkName(diags, src, f.name, "function");
            const twice = for (list.items) |x| {
                if (std.mem.eql(u8, x.decl.name.text, f.name.text)) break x;
            } else null;
            if (twice) |x| {
                try report(diags, src, f.name.start, "duplicate-function", try diags.print("`{s}` already has a function `{s}`, on line {d}", .{ spelledIn(src, t.src, t.name), f.name.text, src.lineCol(x.decl.name.start).line }), "rename one of them, or remove one");
                continue;
            }
            // The standard comparison constraints have no interface-value slots.
            if (f.operator) |op| {
                const required = if (op == .eq) "std::Equality" else "std::Order";
                if (!src.in_std or !std.mem.eql(u8, t.name, required))
                    try report(diags, src, f.name.start, "operator-interface", "only `std::Equality` and `std::Order` have operator members; an interface value can hold a different concrete type on each side", "use a named function in this interface, or constrain a shared type parameter");
                continue;
            }
            // `fn write(w: mut Self, …)`, `fn Point.new()` or `fn (w: Writer).write()`.
            const value_ok = f.on_value and std.mem.eql(u8, f.params[0].type_name.text, "Self");
            // `fn Self.new() Self`: a function on the type itself.
            const on_self = f.onSelf();
            if (!value_ok and !on_self) {
                const at = if (f.on_value) f.params[0].type_name.start else f.name.start;
                // One that gives a `Self` is read as one on the type itself.
                if (!f.on_value) if (f.ret) |ret| if (std.mem.eql(u8, ret.text, "Self") or std.mem.startsWith(u8, ret.text, "Self!")) {
                    var fixed = ast.FnHeader.of(f);
                    fixed.owner = "Self";
                    try report(diags, src, at, "interface-value", try diags.print("a function of an interface is declared on a value of `Self`, the type that implements it, or on that type itself: `{s}` is neither", .{f.name.text}), try diags.print("write `{f}`, which is called on the type, as `T.{s}(…)`", .{ fixed, f.name.text }));
                    continue;
                };
                var fixed = ast.FnHeader.of(f);
                fixed.owner = null;
                fixed.params = f.params;
                fixed.value = .{ .name = .{ .text = "x", .start = 0 }, .mode = null, .type_name = .{ .text = "Self", .start = 0 } };
                if (f.params.len > 0 and (std.mem.eql(u8, f.params[0].type_name.text, "Self") or std.mem.eql(u8, f.params[0].type_name.text, t.name))) {
                    fixed.value = f.params[0];
                    fixed.value.?.type_name.text = "Self";
                    fixed.params = f.params[1..];
                }
                try report(diags, src, at, "interface-value", try diags.print("a function of an interface is declared on a value of `Self`, the type that implements it, as its call is made on one: `{s}` is not", .{f.name.text}), try diags.print("write `{f}`", .{fixed}));
                continue;
            }
            if (value_ok) if (f.params[0].mode) |m| if (m.kind == .own) {
                var fixed = ast.FnHeader.of(f);
                fixed.value.?.mode = null;
                fixed.elide = true;
                try report(diags, src, m.start, "not-built", try diags.print("a function of an interface that takes its value with `own` is not built yet: `{s}` is called through a borrow", .{f.name.text}), try diags.print("take it read-only, `{f}`, or as `mut`; a function that takes any implementing value with `own` takes a type parameter: `fn {s}<T: {s}>(x: own T)`", .{ fixed, f.name.text, spelledIn(src, t.src, t.name) }));
                continue;
            };
            r.in_interface = ownName(t);
            r.on_self = on_self;
            r.exposer = if (t.public) .{ .name = spelledIn(src, t.src, t.name), .part = try diags.print("the signature of `{s}.{s}`", .{ spelledIn(src, t.src, t.name), f.name.text }) } else null;
            defer r.exposer = null;
            var sig = try signature(arena, diags, r, src, isTestFile(src), f, .{ .decl = @intCast(k), .type = Type.ofNamed(@intCast(k)) }, &.{});
            r.in_interface = null;
            r.on_self = false;
            sig.name = try diags.print("{s}.{s}", .{ t.name, f.name.text });
            sig.owner_text = null;
            sig.kind = if (on_self) .required else .dispatch;
            if (src.in_std and std.mem.eql(u8, t.name, "std::Reader") and std.mem.eql(u8, sig.short, "read")) {
                sig.reader_read = true;
                sig.must_use = true;
            }
            try list.append(arena, .{ .sig = @intCast(sigs.items.len), .decl = f, .format = it.every });
            try sigs.append(arena, sig);
        }
        it.own = list.items;
    }
    // `std::Format`, whose `format` every interface has after its own functions.
    const format: ?u32 = for (0..nominal.count()) |i| {
        const k = nominal.idAt(i);
        const t = r.types.typeAt(k);
        if (t.iface != null and t.iface.?.every) break k;
    } else null;
    for (nominal.start..nominal.end) |k| {
        const t = r.types.typeAt(k).*;
        const it = t.iface orelse continue;
        var slots: std.ArrayList(Iface.Slot) = .empty;
        try slots.appendSlice(arena, it.own);
        // The interface that declares each slot.
        var from: std.ArrayList(u32) = .empty;
        for (it.own) |_| try from.append(arena, @intCast(k));
        var inherited: std.ArrayList(u32) = .empty;
        try inherited.appendSlice(arena, it.ancestors);
        if (format) |f| if (f != k) try inherited.append(arena, f);
        for (inherited.items) |a| for (r.types.typeAt(a).iface.?.own) |x| {
            const known = for (slots.items, 0..) |y, i| {
                if (std.mem.eql(u8, y.decl.name.text, x.decl.name.text)) break i;
            } else null;
            if (known) |i| {
                // A type has one function of a name, so the table can't hold two
                // signatures for it.
                try nameClash(diags, r.types.typeSlice(), @intCast(k), from.items[i], slots.items[i], a, x, sigs.items);
                continue;
            }
            try from.append(arena, @intCast(a));
            var sig = sigs.items[x.sig];
            // One on the type itself takes no value, and its `Self` is bound where it is
            // implemented or constrains a type parameter, as the one it inherits from.
            if (x.decl.on_value) {
                sig.params = try arena.dupe(Signature.Param, sig.params);
                @constCast(sig.params)[0].type = Type.ofNamed(@intCast(k));
            }
            sig.owner = @intCast(k);
            sig.owner_type = Type.ofNamed(@intCast(k));
            sig.name = try diags.print("{s}.{s}", .{ t.name, x.decl.name.text });
            try slots.append(arena, .{ .sig = @intCast(sigs.items.len), .decl = x.decl, .format = x.format });
            try sigs.append(arena, sig);
        };
        var receivers: std.ArrayList(Iface.Slot) = .empty;
        var statics: std.ArrayList(Iface.Slot) = .empty;
        for (slots.items) |x| try (if (x.decl.on_value) &receivers else &statics).append(arena, x);
        it.slots = receivers.items;
        it.statics = statics.items;
    }
}

/// Reports interface `k` when it has two functions named alike with different signatures:
/// `p`, declared by interface `pi`, and `q`, by `qi`, which `k` extends, as `pi` may. A
/// clash that an interface `k` extends has too is reported there, and not again.
fn nameClash(diags: *diag.List, types: []const TypeInfo, k: u32, pi: u32, p: Iface.Slot, qi: u32, q: Iface.Slot, sigs: []const Signature) !void {
    const a = sigs[p.sig];
    const b = sigs[q.sig];
    if (sameShape(a, b) or erred(a) or erred(b)) return;
    const t = infoAt(types, k).*;
    const name = p.decl.name.text;
    // Every interface has `std::Format`'s `format`; a clash with it is reported where the
    // other `format` is declared.
    if (q.format) {
        if (pi != k) return;
        return report(diags, t.src, p.decl.name.start, "interface-clash", try diags.print("`{s}` declares `format` as `{f}`, and every interface has `std::Format`'s, `fn (x: Self).format(out: mut String)`, which `${{…}}` calls: a type that implements `{s}` has one `format`, with one signature", .{ ownName(t), ast.FnHeader.of(p.decl), ownName(t) }), "rename it; a value of any interface has `format` already");
    }
    if (pi == k) {
        return report(diags, t.src, p.decl.name.start, "interface-clash", try diags.print("`{s}` declares `{s}` as `{f}`, and `{s}`, which it extends, declares it `{f}`: a type that implements `{s}` has one `{s}`, with one signature", .{ ownName(t), name, ast.FnHeader.of(p.decl), spelledIn(t.src, infoAt(types, qi).src, infoAt(types, qi).name), ast.FnHeader.of(q.decl), ownName(t), name }), try diags.print("remove it here, as `{s}` has `{s}`'s `{s}` already; or rename it", .{ ownName(t), spelledIn(t.src, infoAt(types, qi).src, infoAt(types, qi).name), name }));
    }
    for (t.iface.?.extends) |e| {
        const it = infoAt(types, e).iface.?;
        if (it.reaches(e, pi) and it.reaches(e, qi)) return;
    }
    try report(diags, t.src, t.name_start, "interface-clash", try diags.print("`{s}` extends `{s}` and `{s}`, which each declare `{s}`, as `{f}` and `{f}`: a type that implements `{s}` has one `{s}`, with one signature", .{ ownName(t), spelledIn(t.src, infoAt(types, pi).src, infoAt(types, pi).name), spelledIn(t.src, infoAt(types, qi).src, infoAt(types, qi).name), name, ast.FnHeader.of(p.decl), ast.FnHeader.of(q.decl), ownName(t), name }), try diags.print("give the two `{s}` one signature, or rename one of them", .{name}));
}

/// What joins a reason to those before it in `wrong`, of `checkCleanups`.
fn andIt(wrong: std.ArrayList(u8)) []const u8 {
    return if (wrong.items.len > 0) "; and it " else "";
}

/// Checks the `cleanup` of each struct and enum: one that implements `std::Cleanup` writes
/// `fn (x: mut Self)->cleanup()`, which nothing calls but the drop of a value of it, so it
/// counts as called, as a function an interface's table holds does, and is added to
/// `implementing`; one that doesn't names no function `cleanup`. `checkCloneLine`
/// checks its written clone hook, if any.
pub fn checkCleanups(arena: Allocator, diags: *diag.List, types: *Types, nominal: Runs, sigs: []Signature, run: Runs, implementing: *std.ArrayList(u32)) !void {
    for (types.allTypes()[nominal.start..nominal.end], nominal.start..) |info, k_| {
        if (info.param or info.iface != null or info.func != null) continue;
        const k: u32 = @intCast(k_);
        const t = try diags.print("{s}{s}", .{ ownName(info), try declParams(diags, types.typeSlice(), k) });
        const found: ?usize = for (sigs[run.start..run.end], run.start..) |sig, j| {
            if (sig.kind == .declared and sig.owner == k and std.mem.eql(u8, sig.short, "cleanup")) break j;
        } else null;
        if (!info.drops) {
            const j = found orelse continue;
            // A function of an interface of the module may be named so.
            if (sigs[j].fixed_by != null) continue;
            try report(diags, sigs[j].src, sigs[j].name_start, "unnamed-interface", try diags.print("`cleanup` is the function of `std::Cleanup`, which the compiler calls as a value goes out of scope, and `{s}` doesn't name `std::Cleanup`", .{ownName(info)}), try diags.print("name it: `{s}`; or rename the function", .{try implementsLine(diags, types.typeSlice(), k, "std::Cleanup")}));
            continue;
        }
        const f = found orelse {
            // Its old name, Rust's: `fn (x: mut Fd)->drop()`.
            const old: ?usize = for (sigs[run.start..run.end], run.start..) |sig, j| {
                if (sig.kind == .declared and sig.owner == k and std.mem.eql(u8, sig.short, "drop")) break j;
            } else null;
            if (old) |j| {
                const sig = sigs[j];
                const edit = try diags.arena.dupe(diag.Piece, &.{.{ .start = sig.name_start, .end = sig.name_start + @as(u32, "drop".len), .text = "cleanup" }});
                try diags.addEdit(sig.src, sig.name_start, "missing-function", try diags.print("`{s}` implements `std::Cleanup`, whose one function is `cleanup`, not `drop`: the compiler calls it as a value goes out of scope", .{ownName(info)}), "rename it `cleanup`", edit);
                continue;
            }
            try report(diags, info.src, info.name_start, "missing-function", try diags.print("`{s}` implements `std::Cleanup`, and has no `cleanup`", .{ownName(info)}), try diags.print("write `fn ({s}: mut {s})->cleanup() {{ … }}`, which frees what it holds; or remove `std::Cleanup`: without it a value is freed with its fields", .{ valueName("x", ownName(info)), t }));
            continue;
        };
        const sig = &sigs[f];
        // What it gets wrong, each a reason; the fix is the one signature.
        var wrong: std.ArrayList(u8) = .empty;
        const value = if (sig.on_value) sig.params[0].name else valueName("x", ownName(info));
        if (!sig.on_value) {
            try wrong.print(arena, "{s}is declared on the value it frees", .{andIt(wrong)});
        } else if (!sig.params[0].mut) {
            try wrong.print(arena, "{s}takes its value with `mut`{s}", .{ andIt(wrong), if (sig.params[0].own) ", as the compiler frees its fields after it" else ", as freeing it changes it" });
        }
        const rest = if (sig.on_value) sig.params[1..] else sig.params;
        const capability: ?Signature.Param = for (rest) |p| {
            if (types.capability(p.type) != null) break p;
        } else null;
        if (capability) |p| {
            try wrong.print(arena, "{s}takes no other parameter, so no capability, as `{s}`: closing what a value holds needs none, and I/O that can fail, as a flush, is a call written before the value goes out of scope", .{ andIt(wrong), p.name });
        } else if (rest.len > 0) {
            try wrong.print(arena, "{s}takes no other parameter, as the compiler calls it with nothing to pass", .{andIt(wrong)});
        }
        if (sig.ret != null) try wrong.print(arena, "{s}returns nothing, as `cleanup` can't fail and nothing reads a result", .{andIt(wrong)});
        if (wrong.items.len > 0) {
            try report(diags, sig.src, sig.name_start, "signature-mismatch", try diags.print("`{s}` is the `cleanup` of `std::Cleanup`, `fn (x: mut Self)->cleanup()`, which {s}", .{ spelledIn(info.src, sig.src, sig.name), wrong.items }), try diags.print("declare it `fn ({s}: mut {s})->cleanup()`", .{ value, t }));
        }
        sig.fixed_by = "std::Cleanup";
        try implementing.append(arena, @intCast(f));
    }
}

/// Gives each type parameter constrained by interfaces their functions, as signatures
/// attached to it, with it as the type of the value each is called on. A call of one names
/// the type argument's function of that name once the instance is made (see
/// `instantiate`). Reports two constraints that each declare a function of one name with
/// different signatures, which no type meets, as a type has one function of a name.
pub fn constraintSigs(arena: Allocator, diags: *diag.List, types: *Types, sigs: *std.ArrayList(Signature), start: u32) !void {
    for (start..types.typeSlice().len) |k| try constraintSigsOf(arena, diags, types, sigs, @intCast(k));
}

/// `constraintSigs` for type `k` alone, as one made after them (`wire.install`).
pub fn constraintSigsOf(arena: Allocator, diags: *diag.List, types: *Types, sigs: *std.ArrayList(Signature), k: u32) !void {
    {
        const t = types.typeAt(k).*;
        if (!t.param or t.constraints.len == 0) return;
        const first: usize = sigs.items.len;
        // Where each of `sigs.items[first..]` comes from: the constraint, by its place in
        // `t.constraints`, and its slot.
        var from: std.ArrayList(struct { u32, Iface.Slot }) = .empty;
        for (t.constraints, 0..) |c, ci| for ([_][]const Iface.Slot{ types.typeAt(c).iface.?.slots, types.typeAt(c).iface.?.statics }) |list| for (list) |x| {
            // A value of any type has `format` already.
            if (x.format) continue;
            const known = for (sigs.items[first..], from.items) |y, yf| {
                if (std.mem.eql(u8, y.short, x.decl.name.text)) break yf;
            } else null;
            if (known) |yf| {
                const a = sigs.items[yf[1].sig];
                const b = sigs.items[x.sig];
                // A clash among the constraints of a generic type is reported on the type.
                const here = ci >= t.inherited_constraints;
                if (here and !sameShape(a, b) and !erred(a) and !erred(b)) {
                    const ai = t.constraints[yf[0]];
                    try report(diags, t.src, t.name_start, "interface-clash", try diags.print("`{s}` is constrained by `{s}` and `{s}`, which each declare `{s}`, as `{f}` and `{f}`: a type has one `{s}`, with one signature, so no type implements both", .{ t.name, spelledIn(t.src, types.typeAt(ai).src, types.typeAt(ai).name), spelledIn(t.src, types.typeAt(c).src, types.typeAt(c).name), x.decl.name.text, ast.FnHeader.of(yf[1].decl), ast.FnHeader.of(x.decl), x.decl.name.text }), try diags.print("give the two `{s}` one signature, or rename one of them; or constrain `{s}` by one of the two", .{ x.decl.name.text, t.name }));
                }
                continue;
            }
            try from.append(arena, .{ @intCast(ci), x });
            var sig = sigs.items[x.sig];
            if (x.decl.on_value) {
                sig.params = try arena.dupe(Signature.Param, sig.params);
                @constCast(sig.params)[0].type = Type.ofNamed(@intCast(k));
            } else sig.ret = try types.bindSelf(sig.ret, Type.ofNamed(@intCast(k)));
            sig.owner = @intCast(k);
            sig.owner_type = Type.ofNamed(@intCast(k));
            sig.name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ t.name, x.decl.name.text });
            sig.kind = .constraint;
            try sigs.append(arena, sig);
        };
    }
}

/// The only written Clone line is the contract of a cleanup type's own hook. The
/// compiler's structural clone needs no line, even when it needs fields to have one.
fn checkCloneLine(arena: Allocator, diags: *diag.List, types: *Types, s: u32, sigs: []Signature, run: Runs, out: *std.ArrayList(u32)) !void {
    const info = types.typeAt(s).*;
    if (info.iface != null or info.alias != null) return;
    const on: Target = .{ .std = .clone };
    const named = info.std_ifaces.contains(.clone);
    const at = info.std_at.get(.clone);
    const name = ownName(info);
    if (!info.drops) {
        if (named) try removeCloneLine(diags, info, at, "derived-clone", try diags.print("`{s}` names `std::Clone`, but the compiler decides its clone from the copied fields", .{name}));
        return;
    }
    const j = for (sigs[run.start..run.end], run.start..) |g, k| {
        if (g.kind == .declared and g.owner == s and std.mem.eql(u8, g.short, "clone")) break k;
    } else {
        if (named) try removeCloneLine(diags, info, at, "missing-function", try diags.print("`{s}` names `std::Clone` but writes no `clone`: the compiler can't copy a cleanup type from its fields", .{name}));
        return;
    };
    const sig = sigs[j];
    try out.append(arena, @intCast(j));
    const self = sig.on_value and sig.params.len == 1 and !sig.params[0].mut and !sig.params[0].own;
    const ret_ok = if (sig.ret) |r| r == .err or (sig.params.len > 0 and (sig.params[0].type == .err or r == sig.params[0].type)) else false;
    if (!(self and ret_ok and sig.view == null and sig.type_params.len == sig.owner_type_params)) {
        const value = if (sig.on_value) sig.params[0].name else valueName("x", name);
        const t = try diags.print("{s}{s}", .{ name, try declParams(diags, types.typeSlice(), s) });
        try report(diags, sig.src, sig.name_start, "signature-mismatch", try diags.print("`{s}` is the copy of `{s}`, which implements `std::Cleanup`, and the compiler calls it to clone a value that holds one, so it is `fn (x: Self).clone() Self`: on a read-only value, with no other parameter, returning the copy", .{ spelledIn(info.src, sig.src, sig.name), name }), try diags.print("declare it `fn ({s}: {s}).clone() {s}`", .{ value, t, t }));
        return;
    }
    var needed: std.ArrayList(Needed) = .empty;
    try addedNeeds(diags, types.typeSlice(), s, sig, "std::Clone", &needed);
    if (named) {
        sigs[j].fixed_by = "std::Clone";
        try lineExact(diags, types, s, on, needed.items, null);
        return;
    }
    var clause: std.ArrayList(u8) = .empty;
    try clause.appendSlice(arena, "std::Clone");
    for (info.args, 0..) |p, k| {
        var first = true;
        for (needed.items) |n| if (n.need.parameter == k and !givenBy(types.typeSlice(), p, n.need.bound)) {
            if (first) {
                try clause.print(arena, "{s}{s}:", .{ if (clause.items.len == "std::Clone".len) " if " else " && ", types.typeAt(p.namedIndex().?).name });
                first = false;
            } else try clause.appendSlice(arena, " &");
            try clause.print(arena, " {s}", .{targetName(types.typeSlice(), n.need.bound, info.src)});
        };
    }
    const written = info.written_implements;
    const end = clauseEnd(info, written.len - 1);
    const text = info.src.text;
    const comma = end < text.len and text[end] == ',';
    const pos = end + @intFromBool(comma);
    const fix = try diags.print("write `{s}` on `{s}`'s line", .{ clause.items, name });
    const message = try diags.print("`{s}` writes `clone` but doesn't state `std::Clone`: its line says which instances the hook can copy", .{name});
    const insert = if (comma) try diags.print("\n    {s},", .{clause.items}) else try diags.print(", {s}", .{clause.items});
    const piece: diag.Piece = .{ .start = pos, .end = pos, .text = insert };
    try diags.addEdit(info.src, atOrName(info, sig.src, sig.name_start), "unnamed-interface", message, fix, try arena.dupe(diag.Piece, &.{piece}));
}

fn atOrName(info: TypeInfo, hook_src: *const diag.Source, hook_at: u32) u32 {
    return if (info.src == hook_src) hook_at else info.name_start;
}

fn clauseEnd(info: TypeInfo, i: usize) u32 {
    const p = info.written_implements[i];
    var end = p.start + @as(u32, @intCast(p.text.len));
    for (info.written_conditions) |part| if (part.on == i) {
        end = part.end;
    };
    return end;
}

fn removeCloneLine(diags: *diag.List, info: TypeInfo, at: u32, code: []const u8, message: []const u8) !void {
    const paths = info.written_implements;
    const pos = for (paths, 0..) |p, i| {
        if (p.start == at) break i;
    } else unreachable;
    const text = info.src.text;
    const end = clauseEnd(info, pos);
    const first, const last: u32 = if (paths.len == 1) blk: {
        const kw = std.mem.lastIndexOf(u8, text[0..at], "implements").?;
        const start = std.mem.trimEnd(u8, text[0..kw], " \t\n").len;
        const after = end + @intFromBool(text[end] == ',');
        break :blk .{ @as(u32, @intCast(start)), @as(u32, @intCast(text.len - std.mem.trimStart(u8, text[after..], " \t\n").len)) };
    } else if (pos + 1 < paths.len) .{ at, paths[pos + 1].start } else if (text[end] == ',')
        .{ clauseEnd(info, pos - 1) + 1, end + 1 }
    else
        .{ clauseEnd(info, pos - 1), end };
    const edit = try diags.arena.dupe(diag.Piece, &.{.{ .start = first, .end = last, .text = if (paths.len == 1) " " else "" }});
    try diags.addEdit(info.src, at, code, message, "remove `std::Clone` from the line", edit);
}

/// Checks that each struct and enum gives every function of each interface it implements,
/// with the interface's signature, `Self` its own type. Returns those functions.
pub fn conformance(arena: Allocator, diags: *diag.List, types: *Types, nominal: Runs, sigs: []Signature, run: Runs, fn_decls: []const *const ast.Fn, operator_index: *const operators.Index) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (nominal.start..nominal.end) |k_| {
        const s: u32 = @intCast(k_);
        const t = types.typeAt(s).*;
        // Each error is reported in a file of `t`'s module, where its own names are bare.
        const t_name = ownName(t);
        const written = try typeNameIn(arena, types.typeSlice(), Type.ofNamed(s), t.src);
        for (t.implements, t.implements_at) |ii, at| {
            const iface = types.typeAt(ii).*;
            // What its functions' headers constrain the type's parameters by beyond its own
            // constraints: the line's condition says exactly that (design/generics.md, Interfaces and generics).
            var needed: std.ArrayList(Needed) = .empty;
            // A function missing has its error, and its need is unknown.
            var complete = true;
            for ([_][]const Iface.Slot{ iface.iface.?.slots, iface.iface.?.statics }) |list| for (list) |x| {
                // Every type has a `format`, its own or the compiler's.
                if (x.format) continue;
                var want = sigs[x.sig];
                const found: ?u32 = for (sigs[run.start..], run.start..) |g, k| {
                    if (g.kind == .declared and g.owner == s and std.mem.eql(u8, g.short, want.short))
                        break twins.forMark(sigs[k], @intCast(k), want.arrow());
                } else null;
                var expected = ast.FnHeader.of(x.decl);
                if (want.on_value) {
                    expected.value.?.type_name.text = written;
                    expected.value.?.name.text = valueName("_", t_name);
                    if (want.view == 0) expected.view = expected.value.?.name.text;
                } else expected.owner = written;
                // Its types as `t`'s file writes them, `wire::ParseError`, with `t` for `Self`.
                const shown = try arena.dupe(ast.Param, expected.params);
                for (shown, want.params[@intFromBool(want.on_value)..]) |*p, q| {
                    if (q.type != .err) p.type_name.text = try typeNameIn(arena, types.typeSlice(), q.type, t.src);
                }
                expected.params = shown;
                if (want.ret) |r| if (r != .err) {
                    const bound = if (want.on_value) r else (try types.bindSelf(r, Type.ofNamed(s))).?;
                    expected.ret = try typeNameIn(arena, types.typeSlice(), bound, t.src);
                };
                const k = found orelse {
                    // The interface's signature isn't known until its type is fixed; the
                    // build after that names the function's fix.
                    complete = false;
                    if (!erred(want)) try report(diags, t.src, at.start, "missing-function", try diags.print("`{s}` implements `{s}`, which has a function `{s}`, and `{s}` has none", .{ t_name, spelledIn(t.src, iface.src, iface.name), want.short, t_name }), try diags.print("declare it: `{f} {{ … }}`", .{expected}));
                    continue;
                };
                if (std.mem.indexOfScalar(u32, out.items, k) == null) try out.append(arena, k);
                sigs[k].fixed_by = spelledIn(t.src, iface.src, iface.name);
                const g = sigs[k];
                // A function the compiler writes (`wire.zig`) has the line's condition, which
                // its fields were checked against there.
                if (g.written) try addedNeeds(diags, types.typeSlice(), s, g, spelledIn(g.src, iface.src, iface.name), &needed);
                if (k >= run.end) continue;
                try addedNeeds(diags, types.typeSlice(), s, g, spelledIn(g.src, iface.src, iface.name), &needed);
                if (want.on_value and g.on_value) {
                    expected.value.?.name.text = g.params[0].name;
                    if (want.view == 0) expected.view = expected.value.?.name.text;
                }
                // `Self` is the type as the function's declaration writes it, `Page<T>`.
                if (!want.on_value) want.ret = try types.bindSelf(want.ret, g.owner_type orelse .err);
                // A call through the interface writes no type arguments, so the function has
                // none of its own.
                if (sameShape(g, want) and g.type_params.len == g.owner_type_params) {
                    sigs[k].must_use = g.must_use or want.must_use;
                    sigs[k].reader_read = g.reader_read or want.reader_read;
                    continue;
                }
                if (erred(g) or erred(want)) continue;
                const decl = fn_decls[k - run.start].*;
                const fix = fix: {
                    if (g.twin) {
                        if (want.place == .none) break :fix try diags.print("remove `#also_mut` and replace `.{s}` with `{f}`", .{ g.short, expected });
                        break :fix try diags.print("change `.{s}` so its twin matches `{f}`, or remove `#also_mut` and declare that signature instead", .{ g.short, expected });
                    }
                    if (want.arrow() and g.pair == null and decl.alsoMut() == null) {
                        if (decl.writableHeader()) |h| {
                            const writable = try twins.writableShape(arena, g, h.place.?);
                            if (sameShape(writable, want)) break :fix try diags.print("put `#also_mut` above `.{s}`, or replace it with `{f}`", .{ g.short, expected });
                        }
                    }
                    break :fix try diags.print("declare it `{f}`", .{expected});
                };
                try report(diags, g.src, g.name_start, "mismatched-function", try diags.print("`{s}` is declared `{f}`, and `{s}`, which `{s}` implements at {s}:{d}, gives `{f}`", .{ spelledIn(t.src, g.src, g.name), ast.FnHeader.of(decl), spelledIn(t.src, iface.src, iface.name), t_name, t.src.name, t.src.lineCol(at.start).line, ast.FnHeader.of(x.decl) }), fix);
            };
            if (complete) try lineExact(diags, types, s, .{ .iface = ii }, needed.items, null);
        }
        try checkCloneLine(arena, diags, types, s, sigs, run, &out);
        // `==`, `<` and `hash` are the functions of `std::Equality`, `std::Order` and
        // `std::Hash`, which `==`, `<` and a `Map` call: a type that writes one names its
        // interface. One that names `std::Order` writes `<`; the compiler writes `==` and
        // `hash` for one that doesn't, unless it writes its own `==`, whose `hash` it then
        // can't know.
        for ([_]StdIface{ .eq, .ord, .hash, .format }) |si| {
            const short = si.function();
            const found: ?u32 = if (si.operator()) |op|
                operators.comparison(operator_index, types, op, Type.ofNamed(s))
            else for (sigs[run.start..run.end], run.start..) |g, k| {
                if (g.owner == s and std.mem.eql(u8, g.short, short)) break @intCast(k);
            } else null;
            const header = try stdFnHeader(diags, types.typeSlice(), s, si);
            if (!t.std_ifaces.contains(si)) {
                const k = found orelse continue;
                const g = sigs[k];
                // An interface of the module may name a function so, but every type has a
                // `format`: one it writes is the one `${…}` calls only if it names `std::Format`.
                if (g.fixed_by != null and si != .format) continue;
                if (si.operator() != null) {
                    try report(diags, g.src, g.name_start, "unnamed-interface", try diags.print("`{s}` declares `{s}`, but doesn't name `{s}`", .{ t_name, short, si.name() }), try diags.print("name it: `{s}`{s}; or use a named function", .{ try implementsLine(diags, types.typeSlice(), s, si.name()), try stdImport(diags, types, t.src) }));
                    continue;
                }
                try report(diags, g.src, g.name_start, "unnamed-interface", try diags.print("`{s}` is the function of `{s}`, which {s} call{s}, and `{s}` doesn't name `{s}`", .{ short, si.name(), si.grants(), if (si == .hash) "s" else "", t_name, si.name() }), try diags.print("name it: `{s}`; or rename the function", .{try implementsLine(diags, types.typeSlice(), s, si.name())}));
                continue;
            }
            const at = t.std_at.get(si);
            // A key is found by its hash, then by `==`: equal values must hash alike, and a
            // `hash` the compiler writes reads the fields its `==` compares.
            if (si == .hash and !t.std_ifaces.contains(.eq)) {
                const line = try implementsLine(diags, types.typeSlice(), s, "std::Equality");
                // An `==` it writes already, unnamed, decides `==` once the line names it.
                const writes_eq = operators.comparison(operator_index, types, .eq, Type.ofNamed(s)) != null;
                const fix = if (found != null and writes_eq)
                    try diags.print("add `std::Equality` to `{s}`'s line: `{s}`, which names the `==` it writes", .{ t_name, line })
                else if (found != null)
                    try diags.print("add `std::Equality` to `{s}`'s line: `{s}`, and write `{s} {{ … }}`, which compares the fields its `hash` reads; or remove `{s}.hash` too, and the compiler writes both from the fields", .{ t_name, line, try stdFnHeader(diags, types.typeSlice(), s, .eq), t_name })
                else if (writes_eq)
                    try diags.print("add `std::Equality` to `{s}`'s line: `{s}`, which names the `==` it writes, and write `{s} {{ … }}`, {s}", .{ t_name, line, header, try hashHow(diags, types.typeSlice(), s) })
                else
                    try diags.print("add `std::Equality` to `{s}`'s line: `{s}`; the compiler then writes its `==` from the fields its `hash` reads", .{ t_name, line });
                try report(diags, t.src, at, "missing-interface", try diags.print("`{s}` implements `std::Hash` and not `std::Equality`: a map finds a key by its hash, then by `==`, and needs both", .{t_name}), fix);
            }
            const k = found orelse {
                switch (si) {
                    .eq => try lineExact(diags, types, s, .{ .std = .eq }, try fieldNeeds(diags, types, s, .eq), "=="),
                    .format => try report(diags, t.src, at, "missing-function", try diags.print("`{s}` names `std::Format`, which a type names only to write its own `format`, and `{s}` has none", .{ t_name, t_name }), try diags.print("declare it: `{s} {{ … }}`, which appends the bytes to `out`; or remove `std::Format` from `{s}`'s line, and the compiler writes `{s}` as a literal", .{ header, t_name, t_name })),
                    .hash => if (types.typeAt(s).own_eq)
                        try report(diags, t.src, at, "missing-function", try diags.print("`{s}` writes its own `==`, so the compiler can't write its `hash`, which must be equal for the values its `==` finds equal", .{t_name}), try diags.print("declare it: `{s} {{ … }}`, {s}", .{ header, try hashHow(diags, types.typeSlice(), s) }))
                    else
                        try lineExact(diags, types, s, .{ .std = .hash }, try fieldNeeds(diags, types, s, .hash), "hash"),
                    .ord => try report(diags, t.src, at, "missing-operator", try diags.print("`{s}` implements `std::Order`, but does not declare `<`", .{t_name}), try diags.print("declare it: `{s} {{ … }}`, true when `a` comes before `b`", .{header})),
                    else => unreachable,
                }
                continue;
            };
            if (std.mem.indexOfScalar(u32, out.items, k) == null) try out.append(arena, k);
            sigs[k].fixed_by = si.name();
            const g = sigs[k];
            switch (si) {
                .eq => types.typeAt(s).own_eq = true,
                .hash => {
                    types.typeAt(s).own_hash = true;
                    // Written beside the compiler's `==`, it could find two equal values unlike.
                    if (t.std_ifaces.contains(.eq) and !types.typeAt(s).own_eq) try report(diags, g.src, g.name_start, "own-hash", try diags.print("`{s}` writes its own `hash`, and the compiler writes its `==` from the fields: the two could disagree, and values `==` finds equal must hash alike", .{t_name}), try diags.print("remove `{s}.hash`: the compiler writes it from the fields its `==` compares; or write `==` too: `{s} {{ … }}`, which compares the fields `hash` reads", .{ t_name, try stdFnHeader(diags, types.typeSlice(), s, .eq) }));
                },
                else => {},
            }
            if (si == .format) {
                try addedConstraint(diags, types.typeSlice(), s, g, si.name());
            } else if (k < run.end) {
                var needed: std.ArrayList(Needed) = .empty;
                try addedNeeds(diags, types.typeSlice(), s, g, si.name(), &needed);
                try lineExact(diags, types, s, .{ .std = si }, needed.items, null);
            }
            if (si.operator() != null or erred(g)) continue;
            // A `Map` and `${…}` call it with no type arguments.
            const ok = g.type_params.len == g.owner_type_params and (if (si == .hash)
                g.on_value and !g.misdeclared and g.params.len == 1 and g.ret == .u64 and g.view == null and !g.params[0].mut and !g.params[0].own
            else if (si == .format)
                g.on_value and !g.misdeclared and g.params.len == 2 and g.ret == null and g.view == null and !g.params[0].mut and !g.params[0].own and
                    g.params[1].mut and g.params[1].type == .string
            else
                unreachable);
            if (ok) continue;
            const wanted = if (si == .hash) "fn (a: Self).hash() u64" else "fn (x: Self).format(out: mut String)";
            try report(diags, g.src, g.name_start, "mismatched-function", try diags.print("`{s}` is declared `{f}`, and `{s}`, which `{s}` implements, gives `{s}`", .{ spelledIn(t.src, g.src, g.name), ast.FnHeader.of(fn_decls[k - run.start].*), si.name(), t_name, wanted }), try diags.print("declare it `{s}`", .{header}));
        }
    }
    types.fns_ready = true;
    try types.checkStdLater(.hash);
    try types.checkStdLater(.eq);
    try types.checkStdLater(.any_thread);
    try types.checkStdLater(.clone);
    try types.checkPointerArgs();
    try derivedFields(diags, types, nominal);
    try checkAnyThread(diags, types, nominal);
    return out.items;
}

/// Struct or enum `s` as a value of interface `k`, which extends `std::AnyThread`, may be: an
/// instance whose type parameters the line's condition on `k` gives `std::AnyThread`, through
/// an interface that extends it (`implements Job if T: Job`), have it. `s` itself where the
/// condition gives none.
fn conditionedThreads(types: *Types, s: u32, k: u32) !Type {
    const t = types.typeAt(s).*;
    var args: ?[]Type = null;
    for (t.conditions) |c| if (c.on.eql(.{ .iface = k }) and c.bound == .iface and types.typeAt(c.bound.iface).std_ifaces.contains(.any_thread)) {
        if (args == null) args = try types.arena.dupe(Type, t.args);
        if (args.?[c.parameter] != t.args[c.parameter]) continue;
        var fresh = types.typeAt(t.args[c.parameter].namedIndex().?).*;
        fresh.std_ifaces.insert(.any_thread);
        try types.appendType(fresh);
        args.?[c.parameter] = Type.ofNamed(@intCast(types.typeSlice().len - 1));
    };
    return if (args) |a| types.instance(s, a) else Type.ofNamed(s);
}

/// Reports each struct or enum of a package that names `std::AnyThread` and shouldn't, or
/// can't (design/c-abi.md, A C handle): the word speaks for the type's own raw pointers, so
/// one that holds none needs no word, and every other field, and each type parameter, must
/// have it already, so a wrapper can't answer for another package's handle.
fn checkAnyThread(diags: *diag.List, types: *Types, nominal: Runs) !void {
    for (nominal.start..nominal.end) |k_| {
        const s: u32 = @intCast(k_);
        const t = types.typeAt(s).*;
        if (t.src.in_std or t.iface != null) continue;
        const t_name = ownName(t);
        // An interface that extends `std::AnyThread` asks it of each type that implements
        // it: a value of it may go to another task.
        for (t.implements, t.implements_at) |k, p| if (types.typeAt(k).std_ifaces.contains(.any_thread)) {
            // It may add to the table.
            const held = try conditionedThreads(types, s, k);
            const list = types.typeSlice();
            const b = types.threadBound(held) orelse break;
            // Its own pointer: the word goes on its line, beside what it implements.
            const fix = if (b == .handle and b.handle.holder.base().namedIndex() == held.namedIndex())
                try diags.print("if the C library allows one `{s}` on different threads, one at a time, say so on its line: `{s}`; if it doesn't, `{s}` can't implement `{s}`: keep {f} in one task, and send it work on a `std::Channel`", .{ t_name, try implementsLine(diags, list, s, "std::AnyThread"), t_name, spelledIn(t.src, infoAt(list, k).src, infoAt(list, k).name), diag.an(t_name) })
            else
                try threadFix(diags, types, b, t.src);
            try report(diags, t.src, p.start, "thread-bound", try diags.print("`{s}` implements `{s}`, which extends `std::AnyThread`, so a value of it may go to another task, and {s}", .{ t_name, spelledIn(t.src, infoAt(list, k).src, infoAt(list, k).name), try threadWhy(diags, types, held, b, t.src) }), fix);
            break;
        };
        if (!t.std_ifaces.contains(.any_thread)) continue;
        const list = types.typeSlice();
        const at = t.std_at.get(.any_thread);
        if (handlePointer(list, t) == null and cOwner(list, t) == null) {
            try report(diags, t.src, at, "any-thread-unneeded", try diags.print("`std::AnyThread` speaks for a type's own raw pointers and `c::` types, and `{s}` holds neither: a type with neither has it already, from its fields", .{t_name}), try diags.print("remove `std::AnyThread` from `{s}`'s line", .{t_name}));
            continue;
        }
        if (t.generic != null) for (t.args) |a| {
            const p = infoAt(list, a.namedIndex().?).*;
            if (p.std_ifaces.contains(.any_thread)) continue;
            try report(diags, t.src, at, "any-thread-field", try diags.print("`{s}` names `std::AnyThread`, which speaks for its own raw pointers and `c::` types only, and its `{s}` could be a type tied to its thread", .{ t_name, p.name }), try diags.print("constrain it where it is declared, `{s}: std::AnyThread`", .{p.name}));
        };
        const lists = if (t.variants) |vs| vs else &[_]TypeInfo.Variant{};
        var k: usize = 0;
        while (true) : (k += 1) {
            const fields = if (t.variants != null) (if (k < lists.len) lists[k].fields else break) else (if (k == 0) t.fields else break);
            for (fields) |f| {
                // The word speaks for its own raw pointers, and for its `c::` types
                // whatever they hold.
                if (holdsPointer(list, f.type) or f.c_written != null) continue;
                const b = types.threadBound(f.type) orelse continue;
                if (b == .param) continue;
                try report(diags, t.src, at, "any-thread-field", try diags.print("`{s}` names `std::AnyThread`, which speaks for its own raw pointers and `c::` types only, and `{s}.{s}` is {f}: {s}", .{ t_name, t_name, f.name, diag.an(try typeNameIn(diags.arena, list, f.type, t.src)), try threadWhy(diags, types, f.type, b, t.src) }), try threadFix(diags, types, b, t.src));
            }
        }
    }
}

fn fieldComparisonLack(diags: *diag.List, types: *const Types, src: *const diag.Source, field: Type, what: []const u8) ![]const u8 {
    if (types.arrayOf(field.base())) |a| return diags.print("whose items are `{s}`s, which have no {s}", .{ try typeNameIn(diags.arena, types.typeSlice(), a.item, src), what });
    return diags.print("which has no {s}", .{what});
}

/// Reports each field that keeps the compiler from writing the `==` or the `hash` of the
/// struct or enum that holds it: one without `==`, or without a hash. A type parameter of
/// the type, alone or in a type argument, as `T` in `Pair<T, u8>`, is taken to have them:
/// an instance has `==` or a hash only when the type arguments its fields need do (see
/// `derivedNeeds`).
fn derivedFields(diags: *diag.List, types: *Types, nominal: Runs) !void {
    for (nominal.start..nominal.end) |k_| {
        const s: u32 = @intCast(k_);
        const t = types.typeAt(s).*;
        if (t.iface != null) continue;
        const derive_eq = t.std_ifaces.contains(.eq) and !t.own_eq;
        const derive_hash = t.std_ifaces.contains(.hash) and !t.own_hash and !t.own_eq;
        if (!derive_eq and !derive_hash) continue;
        const t_name = ownName(t);
        var lists: std.ArrayList(Record) = .empty;
        if (t.variants) |vs| {
            for (0..vs.len) |v| try lists.append(diags.arena, t.variantRecord(@intCast(v)));
        } else try lists.append(diags.arena, t.record());
        for (lists.items) |r| for (r.fields) |f| {
            const r_name = try namedIn(diags.arena, types.typeSlice(), r, t.src);
            if (derive_eq) if (types.unequalBut(f.type, t.args)) |b| {
                const why = try fieldComparisonLack(diags, types, t.src, f.type, "`==`");
                try report(diags, t.src, f.start, "field-equality", try diags.print("`{s}` implements `std::Equality`, whose `==` the compiler writes to compare every field, and `{s}.{s}` is {f}, {s}", .{ t_name, r_name, f.name, diag.an(try typeNameIn(diags.arena, types.typeSlice(), f.type, t.src)), why }), try diags.print("{s}; or write `{s} {{ … }}`, which compares the fields that decide", .{ try equalityFix(diags, types.typeSlice(), b, t.src), try stdFnHeader(diags, types.typeSlice(), s, .eq) }));
                continue;
            };
            if (derive_hash) if (types.unhashedField(f.type, t.args)) |b| {
                // The float is the field, or an optional's item, or inside a type argument.
                var held = f.type;
                while (held.isOptional()) held = held.item();
                const place = if (held == b) "hold it" else try diags.print("hold the `{s}` in `{s}`", .{ try typeNameIn(diags.arena, types.typeSlice(), b, t.src), try typeNameIn(diags.arena, types.typeSlice(), f.type, t.src) });
                const fix = if (b.isFloat())
                    try diags.print("{s} as an integer that counts what it measures; or remove `std::Hash` from `{s}`'s line: a float isn't equal to itself when it is NaN, so it can't be part of a key", .{ place, t_name })
                else
                    try hashFix(diags, types.typeSlice(), b, t.src);
                // An array names its items, which are the cause.
                const why = try fieldComparisonLack(diags, types, t.src, held, "hash");
                try report(diags, t.src, f.start, "field-hash", try diags.print("`{s}` implements `std::Hash`, whose `hash` the compiler writes from every field, and `{s}.{s}` is {f}, {s}", .{ t_name, r_name, f.name, diag.an(try typeNameIn(diags.arena, types.typeSlice(), f.type, t.src)), why }), fix);
            };
        };
    }
}

/// Reports a constraint that `g`, the function that gives generic struct or enum `s` the
/// function of interface `iface` (`std::Format`'s `format`), named as `g`'s file writes it,
/// adds to one of the type's parameters: every type formats, so no condition holds it.
fn addedConstraint(diags: *diag.List, types: []const TypeInfo, s: u32, g: Signature, iface: []const u8) !void {
    const d = infoAt(types, s).*;
    if (d.generic == null or g.type_params.len < d.args.len) return;
    for (d.args, g.type_params[0..d.args.len]) |theirs_t, mine_t| {
        const theirs = infoAt(types, theirs_t.namedIndex().?).*;
        const mine = infoAt(types, mine_t.namedIndex() orelse continue).*;
        var added: ?[]const u8 = null;
        for (std.enums.values(StdIface)) |si| if (mine.std_ifaces.contains(si) and !theirs.std_ifaces.contains(si)) {
            added = si.name();
        };
        for (mine.constraints) |c| if (std.mem.indexOfScalar(u32, theirs.constraints, c) == null) {
            added = spelledIn(g.src, infoAt(types, c).src, infoAt(types, c).name);
        };
        if (mine.is_error and !theirs.is_error) added = "std::Error";
        const name = added orelse continue;
        try report(diags, g.src, g.name_start, "unconditional-interface", try diags.print("`{s}` gives `{s}` the function of `{s}`, and adds the constraint `{s}` to `{s}`: every type implements `{s}`, so no instance can lack it", .{ ownName(g), spelledIn(g.src, d.src, d.name), iface, name, mine.name, iface }), try diags.print("constrain `{s}` by `{s}` where `{s}` declares it, so every instance has it; or remove `{s}` here", .{ theirs.name, name, spelledIn(g.src, d.src, d.name), name }));
        return;
    }
}

/// An interface a type parameter of a generic type must implement, by its place, for the
/// type to implement an interface: what `by` needs, a function of it (`List<T>.serialize`)
/// or a field the compiler's `==` or `hash` reads.
pub const Needed = struct {
    need: Types.Need,
    by: []const u8,
    /// `by` names a field of the type, which the compiler's function reads.
    field: bool = false,
};

/// Adds to `out` each interface that `g`, the function that gives generic struct or enum
/// `s` the function of interface `iface`, constrains one of the type's parameters by
/// beyond the type's own constraints: what the line's condition on `iface` must say.
/// Reports a constraint no condition can say: `std::Error`, `std::AnyThread`, a numeric one.
fn addedNeeds(diags: *diag.List, types: []const TypeInfo, s: u32, g: Signature, iface: []const u8, out: *std.ArrayList(Needed)) !void {
    const d = infoAt(types, s).*;
    if (d.generic == null or g.type_params.len < d.args.len) return;
    const by = try diags.print("`{s}`", .{ownName(g)});
    for (d.args, g.type_params[0..d.args.len], 0..) |theirs_t, mine_t, p| {
        const theirs = infoAt(types, theirs_t.namedIndex().?).*;
        const mine = infoAt(types, mine_t.namedIndex() orelse continue).*;
        var unsaid: ?[]const u8 = null;
        if (mine.is_error and !theirs.is_error) unsaid = "std::Error";
        // Unless an interface that extends it gives it, which a condition names.
        const extended = for (mine.constraints) |c| {
            if (infoAt(types, c).std_ifaces.contains(.any_thread)) break true;
        } else false;
        if (mine.std_ifaces.contains(.any_thread) and !theirs.std_ifaces.contains(.any_thread) and !extended) unsaid = StdIface.any_thread.name();
        for (std.enums.values(Numeric)) |n| if (mine.numeric.contains(n) and !theirs.numeric.contains(n)) {
            unsaid = n.name();
        };
        if (unsaid) |name| {
            try report(diags, g.src, g.name_start, "not-built", try diags.print("`{s}` gives `{s}` the function of `{s}`, and adds the constraint `{s}` to `{s}`, which no condition can say: a condition names interfaces", .{ ownName(g), spelledIn(g.src, d.src, d.name), iface, name, mine.name }), try diags.print("constrain `{s}` by `{s}` where `{s}` declares it, so every instance has it; or remove `{s}` here", .{ theirs.name, name, spelledIn(g.src, d.src, d.name), name }));
            continue;
        }
        if (mine.numeric.count() == 0) for ([_]StdIface{ .eq, .ord, .hash, .clone }) |si| if (mine.std_ifaces.contains(si) and !theirs.std_ifaces.contains(si)) {
            try out.append(diags.arena, .{ .need = .{ .parameter = @intCast(p), .bound = .{ .std = si } }, .by = by });
        };
        for (mine.constraints) |c| {
            const given = for (theirs.constraints) |k| {
                if (infoAt(types, k).iface.?.reaches(k, c)) break true;
            } else false;
            if (!given) try out.append(diags.arena, .{ .need = .{ .parameter = @intCast(p), .bound = .{ .iface = c } }, .by = by });
        }
    }
}

/// What the `==` or the `hash` (`si`) the compiler writes for generic struct or enum `s`
/// needs of its type parameters: what its fields need (see `Types.needsOf`).
fn fieldNeeds(diags: *diag.List, types: *Types, s: u32, si: StdIface) ![]const Needed {
    const t = types.typeAt(s).*;
    if (t.generic == null) return &.{};
    var out: std.ArrayList(Needed) = .empty;
    var lists: std.ArrayList(Record) = .empty;
    if (t.variants) |vs| {
        for (0..vs.len) |v| try lists.append(diags.arena, t.variantRecord(@intCast(v)));
    } else try lists.append(diags.arena, t.record());
    for (lists.items) |r| for (r.fields) |f| {
        var needs: std.ArrayList(Types.Need) = .empty;
        try types.needsOf(diags.arena, f.type, t.args, .{ .std = si }, s, &needs);
        const r_name = try namedIn(diags.arena, types.typeSlice(), r, t.src);
        for (needs.items) |n| {
            const known = for (out.items) |x| {
                if (x.need.parameter == n.parameter and x.need.bound.eql(n.bound)) break true;
            } else false;
            if (!known) try out.append(diags.arena, .{ .need = n, .by = try diags.print("`{s}.{s}`, {f}", .{ r_name, f.name, diag.an(try typeNameIn(diags.arena, types.typeSlice(), f.type, t.src)) }), .field = true });
        }
    };
    return out.items;
}

/// Whether a type that implements `a` implements `b`.
fn implies(types: []const TypeInfo, a: Target, b: Target) bool {
    if (a.eql(b)) return true;
    if (a == .iface and b == .iface) return infoAt(types, a.iface).iface.?.reaches(a.iface, b.iface);
    return false;
}

/// Whether type parameter `p` of a declaration implements `b` for every instance, by its
/// own constraints.
fn givenBy(types: []const TypeInfo, p: Type, b: Target) bool {
    const info = infoAt(types, p.namedIndex().?).*;
    return switch (b) {
        .std => |si| info.std_ifaces.contains(si),
        .iface => |k| for (info.constraints) |c| {
            if (infoAt(types, c).iface.?.reaches(c, k)) break true;
        } else false,
    };
}

/// The name of `x`, as the file `reader` writes it.
fn targetName(types: []const TypeInfo, x: Target, reader: *const diag.Source) []const u8 {
    return switch (x) {
        .std => |si| si.name(),
        .iface => |k| spelledIn(reader, infoAt(types, k).src, infoAt(types, k).name),
    };
}

/// Checks the line's condition on `on`, of generic struct or enum `s`, against `needed`,
/// what the functions that give `s` the interface need of its type parameters: each need
/// is said (`unstated-condition`), and no more (`unneeded-condition`), counting the type's
/// own constraints. So the line says exactly which instances implement it.
pub fn lineExact(diags: *diag.List, types: *Types, s: u32, on: Target, needed: []const Needed, written: ?[]const u8) !void {
    const list = types.typeSlice();
    const t = infoAt(list, s).*;
    if (t.generic == null) return;
    // A condition that had its error says nothing more.
    for (t.condition_errors) |x| if (x.eql(on)) return;
    const src = t.src;
    const t_name = ownName(t);
    const on_name = targetName(list, on, src);
    // Where the line names `on`.
    const on_path: ?ast.Path = switch (on) {
        .iface => |k| for (t.implements, t.implements_at) |x, p| {
            if (x == k) break p;
        } else null,
        .std => |si| .{ .start = t.std_at.get(si), .text = si.name(), .segments = 2 },
    };
    const at = if (on_path) |p| p.start else t.name_start;
    // The parts of the line's condition on `on`, in order.
    var parts: std.ArrayList(*const ast.Condition) = .empty;
    for (t.conditions) |c| if (c.on.eql(on) and std.mem.indexOfScalar(*const ast.Condition, parts.items, c.part) == null) try parts.append(diags.arena, c.part);
    // What isn't said.
    var missing: std.ArrayList(Needed) = .empty;
    for (needed) |n| {
        if (givenBy(list, t.args[n.need.parameter], n.need.bound)) continue;
        const said = for (t.conditions) |c| {
            if (c.on.eql(on) and c.parameter == n.need.parameter and implies(list, c.bound, n.need.bound)) break true;
        } else false;
        if (said) continue;
        const twice = for (missing.items) |m| {
            if (m.need.parameter == n.need.parameter and implies(list, m.need.bound, n.need.bound)) break true;
        } else false;
        if (!twice) try missing.append(diags.arena, n);
    }
    if (missing.items.len > 0) {
        // The condition as it should read, and the edit that writes it.
        var whole: std.ArrayList(u8) = .empty;
        var edit: std.ArrayList(diag.Piece) = .empty;
        var params: std.ArrayList(u32) = .empty;
        for (t.conditions) |c| if (c.on.eql(on) and std.mem.indexOfScalar(u32, params.items, c.parameter) == null) try params.append(diags.arena, c.parameter);
        for (missing.items) |m| if (std.mem.indexOfScalar(u32, params.items, m.need.parameter) == null) try params.append(diags.arena, m.need.parameter);
        var exact = on_path != null and on_path.?.start + on_path.?.text.len <= src.text.len and std.mem.eql(u8, src.text[on_path.?.start..][0..on_path.?.text.len], on_path.?.text);
        for (params.items, 0..) |p, n| {
            try whole.print(diags.arena, "{s}{s}:", .{ if (n == 0) "if " else " && ", infoAt(list, t.args[p].namedIndex().?).name });
            var first = true;
            var added: std.ArrayList(u8) = .empty;
            for (t.conditions) |c| if (c.on.eql(on) and c.parameter == p) {
                try whole.print(diags.arena, "{s} {s}", .{ if (first) "" else " &", targetName(list, c.bound, src) });
                first = false;
            };
            const had = !first;
            for (missing.items) |m| if (m.need.parameter == p) {
                try whole.print(diags.arena, "{s} {s}", .{ if (first) "" else " &", targetName(list, m.need.bound, src) });
                try added.print(diags.arena, "{s} {s}", .{ if (first) "" else " &", targetName(list, m.need.bound, src) });
                first = false;
            };
            if (added.items.len == 0) continue;
            // Into the part for `p`, or after the last part, or after the interface.
            const part: ?*const ast.Condition = if (had) for (parts.items) |x| {
                if (std.mem.eql(u8, x.param.name.text, infoAt(list, t.args[p].namedIndex().?).name)) break x;
            } else null else null;
            if (had and part == null) exact = false;
            const end, const text = if (part) |x|
                .{ x.end, added.items }
            else if (parts.items.len > 0 or edit.items.len > 0)
                .{ if (parts.items.len > 0) parts.items[parts.items.len - 1].end else edit.items[0].start, try diags.print(" && {s}:{s}", .{ infoAt(list, t.args[p].namedIndex().?).name, added.items }) }
            else if (on_path) |q|
                .{ @as(u32, @intCast(q.start + q.text.len)), try diags.print(" if {s}:{s}", .{ infoAt(list, t.args[p].namedIndex().?).name, added.items }) }
            else blk: {
                exact = false;
                break :blk .{ 0, "" };
            };
            // Two pieces at one place are one.
            const same = for (edit.items) |*e| {
                if (e.start == end) break e;
            } else null;
            if (same) |e| e.text = try diags.print("{s}{s}", .{ e.text, text }) else try edit.append(diags.arena, .{ .start = end, .end = end, .text = text });
        }
        const m = missing.items[0];
        const p_name = infoAt(list, t.args[m.need.parameter].namedIndex().?).name;
        const says = if (parts.items.len == 0) "for every instance" else try diags.print("if `{s}`", .{try saidText(diags, list, s, on)});
        const who = if (m.field)
            try diags.print("the `{s}` the compiler writes for it {s} {s}, which needs `{s}: {s}`", .{ written orelse "==", if (on.eql(.{ .std = .hash })) "hashes" else if (written != null and std.mem.eql(u8, written.?, "deserialize")) "reads" else if (on == .iface) "writes" else "compares", m.by, p_name, targetName(list, m.need.bound, src) })
        else
            try diags.print("{s}, a function of it, needs `{s}: {s}`", .{ m.by, p_name, targetName(list, m.need.bound, src) });
        const message = try diags.print("`{s}`'s line says it implements `{s}` {s}, and {s}: the line says each need of its functions, so a reader sees which instances implement it", .{ t_name, on_name, says, who });
        const fix = try diags.print("write `{s} {s}` on `{s}`'s line", .{ on_name, whole.items, t_name });
        if (exact and edit.items.len > 0)
            try diags.addEdit(src, at, "unstated-condition", message, fix, (try reflowed(diags, src, at, edit.items)) orelse edit.items)
        else
            try report(diags, src, at, "unstated-condition", message, fix);
    }
    // What is said and not needed.
    for (t.conditions) |c| if (c.on.eql(on)) {
        const p_name = infoAt(list, t.args[c.parameter].namedIndex().?).name;
        const b_name = targetName(list, c.bound, src);
        const message = if (givenBy(list, t.args[c.parameter], c.bound))
            try diags.print("`{s}` constrains `{s}` by `{s}` where it declares it, so every instance meets `{s}: {s}`: the condition says nothing", .{ t_name, p_name, b_name, p_name, b_name })
        else blk: {
            const used = for (needed) |n| {
                if (n.need.parameter == c.parameter and implies(list, n.need.bound, c.bound)) break true;
            } else false;
            if (used) continue;
            const none = if (written) |w|
                try diags.print("the `{s}` the compiler writes for `{s}` reads no field that needs `{s}: {s}`", .{ w, t_name, p_name, b_name })
            else
                try diags.print("no function that gives `{s}` `{s}` needs `{s}: {s}`", .{ t_name, on_name, p_name, b_name });
            break :blk try diags.print("{s}, so the instances whose `{s}` lacks it implement `{s}` too: the line says they don't", .{ none, p_name, on_name });
        };
        if (removal(src, t, c)) |piece| {
            const cut = std.mem.trim(u8, src.text[piece.start..piece.end], " ");
            try diags.addEdit(src, c.at, "unneeded-condition", message, try diags.print("remove `{s}` from `{s}`'s line", .{ cut, t_name }), try diags.arena.dupe(diag.Piece, &.{piece}));
        } else try report(diags, src, c.at, "unneeded-condition", message, try diags.print("remove `{s}` from the condition after `{s}`", .{ b_name, on_name }));
    };
}

/// `edit`, pieces on the one-line head of a type's declaration at `at`, with the pieces that
/// lay the head out as the formatter does once the edited line passes the width: one
/// interface a line after `implements`, each with a `,`, and `{` on a line of its own. The
/// written text stays where it is, so an error in it keeps its place. Null where the edited
/// line fits, or the head isn't one line.
fn reflowed(diags: *diag.List, src: *const diag.Source, at: u32, edit: []const diag.Piece) !?[]const diag.Piece {
    const text = src.text;
    const start: u32 = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |n| @intCast(n + 1) else 0;
    const end: u32 = @intCast(std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len);
    const line = text[start..end];
    if (!std.mem.endsWith(u8, line, " {") or std.mem.endsWith(u8, line, ", {")) return null;
    var grows: usize = 0;
    for (edit) |p| {
        if (p.start < start or p.end > end or p.start != p.end) return null;
        grows += p.text.len;
    }
    if (line.len + grows <= @import("../format.zig").width) return null;
    const kw = start + (std.mem.indexOf(u8, line, " implements ") orelse return null) + " implements".len;
    var out: std.ArrayList(diag.Piece) = .empty;
    try out.append(diags.arena, .{ .start = @intCast(kw), .end = @intCast(kw + 1), .text = "\n    " });
    // A line for each interface: at each `,` outside `<…>`.
    var depth: u32 = 0;
    for (kw + 1..end - 2) |k| switch (text[k]) {
        '<' => depth += 1,
        '>' => depth -|= 1,
        ',' => if (depth == 0 and text[k + 1] == ' ') try out.append(diags.arena, .{ .start = @intCast(k + 1), .end = @intCast(k + 2), .text = "\n    " }),
        else => {},
    };
    try out.append(diags.arena, .{ .start = end - 2, .end = end - 1, .text = ",\n" });
    // A condition written where a line breaks goes before the break.
    for (edit) |p| {
        const same = for (out.items) |*q| {
            if (q.start == p.start) break q;
        } else null;
        if (same) |q| q.text = try diags.print("{s}{s}", .{ p.text, q.text }) else try out.append(diags.arena, p);
    }
    return out.items;
}

/// The condition the `==` or `hash` (`si`) the compiler would write for struct or enum `s`
/// needs, ` if A: std::Hash && B: std::Hash`, for a fix that adds `si` to its line; nothing
/// where it needs none, or `s` writes its own.
fn neededIf(diags: *diag.List, types: []const TypeInfo, s: u32, si: StdIface) ![]const u8 {
    const t = infoAt(types, s).*;
    if (t.generic == null or (si != .eq and si != .hash) or (si == .eq and t.own_eq) or (si == .hash and t.own_hash)) return "";
    var needs: std.ArrayList(Types.Need) = .empty;
    if (t.variants) |vs| {
        for (vs) |v| for (v.fields) |f| try @import("types.zig").needsIn(types, diags.arena, f.type, t.args, .{ .std = si }, s, &needs);
    } else for (t.fields) |f| try @import("types.zig").needsIn(types, diags.arena, f.type, t.args, .{ .std = si }, s, &needs);
    var out: std.ArrayList(u8) = .empty;
    for (t.args, 0..) |a, p| {
        var first = true;
        for (needs.items) |n| if (n.parameter == p and !givenBy(types, a, n.bound)) {
            try out.print(diags.arena, "{s} {s}", .{ if (first) (try diags.print("{s}{s}:", .{ if (out.items.len == 0) " if " else " && ", infoAt(types, a.namedIndex().?).name })) else " &", targetName(types, n.bound, t.src) });
            first = false;
        };
    }
    return out.items;
}

/// The condition on `on` of struct or enum `s`'s line after `if`, ` if T: A`, or nothing.
fn saidIf(diags: *diag.List, types: []const TypeInfo, s: u32, on: Target) ![]const u8 {
    const said = try saidText(diags, types, s, on);
    if (said.len == 0) return "";
    return diags.print(" if {s}", .{said});
}

/// The condition on `on` of struct or enum `s`'s line as it reads, without `if`: `T: A && U: B`.
fn saidText(diags: *diag.List, types: []const TypeInfo, s: u32, on: Target) ![]const u8 {
    const t = infoAt(types, s).*;
    var out: std.ArrayList(u8) = .empty;
    var last: ?u32 = null;
    for (t.conditions) |c| if (c.on.eql(on)) {
        if (last != c.parameter) {
            try out.print(diags.arena, "{s}{s}:", .{ if (last == null) "" else " && ", infoAt(types, t.args[c.parameter].namedIndex().?).name });
        } else try out.appendSlice(diags.arena, " &");
        try out.print(diags.arena, " {s}", .{targetName(types, c.bound, t.src)});
        last = c.parameter;
    };
    return out.items;
}

/// `T: serde::Serialize`, the condition on `on` of built-in type `l`'s line, as `saidText`.
fn lineSaid(diags: *diag.List, types: []const TypeInfo, l: *const BuiltinLine, on: Target) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (l.conditions) |c| if (c.on.eql(on)) {
        try out.print(diags.arena, "{s} {s}", .{ if (out.items.len == 0) try diags.print("{s}:", .{infoAt(types, l.param.?.namedIndex().?).name}) else " &", targetName(types, c.bound, l.src) });
    };
    return out.items;
}

/// The edit that removes condition `c` from the line of `t`: its interface, the part it is
/// in when that names no other, or the whole condition when it has no other part. Null
/// where the line isn't written as the parts say.
fn removal(src: *const diag.Source, t: TypeInfo, c: Condition) ?diag.Piece {
    const part = c.part.*;
    const bounds = part.param.constraints;
    const k = for (bounds, 0..) |b, n| {
        if (b.start == c.at) break n;
    } else return null;
    for (bounds) |b| if (b.start + b.text.len > src.text.len or !std.mem.eql(u8, src.text[b.start..][0..b.text.len], b.text)) return null;
    if (bounds.len > 1) {
        if (k > 0) return .{ .start = @intCast(bounds[k - 1].start + bounds[k - 1].text.len), .end = @intCast(bounds[k].start + bounds[k].text.len), .text = "" };
        return .{ .start = bounds[0].start, .end = bounds[1].start, .text = "" };
    }
    // The other parts on the same interface.
    var first: ?*const ast.Condition = null;
    var next: ?*const ast.Condition = null;
    var seen = false;
    for (t.conditions) |x| if (x.part.on == part.on and x.part != c.part) {
        if (x.part.start < part.start) {
            if (first == null) first = x.part;
        } else if (!seen) {
            next = x.part;
            seen = true;
        }
    } else if (x.part == c.part) {};
    if (first == null and next != null) return .{ .start = part.param.name.start, .end = next.?.param.name.start, .text = "" };
    return .{ .start = part.after, .end = part.end, .text = "" };
}

/// Whether `g`, attached to a type, has the shape of `want`, a function of an interface
/// it implements: declared on a value or on the type itself, as `want` is, with its modes,
/// and the same other parameters, result (including whether it is writable), and view.
fn sameShape(g: Signature, want: Signature) bool {
    if (g.on_value != want.on_value or g.misdeclared or g.params.len != want.params.len) return false;
    if (g.iterator != want.iterator or g.place != want.place) return false;
    for (g.params, want.params, 0..) |a, b, k| {
        if (a.mut != b.mut or a.own != b.own) return false;
        // The value one is declared on is its own type's.
        if ((k > 0 or !g.on_value) and a.type != b.type) return false;
    }
    if ((g.ret == null) != (want.ret == null)) return false;
    if (g.ret) |x| if (x != want.ret.?) return false;
    return g.view == want.view;
}

/// Whether a type of `g`'s parameters or result had an error: that error is the mistake, and a
/// comparison with `g` would name a fix with a type that doesn't exist.
fn erred(g: Signature) bool {
    if (g.ret == .err) return true;
    for (g.params) |p| if (p.type == .err) return true;
    return false;
}

/// Makes the type parameters `params` of a declaration in `src`, after the rules for their
/// names: each is named as a type is, and none is named as another of `outer`, of the
/// list, or as a struct or an enum of the module.
pub fn typeParams(arena: Allocator, diags: *diag.List, types: *Types, type_by_name: *const @import("tables.zig").Names, file: *const FileScope, params: []const ast.TypeParam, outer: []const Scoped) ![]const Scoped {
    const src = file.src;
    const out = try arena.alloc(Scoped, params.len);
    for (params, out, 0..) |p, *o, k| {
        const name = p.name;
        try checkTypeName(diags, src, name, "type parameter");
        const twice = for (params[0..k]) |q| {
            if (std.mem.eql(u8, q.name.text, name.text)) break true;
        } else for (outer) |q| {
            if (std.mem.eql(u8, q.name, name.text)) break true;
        } else false;
        if (twice) {
            try report(diags, src, name.start, "duplicate-type-parameter", try diags.print("`{s}` is already a type parameter here", .{name.text}), "give each type parameter its own name");
        } else if (!src.in_std and (isBuiltinName(name.text) or @import("written_types.zig").isPointerName(name.text))) {
            try builtinName(diags, src, name, "type parameter");
        } else if (typeIndex(type_by_name, file, name.text)) |i| {
            const t = types.typeAt(i).*;
            try report(diags, src, name.start, "shadowing", try diags.print("`{s}` is the name of {s}, at {s}:{d}", .{ name.text, t.kind(), t.src.name, t.line }), "choose another name for the type parameter: a name means one thing throughout a module");
        }
        o.* = .{ .name = name.text, .type = Type.ofNamed(@intCast(types.typeSlice().len)) };
        try types.appendType(.{
            .name = name.text,
            .src = src,
            .name_start = name.start,
            .line = src.lineCol(name.start).line,
            .in_test_file = isTestFile(src),
            .fields = &.{},
            .param = true,
            .open = true,
        });
    }
    return out;
}

/// The fields of struct `i`, or of one of its variants when it is an enum, named `owner`
/// in a message, after the rules for each field's name.
pub fn resolveFields(arena: Allocator, resolver: *Resolver, s: TypeInfo, owner: []const u8, decl: []const ast.Field, i: u32, params: []const ast.TypeParam) ![]TypeInfo.Field {
    const diags = resolver.diags;
    const fields = try arena.alloc(TypeInfo.Field, decl.len);
    for (decl, fields, 0..) |*f, *out, k| {
        try checkFieldName(diags, s.src, f.name);
        for (decl[0..k]) |prev| {
            if (std.mem.eql(u8, prev.name.text, f.name.text)) {
                try report(diags, s.src, f.name.start, "duplicate-field", try diags.print("`{s}` already has a field `{s}`, on line {d}", .{ owner, f.name.text, s.src.lineCol(prev.name.start).line }), "rename one of them, or remove one");
                break;
            }
        }
        // A variant's field is as visible as its enum.
        const variant = s.variants != null;
        const c_name = std.mem.startsWith(u8, f.type_name.text, "c::");
        // An `export struct`'s `c::` field is `c-in-export`'s where the header defines it.
        resolver.exposer = if (!s.public or !(variant or f.public) or (s.exported and c_name))
            null
        else if (variant)
            .{ .name = ownName(s), .part = try diags.print("the field `{s}` of `{s}`", .{ f.name.text, owner }) }
        else
            .{ .name = try diags.print("{s}.{s}", .{ owner, f.name.text }), .part = "its type" };
        defer resolver.exposer = null;
        var field_type = try resolver.resolve(s.src, s.in_test_file, f.type_name, i, .field);
        if (f.optional_indirect) |at| try fixOptionalIndirect(resolver, s, f, at, field_type, params);
        if (field_type.base().isUnion()) {
            try resolver.result_fields.append(arena, .{ .owner = i, .field = f, .result = field_type });
            field_type = .err;
        }
        try resolver.types.bindTypeSpelling(s.src, f.type_name, f.name.start);
        out.* = .{ .name = f.name.text, .start = f.name.start, .type = field_type, .indirect = f.indirect, .public = f.public, .c_name = if (c_name) f.type_name else null, .c_written = if (namesC(f.type_name.text)) f.type_name.text else null };
        if (f.default) |e| {
            const d = try arena.create(TypeInfo.FieldDefault);
            d.* = .{ .expr = e, .file = resolver.fileOf(s.src), .scope = resolver.scope };
            out.default = d;
        }
        if (resolver.types.ifaceIn(out.type)) |ii| {
            const iface = spelledIn(s.src, resolver.types.typeAt(ii).src, resolver.types.typeAt(ii).name);
            try report(diags, s.src, f.type_name.start, "interface-place", try diags.print("a field can't hold {f}: an interface value is a borrow of a value that implements `{s}`, which only a parameter holds", .{ diag.an(f.type_name.text), iface }), try diags.print("hold a value of the type that implements it; or make `{s}` generic over it, as in `{s}: W` with `{s}` after the struct's name", .{ owner, f.name.text, try anyOf(diags, iface) }));
            out.type = .err;
        }
        // `indirect` holds a struct or an enum, and a type parameter may be any type.
        if (f.indirect) if (out.type.namedIndex()) |t| if (resolver.types.typeAt(t).param) {
            try report(diags, s.src, f.type_name.start, "indirect-type", try diags.print("`indirect` holds a field's value elsewhere, so that a struct or an enum can hold itself, and the type parameter `{s}` may be any type", .{f.type_name.text}), try diags.print("remove `indirect`: `{s}: {s}`; a generic type that holds itself marks the field of its own type, as in `next: indirect {s}<{s}>`", .{ f.name.text, f.type_name.text, ownName(s), try typeArgsText(arena, resolver.types.typeSlice(), s.args, s.src) }));
            out.indirect = false;
        };
        // A typedef of a number or of a pointer, which the heap holds as no other value
        // (provisional): a struct of the package's holds it there. A written `?` the parser
        // reported (`optionalIndirect`).
        if (f.indirect and out.type != .err and out.type.namedIndex() == null and out.c_written != null and f.type_name.text[0] != '?') {
            try report(diags, s.src, f.type_name.start, "not-built", try diags.print("`indirect {s}` is not built yet: `{s}` is {s} here, and `indirect` holds a struct or an enum", .{ f.type_name.text, f.type_name.text, if (out.type.isNumber()) try diags.print("`{s}`", .{@tagName(out.type)}) else if (resolver.types.pointee(out.type.base()) != null) "a C pointer" else try diags.print("`{s}`", .{try typeNameIn(arena, resolver.types.typeSlice(), out.type, s.src)}) }), try diags.print("hold it in a struct of the package's, `struct Held {{ value: {s} }}`, and write `{s}: indirect Held`", .{ f.type_name.text, f.name.text }));
            out.indirect = false;
        }
    }
    return fields;
}

fn fixOptionalIndirect(resolver: *Resolver, owner: TypeInfo, field: *const ast.Field, at: u32, t: Type, params: []const ast.TypeParam) !void {
    const diags = resolver.diags;
    const src = owner.src;
    const lc = src.lineCol(at);
    const d = for (diags.items.items) |*d| {
        if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.file, src.name) and std.mem.eql(u8, d.name, "not-built")) break d;
    } else return;
    if (owner.exported) {
        d.fix = @import("exports.zig").finiteLayoutFix;
        return;
    }
    if (t == .err or !t.isOptional()) return;
    const ts = resolver.types;
    const types = ts.typeSlice();
    const base = t.base();
    const info = if (base.namedIndex()) |i| infoAt(types, i) else null;
    if (info) |target| {
        if (target.array) |len| {
            const item = try typeNameIn(diags.arena, types, target.args[0], src);
            d.fix = if (len > 0 and t.depth() == 1)
                try diags.print("hold the items elsewhere with `{s}: List<{s}>`; a list has no fixed length, and an empty list stands for `null`", .{ field.name.text, item })
            else
                try diags.print("use an enum with a variant for each absent state and a present variant holding a `List<{s}>`; the tag distinguishes absence from an empty list", .{item});
            return;
        }
        if (target.canHoldIndirect()) {
            if (t.depth() > 1) {
                d.fix = "use an enum with a variant for each absent state, and an `indirect` field for the value";
                return;
            }
            var args: std.ArrayList(u8) = .empty;
            var head: std.ArrayList(u8) = .empty;
            for (owner.args, params) |p, written| {
                if (!ts.mentions(base, p)) continue;
                const sep = if (args.items.len == 0) "<" else ", ";
                try args.print(diags.arena, "{s}{s}", .{ sep, written.name.text });
                try head.print(diags.arena, "{s}{s}", .{ sep, written.name.text });
                for (written.constraints, 0..) |c, k| try head.print(diags.arena, "{s}{s}", .{ if (k == 0) ": " else " & ", c.text });
            }
            if (args.items.len > 0) {
                try args.append(diags.arena, '>');
                try head.append(diags.arena, '>');
            }
            const visibility = if (owner.public and (owner.variants != null or field.public)) "pub " else "";
            const item = if (std.mem.startsWith(u8, field.type_name.text, "?c::")) field.type_name.text[1..] else try typeNameIn(diags.arena, types, base, src);
            d.fix = try diags.print("give the absence a variant of an enum, held in place, as in `{s}: Tail{s}` with `{s}enum Tail{s} {{ End, More {{ {s}: indirect {s} }} }}`", .{ field.name.text, args.items, visibility, head.items, field.name.text, item });
            return;
        }
    }
    // These types cannot hold the containing record in place. Removing the mark
    // keeps the payload and its optional states; check its uses before offering an edit.
    if (base.isNumber() or base == .bool or base == .string or ts.pointee(base) != null or (info != null and info.?.func != null)) {
        d.fix = try diags.print("hold the optional directly: `{s}: {s}`", .{ field.name.text, field.type_name.text });
        if (at < field.type_name.start and std.mem.startsWith(u8, src.text[at..], "indirect")) {
            const end: u32 = at + @as(u32, "indirect".len);
            const space = src.text[end..field.type_name.start];
            const trim = space.len - std.mem.trimStart(u8, space, " \t").len;
            d.edit = try diags.arena.dupe(diag.Piece, &.{.{ .start = at, .end = end + @as(u32, @intCast(trim)), .text = "" }});
            d.verify_edit = .compile;
        }
    } else {
        d.fix = "use a field type with a finite layout; `indirect` can only hold a record with a layout";
    }
}

/// The field is already rejected. Pick storage advice once even forward references
/// and their instances have fields, so the proposed type cannot lead back to the owner.
pub const ResultField = struct {
    owner: u32,
    field: *const ast.Field,
    result: Type,

    pub fn diagnose(r: ResultField, ts: *const Types, diags: *diag.List) !void {
        const types = ts.typeSlice();
        const owner = infoAt(types, r.owner);
        const src = owner.src;
        const success = r.result.base().unionValue();
        const failure = r.result.base().unionError();
        const value = if (r.canHold(ts, success)) try typeNameIn(diags.arena, types, success, src) else null;
        const err = if (r.canHold(ts, failure)) try typeNameIn(diags.arena, types, failure, src) else null;
        const fix = if (value) |v|
            if (err) |e| try diags.print("hold {f}, and test the result before storing it; or hold the error, {f}", .{ diag.an(v), diag.an(e) }) else try diags.print("hold {f}, and test the result before storing it", .{diag.an(v)})
        else if (err) |e|
            try diags.print("hold the error, `?{s}`, and test the result before storing it", .{e})
        else if (owner.exported)
            @import("exports.zig").finiteLayoutFix
        else
            "test the result before storing it, and represent the outcomes you need with a finite layout";
        const name = try typeNameIn(diags.arena, types, r.result, src);
        try report(diags, src, r.field.type_name.start, "result-place", try diags.print("a field can't be {f}: a value or an error is only the return type of a function or the type of a local", .{diag.an(name)}), fix);
    }

    fn canHold(r: ResultField, ts: *const Types, t: Type) bool {
        if (t == .void or t == .err or r.field.indirect) return false;
        if (ts.typeAt(r.owner).exported) {
            if (!@import("exports.zig").scalar(t) and !@import("exports.zig").exportStruct(ts, t)) return false;
        }
        if (ts.sliceIn(t) != null or ts.ifaceIn(t) != null or ts.capabilityIn(t) != null) return false;
        // Don't guess which type a parameter in the proposed layout will become.
        for (ts.typeAt(r.owner).args) |p| if (ts.mentions(t, p)) return false;
        const target = t.base().namedIndex() orelse return true;
        var visited: Visited = .{};
        defer visited.deinit();
        return !holdsOwner(ts.typeSlice(), target, r.owner, null, &visited);
    }

    fn holdsOwner(types: []const TypeInfo, i: u32, owner: u32, path: ?*const TypePath, visited: *Visited) bool {
        const info = infoAt(types, i);
        if ((info.generic orelse i) == owner) return true;
        if (visited.met(i, path)) return false;
        const here: TypePath = .{ .index = i, .parent = path };
        if (info.variants) |variants| {
            for (variants) |v| if (fieldsHoldOwner(types, v.fields, owner, &here, visited)) return true;
            return false;
        }
        return fieldsHoldOwner(types, info.fields, owner, &here, visited);
    }

    fn fieldsHoldOwner(types: []const TypeInfo, fields: []const TypeInfo.Field, owner: u32, path: *const TypePath, visited: *Visited) bool {
        for (fields) |f| {
            const next = f.inPlaceIndex() orelse continue;
            if (holdsOwner(types, next, owner, path, visited)) return true;
        }
        return false;
    }
};

/// The interfaces of `std` the compiler builds in, besides `std::Error`. Every type but an
/// interface meets `std::Equality`, and one that writes its own `==` names it; the numbers and
/// `String` meet `std::Order`, and a struct or an enum that names it writes `<`;
/// and the integers, `bool` and `String` meet `std::Hash`, and a struct or an enum that names
/// it writes `hash`, provisionally. Each is a constraint on a type parameter,
/// which grants the operators or `.hash()`. No constraint names plain data: a type
/// parameter always moves (see `namesCopy`), but one under a numeric constraint, which
/// only the built-in numbers meet (`checker/numeric.zig`).
pub const StdIface = enum {
    eq,
    ord,
    hash,
    /// Every type implements it, with the compiler's `format`; a struct or an enum that
    /// writes its own names it. It constrains no type parameter: each has it already.
    format,
    /// What a `spawn` line asks of what it takes: every type has it from its fields, but a
    /// raw pointer, and a struct or an enum of a package that holds one has it by naming it
    /// (design/concurrency.md, Starting a task; `Types.threadBound`). It has no functions.
    any_thread,
    /// A constraint only: the value can be copied, by its fields or a written hook.
    clone,

    pub fn name(s: StdIface) []const u8 {
        return switch (s) {
            .eq => "std::Equality",
            .ord => "std::Order",
            .hash => "std::Hash",
            .format => "std::Format",
            .any_thread => "std::AnyThread",
            .clone => "std::Clone",
        };
    }

    pub fn of(text: []const u8) ?StdIface {
        for (std.enums.values(StdIface)) |s| if (std.mem.eql(u8, text, s.name())) return s;
        return null;
    }

    /// What another language calls it, as Rust's `Ord` and `PartialOrd`, with or without
    /// `std::` before it, or its own name without `std::`.
    pub fn habit(text: []const u8) ?StdIface {
        const bare = if (std.mem.startsWith(u8, text, "std::")) text[5..] else text;
        const names = [_]struct { []const u8, StdIface }{
            .{ "Eq", .eq },            .{ "PartialEq", .eq },    .{ "Equatable", .eq },    .{ "Equality", .eq },
            .{ "Ord", .ord },          .{ "PartialOrd", .ord },  .{ "Comparable", .ord },  .{ "Order", .ord },
            .{ "Hash", .hash },        .{ "Hashable", .hash },   .{ "Format", .format },   .{ "Display", .format },
            .{ "Debug", .format },     .{ "ToString", .format }, .{ "Stringer", .format }, .{ "Show", .format },
            .{ "Formatter", .format },
        };
        for (names) |n| if (std.mem.eql(u8, bare, n[0]) and !std.mem.eql(u8, text, @as(StdIface, n[1]).name())) return n[1];
        return null;
    }

    /// The function a type that implements it writes: `==`, `<` or `hash`.
    pub fn operator(s: StdIface) ?ast.Operator {
        return switch (s) {
            .eq => .eq,
            .ord => .lt,
            else => null,
        };
    }

    pub fn function(s: StdIface) []const u8 {
        return switch (s) {
            .eq, .ord => s.operator().?.symbol(),
            .hash => "hash",
            .format => "format",
            .any_thread => unreachable,
            .clone => "clone",
        };
    }

    /// What a type that meets it is, for a message: "implements `std::Order`".
    pub fn meeting(s: StdIface) []const u8 {
        return switch (s) {
            .eq => "implements `std::Equality`",
            .ord => "implements `std::Order`",
            .hash => "implements `std::Hash`",
            .format => "implements `std::Format`",
            .any_thread => "has `std::AnyThread`",
            .clone => "has `clone`",
        };
    }

    /// What it grants a type parameter, for a message.
    pub fn grants(s: StdIface) []const u8 {
        return switch (s) {
            .eq => "`==` and `!=`",
            .ord => "`<`, `<=`, `>` and `>=`",
            .hash => "`.hash()`",
            .format => "`${…}` and `.format(mut out)`",
            .any_thread => "a place on a `spawn` line",
            .clone => "`.clone()`",
        };
    }
};

/// What a name after `implements`, `extends` or a type parameter's `:` names.
const Constraint = union(enum) {
    /// An interface of the module, by index.
    iface: u32,
    std_error,
    std: StdIface,
    /// It has had its error.
    none,
};

/// The interfaces of `std` near `text` by spelling, as `std::Ordr`, which isn't built, for a
/// fix: the compiler's and those `std` declares that are no capability (see `Nearest`).
/// `types` is the table's.
pub fn nearStdIfaces(arena: Allocator, types: []const TypeInfo, text: []const u8) !?[]const u8 {
    var near: Nearest = .{ .name = lastName(text) };
    for (std.enums.values(StdIface)) |s| near.add(lastName(s.name()), s.name());
    for (std.enums.values(Numeric)) |n| near.add(lastName(n.name()), n.name());
    for (allInfos(types)) |t| if (t.iface != null and t.public and t.src.in_std and std.mem.eql(u8, t.src.module, "std") and Capability.named(t.name) == null) near.add(lastName(t.name), t.name);
    return near.fix(arena);
}

/// Whether `text` names an interface `std` declares for any module to implement and
/// constrain with, as `std::Reader` and `std::Writer`: one that is no capability.
pub fn stdStream(r: *Resolver, file: *const FileScope, text: []const u8) bool {
    if (!std.mem.startsWith(u8, text, "std::") or Capability.named(text) != null) return false;
    const i = typeIndex(r.type_by_name, file, text) orelse return false;
    return r.types.typeAt(i).src.in_std and r.types.typeAt(i).iface != null;
}

/// The fix for a type named where an interface is.
const not_an_interface_fix = "name an interface, declared as in `interface Writer { fn (w: mut Self)->write(text: String) }`; a struct or an enum is never a set of functions to implement";

/// Whether `text`, written where an interface is, names a marker for plain data, which the
/// language has none of: `std::Copy`, or `Copy` where the module declares no type of that
/// name. Whether a type is plain data follows from its fields.
pub fn namesCopy(r: *Resolver, file: *const FileScope, text: []const u8) bool {
    if (std.mem.eql(u8, text, "std::Copy")) return true;
    return std.mem.eql(u8, text, "Copy") and typeIndex(r.type_by_name, file, text) == null;
}

/// Reports `p`, Rust's `Send` or `Sync`, written in `file` after `what`, with or without
/// `std::`, where the module declares no type of that name: true when it is one. What a
/// `spawn` line takes has `std::AnyThread`, and no word says a value may be shared
/// (design/concurrency.md, Starting a task).
pub fn sendSync(r: *Resolver, file: *const FileScope, p: ast.Path, what: []const u8) !bool {
    const bare = if (std.mem.startsWith(u8, p.text, "std::")) p.text["std::".len..] else p.text;
    const send = std.mem.eql(u8, bare, "Send");
    if (!send and !std.mem.eql(u8, bare, "Sync")) return false;
    if (bare.len == p.text.len and typeIndex(r.type_by_name, file, p.text) != null) return false;
    if (send) {
        try report(r.diags, file.src, p.start, "unknown-type", try r.diags.print("there is no `{s}`: what a `spawn` line takes has `std::AnyThread`, which every type has from its fields, but one that holds a raw pointer", .{p.text}), try r.diags.print("write `std::AnyThread` after {s}", .{what}));
    } else {
        try report(r.diags, file.src, p.start, "unknown-type", try r.diags.print("there is no `{s}`: a value borrowed read-only is unchanged, so any task may read it, and what tasks change together goes in a `std::Mutex`", .{p.text}), try r.diags.print("remove `{s}` after {s}", .{ p.text, what }));
    }
    return true;
}

/// Whether `p`, written in `file`, is `std::Cleanup`'s old name, Rust's: `std::Drop`, or `Drop`
/// where the module declares no type of that name.
pub fn namesDrop(r: *Resolver, file: *const FileScope, p: ast.Path) bool {
    if (std.mem.eql(u8, p.text, "std::Drop")) return true;
    return std.mem.eql(u8, p.text, "Drop") and typeIndex(r.type_by_name, file, p.text) == null;
}

/// Reports `p`, `std::Cleanup`'s old name (`namesDrop`), written in `file` after `what`, where
/// only `implements` names `std::Cleanup`: true when it is one.
pub fn oldCleanup(r: *Resolver, file: *const FileScope, p: ast.Path, what: []const u8) !bool {
    if (!namesDrop(r, file, p)) return false;
    try report(r.diags, file.src, p.start, "unknown-type", try r.diags.print("there is no `{s}`: the interface of a type that frees something of its own as a value of it goes out of scope is `std::Cleanup`, which only `implements` names", .{p.text}), try r.diags.print("remove `{s}` after {s}", .{ p.text, what }));
    return true;
}

/// The interface `p`, written in `file`, names, after `what`, as "after `implements`".
/// Reports a name that is no interface, and one of `std` that is not built: those built
/// are `std::Error`, `std::Equality`, `std::Order`, `std::Hash` and `std::Format`, which
/// need `import std`, as anything named `std::` does. `Error`, `std::Copy` and `std::Cleanup`
/// after `implements` are left to the caller.
pub fn interfaceNamed(r: *Resolver, file: *const FileScope, p: ast.Path, what: []const u8) !Constraint {
    const diags = r.diags;
    const src = file.src;
    if (try sendSync(r, file, p, what)) return .none;
    if (try oldCleanup(r, file, p, what)) return .none;
    if (namesCopy(r, file, p.text)) {
        try report(diags, src, p.start, "plain-marker", try diags.print("no interface marks plain data, so `{s}` names none: whether a type is plain data follows from its fields", .{p.text}), try diags.print("remove `{s}` after {s}; where a second value of a type that owns something is needed, `.clone()` gives one", .{ p.text, what }));
        return .none;
    }
    // A type parameter's numeric constraint is read before this (`Resolver.constrain`).
    if (Numeric.of(p.text) != null) {
        try report(diags, src, p.start, "numeric-implements", try diags.print("only the built-in numbers meet `{s}`, which is a numeric constraint, not an interface: declared operators do not grant it", .{p.text}), try diags.print("remove `{s}` after {s}; a function that works on numbers takes a type parameter constrained by it, as `<T: {s}>`", .{ p.text, what, p.text }));
        return .none;
    }
    // `std::simd`'s, read before this where a type parameter names it, as numeric ones are.
    if (@import("vectors.zig").Lanes.of(p.text) != null) {
        try report(diags, src, p.start, "numeric-implements", try diags.print("only the vector types meet `{s}`, a constraint of `std::simd`'s functions, which is no interface: a type of a program has no lanes", .{p.text}), try diags.print("remove `{s}` after {s}", .{ p.text, what }));
        return .none;
    }
    const known: ?Constraint = if (std.mem.eql(u8, p.text, "std::Error")) .std_error else if (StdIface.of(p.text)) |s| .{ .std = s } else null;
    if (known) |k| {
        if (!file.imported(Modules.root)) try file.missingImport(diags, src, p.start, missing_std_message, Modules.root);
        return k;
    }
    // `implements List`, or `std::List`: a built-in container, not a module's own `List`.
    const bare = if (std.mem.startsWith(u8, p.text, "std::")) p.text["std::".len..] else p.text;
    if (isBuiltinName(bare)) {
        const own = if (bare.len == p.text.len) if (typeIndex(r.type_by_name, file, p.text)) |i| !r.types.typeAt(i).src.in_std else false else false;
        if (!own) {
            try report(diags, src, p.start, "not-an-interface", try diags.print("`{s}` is a built-in container, a type, and {s} names an interface", .{ bare, what }), not_an_interface_fix);
            return .none;
        }
    }
    if (StdIface.habit(p.text)) |s| if (std.mem.startsWith(u8, p.text, "std::")) {
        try report(diags, src, p.start, "unknown-interface", try diags.print("there is no interface `{s}`", .{p.text}), try diags.print("write `{s}`", .{s.name()}));
        return .none;
    };
    if (!src.in_std) if (Capability.named(p.text)) |cap| {
        try report(diags, src, p.start, "capability-implements", try diags.print("only `std` declares what extends `{s}`, a capability, of which {s}", .{ p.text, cap.source() }), try diags.print("remove `{s}` after {s}", .{ p.text, what }));
        return .none;
    };
    // `std::Cleanup` is only named in a type's `implements` clause (design/effects.md, Cleanup).
    if (std.mem.eql(u8, p.text, "std::Cleanup")) {
        try report(diags, src, p.start, "not-built", try diags.print("`std::Cleanup` in {s} is not built yet: a type implements it, and nothing else names it", .{what}), "remove `std::Cleanup` there: a value of any type is freed as it goes out of scope already, and its `cleanup` runs then if it has one");
        return .none;
    }
    // `std`'s own modules implement `std::Capability`, as `std::Io` does.
    if (std.mem.startsWith(u8, p.text, "std::") and !(src.in_std and Capability.named(p.text) != null) and !stdStream(r, file, p.text)) {
        try report(diags, src, p.start, "not-built", try diags.print("`{s}` is not built yet", .{p.text}), try nearStdIfaces(diags.arena, r.types.typeSlice(), p.text));
        return .none;
    }
    if (p.segments > 1) {
        // An interface of another module of the package, as `stats::Sink`.
        const name: ast.Name = .{ .text = p.text, .start = p.start };
        if (try moduleType(diags, file, name, .all, r.type_by_name, r.types.typeSlice())) |t| {
            if (t == .err) return .none;
        }
    }
    if (typeIndex(r.type_by_name, file, p.text)) |i| {
        const info = r.types.typeAt(i).*;
        if (info.alias != null and r.aliasesInterface(i)) {
            const name: ast.Name = .{ .text = p.text, .start = p.start };
            r.used[i] = true;
            if (info.in_test_file and !file.is_test_file) try testOnlyType(diags, src, name, info);
            if (!seesType(src, info)) try privateType(diags, r.types.typeSlice(), src, name, info);
            try r.exposes(src, name, i);
            const t = try r.resolveAlias(i, src, name);
            const k = t.namedIndex() orelse return .none;
            const target = r.types.typeAt(k).*;
            if (!src.in_std) if (Capability.named(target.name)) |cap| {
                try report(diags, src, p.start, "capability-implements", try diags.print("`{s}` names `{s}`: only `std` declares what extends it, a capability, of which {s}", .{ p.text, target.name, cap.source() }), try diags.print("remove `{s}` after {s}", .{ p.text, what }));
                return .none;
            };
            if (target.iface.?.errors) return .std_error;
            if (StdIface.of(target.name)) |std_iface| return .{ .std = std_iface };
            return .{ .iface = k };
        }
        if (info.iface != null) {
            r.used[i] = true;
            if (info.in_test_file and !file.is_test_file) try testOnlyType(diags, src, .{ .text = p.text, .start = p.start }, info);
            // Kept after its error, so a use of the type as the interface's says nothing more.
            if (!seesType(src, info)) try privateType(diags, r.types.typeSlice(), src, .{ .text = p.text, .start = p.start }, info);
            return .{ .iface = i };
        }
        try report(diags, src, p.start, "not-an-interface", try diags.print("`{s}` is {s}, at {s}:{d}, and {s} names an interface", .{ p.text, info.kind(), info.src.name, info.line, what }), not_an_interface_fix);
        return .none;
    }
    const import_std = if (file.imported(Modules.root)) "" else ", with `import std` at the top of the file";
    const fix = fix: {
        var near: Nearest = .{ .name = p.text };
        for (0..r.nominal.count()) |i| {
            const t = r.types.typeAt(r.nominal.idAt(i));
            if (t.iface != null) near.add(spelledIn(src, t.src, t.name), spelledIn(src, t.src, t.name));
        }
        if (try near.fix(diags.arena)) |f| break :fix f;
        const s = StdIface.habit(p.text) orelse break :fix try diags.print("declare it, as in `interface {s} {{ fn (x: Self).name() u32 }}`, with the functions a type gives to implement it", .{p.text});
        if (s != .format) break :fix try diags.print("write `{s}`{s}", .{ s.name(), import_std });
        break :fix try diags.print("remove `{s}`: every type has the compiler's `format`, which writes a value as a literal; to write its own, name `std::Format`{s}{s} and declare `format`, as in `fn (x: Point).format(out: mut String)`", .{ p.text, import_std, if (import_std.len > 0) "," else "" });
    };
    try report(diags, src, p.start, "unknown-interface", try diags.print("there is no interface `{s}`", .{p.text}), fix);
    return .none;
}

/// Resolves what each interface extends, and every interface it reaches that way. An
/// interface that extends itself, directly or through others, is reported where the
/// circle closes, and that link is dropped. One named twice after `extends`, or that
/// another named there extends, is reported, as after `implements`.
pub fn resolveExtends(arena: Allocator, r: *Resolver) !void {
    const types = r.types.allTypes()[0..r.nominal.end];
    const start = r.nominal.start;
    // What each interface extends, before a circle drops one, and where each is written.
    const named = try arena.alloc([]const u32, types.len);
    const written = try arena.alloc([]const ast.Path, types.len);
    for (allInfos(types)[start..], start..) |t, i| {
        const it = t.iface orelse continue;
        const file = for (r.files) |*f| {
            if (f.src == t.src) break f;
        } else unreachable;
        var list: std.ArrayList(u32) = .empty;
        var at: std.ArrayList(ast.Path) = .empty;
        r.exposer = if (t.public) .{ .name = ownName(t), .part = "its `extends`" } else null;
        defer r.exposer = null;
        for (it.decl.extends) |p| switch (try interfaceNamed(r, file, p, "`extends`")) {
            .iface => |k| {
                if (typeIndex(r.type_by_name, file, p.text) == k) try r.exposes(file.src, .{ .text = p.text, .start = p.start }, k);
                if (k == i) {
                    try report(r.diags, t.src, p.start, "extends-itself", try r.diags.print("`{s}` extends itself", .{ownName(t)}), try r.diags.print("remove `{s}` after `extends`", .{p.text}));
                } else if (std.mem.indexOfScalar(u32, list.items, k) == null) {
                    try list.append(arena, k);
                    try at.append(arena, p);
                } else {
                    try namedTwice(r.diags, t.src, ownName(t), p, "extends");
                }
            },
            .std_error => try report(r.diags, t.src, p.start, "not-built", "an interface that extends `std::Error` is not built yet: `std::Error` is implemented by error types", "remove it after `extends`; an error type declares `implements std::Error` itself"),
            .std => |s| if (s == .any_thread)
                infoAt(types, i).std_ifaces.insert(.any_thread)
            else if (s == .format)
                try report(r.diags, t.src, p.start, "format-constraint", "every interface has `std::Format`'s `format` already: `${x}` and `x.format(mut out)` work on a value of any interface", try r.diags.print("remove `std::Format` after `extends`{s}", .{if (it.decl.extends.len == 1) try r.diags.print(": `interface {s} {{`", .{ownName(t)}) else ""}))
            else
                try report(r.diags, t.src, p.start, "not-built", try r.diags.print("an interface that extends `{s}` is not built yet: an interface value has only its interface's functions, and no {s}", .{ s.name(), s.grants() }), try r.diags.print("remove it after `extends`; a type parameter takes both, as in `<T: {s} & {s}>`", .{ ownName(t), s.name() })),
            .none => {},
        };
        it.extends = list.items;
        named[i] = list.items;
        written[i] = at.items;
    }
    // A circle, found by walking each interface's links in order.
    const state = try arena.alloc(enum { new, open, done }, types.len);
    @memset(state[0..start], .done);
    @memset(state[start..], .new);
    const Walk = struct {
        r: *Resolver,
        types: []TypeInfo,
        state: @TypeOf(state),
        arena: Allocator,

        pub fn visit(w: @This(), i: u32) error{OutOfMemory}!void {
            w.state[i] = .open;
            const it = infoAt(w.types, i).iface.?;
            var kept: std.ArrayList(u32) = .empty;
            for (it.extends) |k| {
                if (w.state[k] == .open) {
                    const at = for (it.decl.extends) |p| {
                        if (std.mem.eql(u8, p.text, spelledIn(infoAt(w.types, i).src, infoAt(w.types, k).src, infoAt(w.types, k).name))) break p.start;
                    } else infoAt(w.types, i).name_start;
                    try report(w.r.diags, infoAt(w.types, i).src, at, "extends-itself", try w.r.diags.print("`{s}` extends `{s}`, which extends `{s}`, directly or through others, so each would have to give the other's functions first", .{ ownName(infoAt(w.types, i).*), spelledIn(infoAt(w.types, i).src, infoAt(w.types, k).src, infoAt(w.types, k).name), ownName(infoAt(w.types, i).*) }), try w.r.diags.print("remove `{s}` after `extends`, or the link back from `{s}`", .{ spelledIn(infoAt(w.types, i).src, infoAt(w.types, k).src, infoAt(w.types, k).name), spelledIn(infoAt(w.types, i).src, infoAt(w.types, k).src, infoAt(w.types, k).name) }));
                    continue;
                }
                if (w.state[k] == .new) try w.visit(k);
                try kept.append(w.arena, k);
            }
            it.extends = kept.items;
            w.state[i] = .done;
        }
    };
    const walk: Walk = .{ .r = r, .types = types, .state = state, .arena = arena };
    for (allInfos(types)[start..], start..) |t, i| if (t.iface != null and state[i] == .new) try walk.visit(@intCast(i));
    // Every interface each reaches, nearest first.
    for (allInfos(types)[start..]) |t| {
        const it = t.iface orelse continue;
        var all: std.ArrayList(u32) = .empty;
        try all.appendSlice(arena, it.extends);
        var k: usize = 0;
        while (k < all.items.len) : (k += 1) {
            for (infoAt(types, all.items[k]).iface.?.extends) |x| {
                if (std.mem.indexOfScalar(u32, all.items, x) == null) try all.append(arena, x);
            }
        }
        it.ancestors = all.items;
    }
    // An interface that extends `std::AnyThread`, directly or through another, or is it.
    for (allInfos(types)[start..]) |*t| {
        const it = t.iface orelse continue;
        if (it.threads) t.std_ifaces.insert(.any_thread);
        for (it.ancestors) |k| if (infoAt(types, k).std_ifaces.contains(.any_thread) or infoAt(types, k).iface.?.threads) t.std_ifaces.insert(.any_thread);
    }
    // `extends Io, Scheduler`, where `Io` extends `Scheduler`, says `Scheduler` twice.
    for (allInfos(types)[start..], start..) |t, i| {
        if (t.iface == null) continue;
        for (named[i], written[i]) |k, p| {
            const j = extendedBy(types, named[i], k) orelse continue;
            const rest = try namedOnce(arena, types, t.iface.?.decl.extends, named[i], written[i], &.{});
            const outer = spelledIn(t.src, infoAt(types, j).src, infoAt(types, j).name);
            try report(r.diags, t.src, p.start, "extended-interface", try r.diags.print("`{s}` extends `{s}`, so an interface that extends `{s}` extends `{s}` too, and names only `{s}`", .{ outer, p.text, outer, p.text, outer }), try r.diags.print("remove `{s}`: `interface {s} extends {s} {{`", .{ p.text, ownName(t), rest }));
        }
    }
}

/// The interface of `ids` that extends `k`, another of them, if one does: of those, one no
/// other extends, which the fix keeps.
fn extendedBy(types: []const TypeInfo, ids: []const u32, k: u32) ?u32 {
    const by = for (ids) |j| {
        if (j != k and std.mem.indexOfScalar(u32, infoAt(types, j).iface.?.ancestors, k) != null) break j;
    } else return null;
    // `ancestors` has no circle: the link that closes one is dropped.
    return extendedBy(types, ids, by) orelse by;
}

/// The interfaces `all` names after `extends` or `implements`, as written, but for those
/// written twice and those another names already (`extendedBy`): the list once the
/// `extended-interface` and `duplicate-interface` errors are fixed, each with its condition
/// in `parts`. `ids` are the interfaces of the module named, each once, and `at` where each
/// is written.
fn namedOnce(arena: Allocator, types: []const TypeInfo, all: []const ast.Path, ids: []const u32, at: []const ast.Path, parts: []const ast.Condition) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (all, 0..) |q, n| {
        const twice = for (all[0..n]) |e| {
            if (std.mem.eql(u8, e.text, q.text)) break true;
        } else false;
        const extended = for (ids, at) |k, p| {
            if (p.start == q.start) break extendedBy(types, ids, k) != null;
        } else false;
        if (twice or extended) continue;
        // With its condition, `Titled if T: Titled`.
        const cond = try conditionText(arena, all, parts, q.start);
        try out.print(arena, "{s}{s}{s}{s}", .{ if (out.items.len > 0) ", " else "", q.text, if (cond.len > 0) " " else "", cond });
    }
    return out.items;
}

/// The interfaces a declaration of a struct or an enum names after `implements`:
/// `std::Error`, which makes it an error type, the right side of `T!E`; `std::Equality` and
/// `std::Order`, whose function it writes; and those of the module. `std::Copy` names no
/// interface: whether a type is plain data follows from its fields. An interface that another in
/// the list extends is reported: naming that one says it.
pub fn checkImplements(arena: Allocator, r: *Resolver, file: *const FileScope, keyword: []const u8, name: []const u8, params: []const ast.TypeParam, implements: []const ast.Path, parts: []const ast.Condition) !struct { is_error: bool, ifaces: []const u32, at: []const ast.Path, std_ifaces: std.EnumSet(StdIface), std_at: std.EnumArray(StdIface, u32), drops: bool } {
    const diags = r.diags;
    const src = file.src;
    var is_error = false;
    var drops = false;
    var std_ifaces: std.EnumSet(StdIface) = .empty;
    var std_at: std.EnumArray(StdIface, u32) = .initFill(0);
    var ifaces: std.ArrayList(u32) = .empty;
    var at: std.ArrayList(ast.Path) = .empty;
    // What can't be implemented: a marker for plain data, or what `std` doesn't build. The
    // fix of each removes them all.
    // `std::Cleanup` gives the type a drop of its own (see `TypeInfo.drops`); a bare `Cleanup`,
    // where no type has that name, and its old name, `std::Drop`, are read as it.
    const Kind = enum { ok, copy, drop, bare_drop, old_drop, capability, numeric, lanes, std_other, send_sync };
    const kinds = try arena.alloc(Kind, implements.len);
    var kept: std.ArrayList(u8) = .empty;
    var removed: std.ArrayList(u8) = .empty;
    for (implements, kinds) |p, *k| {
        const bare = if (std.mem.startsWith(u8, p.text, "std::")) p.text["std::".len..] else p.text;
        k.* = if ((std.mem.eql(u8, bare, "Send") or std.mem.eql(u8, bare, "Sync")) and (bare.len < p.text.len or typeIndex(r.type_by_name, file, p.text) == null))
            .send_sync
        else if (namesCopy(r, file, p.text))
            .copy
        else if (std.mem.eql(u8, p.text, "std::Cleanup"))
            .drop
        else if (std.mem.eql(u8, p.text, "Cleanup") and typeIndex(r.type_by_name, file, p.text) == null)
            .bare_drop
        else if (namesDrop(r, file, p))
            .old_drop
        else if (!src.in_std and Capability.named(p.text) != null)
            .capability
        else if (Numeric.of(p.text) != null)
            .numeric
        else if (@import("vectors.zig").Lanes.of(p.text) != null)
            .lanes
        else if (std.mem.startsWith(u8, p.text, "std::") and !std.mem.eql(u8, p.text, "std::Error") and StdIface.of(p.text) == null and StdIface.habit(p.text) == null and !(src.in_std and Capability.named(p.text) != null) and !stdStream(r, file, p.text))
            .std_other
        else
            .ok;
        const list = if (k.* == .ok or k.* == .drop or k.* == .bare_drop or k.* == .old_drop) &kept else &removed;
        try list.print(arena, "{s}{s}", .{ if (list.items.len > 0) ", " else "", if (k.* == .old_drop) "std::Cleanup" else p.text });
    }
    const fix = if (kept.items.len > 0)
        try diags.print("remove `{s}`: `{s} {s} implements {s} {{`", .{ removed.items, keyword, name, kept.items })
    else
        try diags.print("remove `implements {s}`: `{s} {s} {{`", .{ removed.items, keyword, name });
    for (implements, kinds) |p, k| switch (k) {
        .send_sync => _ = try sendSync(r, file, p, "`implements`"),
        .copy => try report(diags, src, p.start, "plain-marker", try diags.print("a type doesn't say it is plain data, so `{s}` names no interface: its fields decide, and a value whose fields are all plain data is copied without a word", .{p.text}), try diags.print("{s}; where a second value of a type that owns something is needed, `.clone()` gives one", .{fix})),
        .std_other => try report(diags, src, p.start, "not-built", try diags.print("`{s}` is not built yet", .{p.text}), if (try nearStdIfaces(arena, r.types.typeSlice(), p.text)) |near| try diags.print("{s} otherwise {s}", .{ near, fix }) else fix),
        .numeric => try report(diags, src, p.start, "numeric-implements", try diags.print("only the built-in numbers meet `{s}`: declaring operators on a type does not make it a number", .{p.text}), try diags.print("{s}; and declare the operators it needs, as `fn (a: {s}) + (b: {s}) {s}`", .{ fix, name, name, name })),
        .lanes => try report(diags, src, p.start, "numeric-implements", try diags.print("only the vector types meet `{s}`, a constraint of `std::simd`'s functions: a type of a program has no lanes", .{p.text}), fix),
        .capability => try report(diags, src, p.start, "capability-implements", try diags.print("only `std` implements `{s}`, a capability, of which {s}", .{ p.text, Capability.named(p.text).?.source() }), fix),
        .drop => if (drops) {
            try namedTwice(diags, src, name, p, "implements");
        } else {
            drops = true;
            if (!file.imported(Modules.root)) try file.missingImport(diags, src, p.start, missing_std_message, Modules.root);
        },
        .old_drop => {
            // Read as `std::Cleanup`, so the type's `cleanup` gives no more errors.
            drops = true;
            const edit = try diags.arena.dupe(diag.Piece, &.{.{ .start = p.start, .end = @intCast(p.start + p.text.len), .text = "std::Cleanup" }});
            try diags.addEdit(src, p.start, "unknown-type", try diags.print("there is no `{s}`: the interface of a type that frees something of its own as a value of it goes out of scope is `std::Cleanup`, whose one function is `fn (x: mut Self)->cleanup()`", .{p.text}), try diags.print("write `std::Cleanup`{s}", .{if (file.imported(Modules.root)) "" else ", with `import std` at the top of the file"}), edit);
        },
        .bare_drop => {
            // Read as `std::Cleanup`, so the type's `cleanup` gives no more errors.
            drops = true;
            try report(diags, src, p.start, "unknown-interface", "there is no interface `Cleanup` here: the interface of a type that frees something of its own as a value of it goes out of scope is `std::Cleanup`", try diags.print("write `{s} {s} implements std::Cleanup {{`{s}", .{ keyword, name, if (file.imported(Modules.root)) "" else ", with `import std` at the top of the file" }));
        },
        .ok => if (std.mem.eql(u8, p.text, "Error") and typeIndex(r.type_by_name, file, p.text) == null) {
            // Read as `std::Error`, so its uses as an error type give no more errors.
            is_error = true;
            try report(diags, src, p.start, "unknown-interface", "there is no interface `Error` here: the interface of an error type is `std::Error`", try diags.print("write `{s} {s} implements std::Error {{`, with `import std` at the top of the file", .{ keyword, name }));
        } else switch (try interfaceNamed(r, file, p, "`implements`")) {
            .std_error => is_error = true,
            .std => |s| if (std_ifaces.contains(s)) {
                try namedTwice(diags, src, name, p, "implements");
            } else {
                std_ifaces.insert(s);
                std_at.set(s, p.start);
            },
            .iface => |i| if (std.mem.indexOfScalar(u32, ifaces.items, i) != null) {
                try namedTwice(diags, src, name, p, "implements");
            } else {
                try ifaces.append(arena, i);
                try at.append(arena, p);
            },
            .none => {},
        },
    };
    // `implements Io, Scheduler`, where `Io` extends `Scheduler`, says `Scheduler` twice.
    for (ifaces.items, at.items) |i, p| {
        const j = extendedBy(r.types.typeSlice(), ifaces.items, i) orelse continue;
        // Beside one that extends it for some instances, an interface may hold for more:
        // `implements Named if T: Named, Titled if T: Titled`, where `Titled` extends `Named`.
        const outer_at = at.items[std.mem.indexOfScalar(u32, ifaces.items, j).?];
        if (!std.mem.eql(u8, try conditionText(arena, implements, parts, outer_at.start), try conditionText(arena, implements, parts, p.start)) and
            (try conditionText(arena, implements, parts, outer_at.start)).len > 0) continue;
        const rest = try namedOnce(arena, r.types.typeSlice(), implements, ifaces.items, at.items, parts);
        const outer = spelledIn(src, r.types.typeAt(j).src, r.types.typeAt(j).name);
        // The line as written, its type parameters and conditions with it.
        var head: std.ArrayList(u8) = .empty;
        for (params, 0..) |q, n| {
            try head.print(arena, "{s}{s}", .{ if (n == 0) "<" else ", ", q.name.text });
            for (q.constraints, 0..) |c, m| try head.print(arena, "{s}{s}", .{ if (m == 0) ": " else " & ", c.text });
        }
        if (params.len > 0) try head.append(arena, '>');
        try report(diags, src, p.start, "extended-interface", try diags.print("`{s}` extends `{s}`, so a type that implements `{s}` implements `{s}` too, and names only `{s}`", .{ outer, p.text, outer, p.text, outer }), try diags.print("remove `{s}`: `{s} {s}{s} implements {s} {{`", .{ p.text, keyword, name, head.items, rest }));
    }
    return .{ .is_error = is_error, .ifaces = ifaces.items, .at = at.items, .std_ifaces = std_ifaces, .std_at = std_at, .drops = drops };
}

/// Reads the lines of the built-in types, `builtin String implements …` (design/generics.md, Interfaces and generics), into `Types.lines`: `std`'s alone, one a type, each read as a
/// struct's line is. `?T`'s `T` is its one type parameter.
pub fn builtinLines(arena: Allocator, r: *Resolver, units: []const @import("../checker.zig").Unit, files: []const FileScope) !void {
    const diags = r.diags;
    var lines: std.ArrayList(BuiltinLine) = .empty;
    for (units, files) |unit, *file| for (unit.file.decls) |decl| {
        const b = switch (decl) {
            .builtin => |b| b,
            else => continue,
        };
        const src = unit.src;
        const text = b.name.text;
        if (!src.in_std) {
            try report(diags, src, b.start, "builtin-line", try diags.print("only `std` writes the line of a built-in type, and `{s}` is one: what it implements is the language's, listed in `std/builtin.kova`", .{text}), try diags.print("remove the line; to give a `{s}` an interface of yours, hold it in a struct that implements it, as in `struct Held implements {s} {{ value: {s} }}`", .{ text, if (b.implements.len > 0) b.implements[0].text else "I", text }));
            continue;
        }
        var param: ?Type = null;
        var params: []const ast.TypeParam = &.{};
        const of: Type = if (text[0] == '?') of: {
            params = try arena.dupe(ast.TypeParam, &.{.{ .name = .{ .text = text[1..], .start = b.name.start + 1 } }});
            const scope = try typeParams(arena, diags, r.types, r.type_by_name, file, params, &.{});
            param = scope[0].type;
            break :of param.?.optional();
        } else lineType(text) orelse {
            try report(diags, src, b.name.start, "builtin-line", try diags.print("`{s}` is no built-in type a line is written for: `String`, a number type, `bool` or `?T`", .{text}), "write one of those, or remove the line");
            continue;
        };
        const twice = for (lines.items) |l| {
            if ((l.param != null) == (param != null) and (param != null or l.of == of)) break l;
        } else null;
        if (twice) |l| {
            try report(diags, src, b.start, "builtin-line", try diags.print("`{s}` has a line already, at {s}:{d}: a type's interfaces are on one line", .{ text, l.src.name, l.src.lineCol(l.at).line }), "join the two lines into one");
            continue;
        }
        const found = try checkImplements(arena, r, file, "builtin", text, params, b.implements, b.conditions);
        const args: []const Type = if (param) |p| try arena.dupe(Type, &.{p}) else &.{};
        const read = try conditionsOf(r, file, .{ .name = text, .generic = param != null, .args = args, .implements = found.ifaces, .implements_at = found.at, .std_ifaces = found.std_ifaces, .std_at = found.std_at }, b.implements, b.conditions);
        try lines.append(arena, .{ .of = of, .param = param, .src = src, .at = b.start, .name = text, .implements = found.ifaces, .implements_at = found.at, .std_ifaces = found.std_ifaces, .std_at = found.std_at, .conditions = read.conditions });
    };
    if (r.nominal.start != 0) return;
    r.types.lines = lines.items;
    // Every built-in type has its line: one left out would implement nothing, its `serde`
    // functions dropped without a word.
    const file = for (units) |unit| {
        if (unit.src.in_std and std.mem.eql(u8, unit.src.name, "std/builtin.kova")) break unit.src;
    } else return;
    for ([_]Type{ .string, .bool } ++ Type.integers ++ Type.floats ++ [_]Type{.err}) |t| {
        const has = for (lines.items) |l| {
            if (if (t == .err) l.param != null else l.param == null and l.of == t) break true;
        } else false;
        if (has) continue;
        const name = if (t == .err) "?T" else if (t == .string) "String" else @tagName(t);
        try report(diags, file, 0, "builtin-line", try diags.print("`{s}` has no line: every built-in type's line is in `std/builtin.kova`, and a type without one implements nothing, its functions of `std::serde` included", .{name}), try diags.print("write `pub builtin {s} implements …`, naming what it implements", .{name}));
    }
}

/// Each built-in type's line against what `std` writes beside it and what the compiler
/// gives (design/generics.md, Interfaces and generics): a module's interface, by the
/// functions attached to the type, each of the interface's shape, `?T`'s with exactly the
/// constraints on `T` the line's condition says; `std::Equality`, `std::Order` and
/// `std::Hash`, the compiler's own, named exactly where it gives them, an optional's
/// `==` on its item's condition. `builtins` are the functions `std` attaches to built-in types.
pub fn builtinConformance(diags: *diag.List, types: *Types, sigs: []Signature, builtins: []const u32) !void {
    for (types.lines) |*line| {
        const src = line.src;
        for (line.implements, line.implements_at) |ii, at| {
            const iface = types.typeAt(ii).*;
            const iface_name = spelledIn(src, iface.src, iface.name);
            for ([_][]const Iface.Slot{ iface.iface.?.slots, iface.iface.?.statics }) |list| for (list) |x| {
                if (x.format) continue;
                var want = sigs[x.sig];
                const k = for (builtins) |k| {
                    const g = sigs[k];
                    if (!std.mem.eql(u8, g.short, want.short)) continue;
                    const o = g.builtin().?;
                    if (if (line.param != null) o.isOptional() and g.owner_type_params == 1 else o == line.of) break k;
                } else {
                    try report(diags, src, at.start, "missing-function", try diags.print("`{s}`'s line names `{s}`, which has a function `{s}`, and `std` attaches none to `{s}`", .{ line.name, iface_name, want.short, line.name }), try diags.print("declare `{s}` beside the line, as `{f}`, or remove `{s}` from it", .{ want.short, ast.FnHeader.of(x.decl), iface_name }));
                    continue;
                };
                sigs[k].fixed_by = iface_name;
                const g = sigs[k];
                if (!want.on_value) want.ret = try types.bindSelf(want.ret, g.owner_type orelse .err);
                if (!erred(g) and !erred(want) and !(sameShape(g, want) and g.type_params.len == g.owner_type_params)) {
                    try report(diags, g.src, g.name_start, "mismatched-function", try diags.print("`{s}.{s}` gives `{s}` the function of `{s}`, its line says, and isn't declared `{f}`", .{ line.name, g.short, line.name, iface_name, ast.FnHeader.of(x.decl) }), "declare it as the interface does");
                    continue;
                }
                // `?T`'s: the constraints on `T` the header writes are the line's condition.
                const p = line.param orelse continue;
                const mine = types.typeAt(g.type_params[0].namedIndex().?).*;
                var said: std.ArrayList(Target) = .empty;
                for (line.conditions) |c| if (c.on.eql(.{ .iface = ii })) try said.append(diags.arena, c.bound);
                var wrote: std.ArrayList(Target) = .empty;
                for (mine.constraints) |c| try wrote.append(diags.arena, .{ .iface = c });
                for ([_]StdIface{ .eq, .ord, .hash, .clone }) |si| if (mine.std_ifaces.contains(si)) try wrote.append(diags.arena, .{ .std = si });
                const t_name = types.typeAt(p.namedIndex().?).name;
                for (wrote.items) |w| if (!containsTarget(said.items, w)) {
                    try report(diags, src, at.start, "unstated-condition", try diags.print("`{s}.{s}` needs `{s}: {s}`, which `{s}`'s line doesn't say of `{s}`: a reader of the line sees every instance implement it", .{ line.name, g.short, t_name, targetName(types.typeSlice(), w, src), line.name, iface_name }), try diags.print("write `{s} if {s}: {s}` on the line", .{ iface_name, t_name, targetName(types.typeSlice(), w, src) }));
                };
                for (said.items) |w| if (!containsTarget(wrote.items, w)) {
                    try report(diags, src, at.start, "unneeded-condition", try diags.print("`{s}`'s line says `{s}` needs `{s}: {s}`, and `{s}.{s}` doesn't constrain `{s}` by it: the line says what the header needs", .{ line.name, iface_name, t_name, targetName(types.typeSlice(), w, src), line.name, g.short, t_name }), try diags.print("constrain it on the header, `?({s}: {s})`, or remove it from the line", .{ t_name, targetName(types.typeSlice(), w, src) }));
                };
            };
        }
        for ([_]StdIface{ .eq, .ord, .hash }) |si| {
            const named = line.std_ifaces.contains(si);
            const gives = if (line.param != null) si == .eq else switch (si) {
                .eq => types.unequal(line.of) == null,
                .ord => types.ordered(line.of),
                else => types.unhashed(line.of) == null,
            };
            const at = if (named) line.std_at.get(si) else line.at;
            if (gives and !named) {
                try report(diags, src, at, "builtin-line", try diags.print("the compiler gives `{s}` `{s}`, and its line doesn't name it: the line states every interface the type has", .{ line.name, si.name() }), try diags.print("add `{s}` to the line", .{si.name()}));
            } else if (!gives and named) {
                try report(diags, src, at, "builtin-line", try diags.print("`{s}`'s line names `{s}`, and the compiler gives `{s}` none: the line states what the compiler gives, it doesn't decide it", .{ line.name, si.name(), line.name }), try diags.print("remove `{s}` from the line", .{si.name()}));
            } else if (named and line.param != null) {
                // An optional compares by its item: exactly `if T: std::Equality`.
                var exact = false;
                var others = false;
                for (line.conditions) |c| if (c.on.eql(.{ .std = si })) {
                    if (c.bound.eql(.{ .std = si })) exact = true else others = true;
                };
                if (!exact or others) try report(diags, src, at, "builtin-line", try diags.print("the compiler gives `{s}` `{s}` when its item has it, and its line says otherwise", .{ line.name, si.name() }), try diags.print("write `{s} if {s}: {s}`", .{ si.name(), types.typeAt(line.param.?.namedIndex().?).name, si.name() }));
            }
        }
    }
}

fn containsTarget(list: []const Target, t: Target) bool {
    for (list) |x| if (x.eql(t)) return true;
    return false;
}

/// The type a line names that isn't `?T`: `String`, a number type or `bool`.
fn lineType(text: []const u8) ?Type {
    const t = @import("generics.zig").builtinType(text) orelse return null;
    return if (t.isLanes()) null else t;
}

/// Reads the conditions of the line of struct or enum `s`, `implements I if T: A & B && U:
/// C`, into `TypeInfo.conditions`: each names a type parameter of the type and interfaces,
/// and follows a module's interface, `std::Equality`, `std::Order` or `std::Hash`, the ones
/// whose functions the type writes or the compiler writes for it (design/generics.md, Interfaces and generics).
pub fn lineConditions(r: *Resolver, file: *const FileScope, s: u32, implements: []const ast.Path, parts: []const ast.Condition) !void {
    const info = r.types.typeAt(s).*;
    const read = try conditionsOf(r, file, .{ .name = ownName(info), .generic = info.generic != null, .args = info.args, .implements = info.implements, .implements_at = info.implements_at, .std_ifaces = info.std_ifaces, .std_at = info.std_at }, implements, parts);
    r.types.typeAt(s).conditions = read.conditions;
    r.types.typeAt(s).condition_errors = read.failed;
}

/// What `conditionsOf` reads a line's conditions against: the type's name, its type
/// parameters, and the interfaces its line names (`checkImplements`).
pub const LineHead = struct {
    name: []const u8,
    generic: bool,
    args: []const Type,
    implements: []const u32,
    implements_at: []const ast.Path,
    std_ifaces: std.EnumSet(StdIface),
    std_at: std.EnumArray(StdIface, u32),
};

/// The conditions `parts` of a line whose head is `info`, each checked, and the interfaces
/// whose condition had an error (see `lineConditions`).
pub fn conditionsOf(r: *Resolver, file: *const FileScope, info: LineHead, implements: []const ast.Path, parts: []const ast.Condition) !struct { conditions: []const Condition, failed: []const Target } {
    const diags = r.diags;
    const src = file.src;
    const t_name = info.name;
    var out: std.ArrayList(Condition) = .empty;
    var failed: std.ArrayList(Target) = .empty;
    for (parts) |*part| {
        const on_path = implements[part.on];
        const on: Target = target: {
            for (info.implements, info.implements_at) |k, at| if (at.start == on_path.start) break :target .{ .iface = k };
            if (StdIface.of(on_path.text)) |si| if (info.std_ifaces.contains(si) and info.std_at.get(si) == on_path.start) {
                if (si == .eq or si == .ord or si == .hash or si == .clone) break :target .{ .std = si };
            };
            // `std::Cleanup`, `std::Error`, `std::Format`, `std::AnyThread`: what holds for
            // every instance or none. One that had its error is passed over.
            const every = std.mem.eql(u8, on_path.text, "std::Cleanup") or std.mem.eql(u8, on_path.text, "std::Error") or (StdIface.of(on_path.text) != null);
            if (every and part.start == firstPart(parts, part.on).start) try report(diags, src, part.start, "unconditional-interface", try diags.print("`{s}` holds for every instance of a type or for none, so no condition follows it: a condition follows a module's interface, `std::Equality`, `std::Order` or `std::Hash`", .{on_path.text}), try diags.print("remove the condition after `{s}`", .{on_path.text}));
            continue;
        };
        if (!info.generic) {
            try failed.append(diags.arena, on);
            try report(diags, src, part.param.name.start, "unknown-type-parameter", try diags.print("`{s}` has no type parameters, so `{s}` names none: a condition says which instances of a generic type implement an interface", .{ t_name, part.param.name.text }), "remove the condition");
            continue;
        }
        const parameter: u32 = for (info.args, 0..) |a, k| {
            if (std.mem.eql(u8, r.types.typeAt(a.namedIndex().?).name, part.param.name.text)) break @intCast(k);
        } else {
            try failed.append(diags.arena, on);
            var names: std.ArrayList(u8) = .empty;
            for (info.args, 0..) |a, k| try names.print(diags.arena, "{s}`{s}`", .{ if (k == 0) "" else if (k + 1 == info.args.len) " or " else ", ", r.types.typeAt(a.namedIndex().?).name });
            const message = try diags.print("`{s}` is no type parameter of `{s}`: a condition names one of the type's own, whose type arguments it tests", .{ part.param.name.text, t_name });
            if (info.args.len == 1) {
                const only = r.types.typeAt(info.args[0].namedIndex().?).name;
                try diags.addEdit(src, part.param.name.start, "unknown-type-parameter", message, try diags.print("write `{s}`", .{only}), try diags.arena.dupe(diag.Piece, &.{.{ .start = part.param.name.start, .end = @intCast(part.param.name.start + part.param.name.text.len), .text = only }}));
            } else try report(diags, src, part.param.name.start, "unknown-type-parameter", message, try diags.print("write {s} in its place", .{names.items}));
            continue;
        };
        const reported = diags.items.items.len;
        for (part.param.constraints) |b| {
            if (Numeric.of(b.text) != null or @import("vectors.zig").Lanes.of(b.text) != null) {
                try report(diags, src, b.start, "numeric-implements", try diags.print("a condition names interfaces, and `{s}` is none: it constrains a type parameter where the type declares it, for every instance", .{b.text}), try diags.print("write `{s}: {s}` where `{s}` declares `{s}`, or name an interface here", .{ part.param.name.text, b.text, t_name, part.param.name.text }));
                continue;
            }
            const bound: Target = switch (try interfaceNamed(r, file, b, "a condition")) {
                .iface => |k| .{ .iface = k },
                .std => |si| if (si == .eq or si == .ord or si == .hash or si == .clone) .{ .std = si } else {
                    try report(diags, src, b.start, "unconditional-interface", try diags.print("every type implements `{s}`, so a condition that names it says nothing", .{si.name()}), try diags.print("remove `{s}` here", .{si.name()}));
                    continue;
                },
                .std_error => {
                    try report(diags, src, b.start, "unconditional-interface", "a type argument that is an error type gives an instance nothing a condition can name: `std::Error` constrains a type parameter where the type declares it", try diags.print("write `{s}: std::Error` where `{s}` declares `{s}`, or remove it here", .{ part.param.name.text, t_name, part.param.name.text }));
                    continue;
                },
                .none => continue,
            };
            try out.append(diags.arena, .{ .on = on, .parameter = parameter, .bound = bound, .at = b.start, .part = part });
        }
        if (diags.items.items.len > reported) try failed.append(diags.arena, on);
    }
    return .{ .conditions = out.items, .failed = failed.items };
}

/// The first part of the condition on `implements[on]`.
fn firstPart(parts: []const ast.Condition, on: u32) ast.Condition {
    for (parts) |p| if (p.on == on) return p;
    unreachable;
}

/// The condition after the interface written at `start` in `implements`, as written,
/// `if T: A & B`, or empty.
fn conditionText(arena: Allocator, implements: []const ast.Path, parts: []const ast.Condition, start: u32) ![]const u8 {
    const on = for (implements, 0..) |p, k| {
        if (p.start == start) break k;
    } else return "";
    var out: std.ArrayList(u8) = .empty;
    for (parts) |c| if (c.on == on) {
        try out.print(arena, "{s}{s}:", .{ if (out.items.len == 0) "if " else " && ", c.param.name.text });
        for (c.param.constraints, 0..) |b, k| try out.print(arena, "{s} {s}", .{ if (k == 0) "" else " &", b.text });
    };
    return out.items;
}

/// Reports `p`, an interface `name` names a second time after `keyword`.
fn namedTwice(diags: *diag.List, src: *const diag.Source, name: []const u8, p: ast.Path, keyword: []const u8) !void {
    try report(diags, src, p.start, "duplicate-interface", try diags.print("`{s}` names `{s}` twice after `{s}`", .{ name, p.text, keyword }), "remove the second");
}

/// Why a value of type `t` stays on its thread, `b`, for a message: "`App.db` is a
/// `std::Mutex<Db>`, and `Db` holds `raw: Ptr<u8>`", "`T` could be a type tied to its thread".
pub fn threadWhy(diags: *diag.List, ts: *const Types, t: Type, b: Types.ThreadBound, reader: ?*const diag.Source) ![]const u8 {
    const types = ts.typeSlice();
    return switch (b) {
        .param => |p| diags.print("`{s}` could be a type tied to its thread", .{try typeNameIn(diags.arena, types, p, reader)}),
        .pointer => |p| diags.print("{f} is a raw pointer, to memory a C library may tie to its thread", .{diag.an(try typeNameIn(diags.arena, types, p, reader))}),
        .iface => |p| diags.print("`{s}` is an interface, which a value tied to its thread may implement", .{try typeNameIn(diags.arena, types, p, reader)}),
        .handle => |h| {
            const holds = if (h.written) |w|
                try diags.print("`{s}` holds `{s}: {s}`, a type of `c.h`, which may hold a pointer on another target", .{ try typeNameIn(diags.arena, types, h.holder, reader), h.field, w })
            else
                try diags.print("`{s}` holds `{s}: {s}`", .{ try typeNameIn(diags.arena, types, h.holder, reader), h.field, try typeNameIn(diags.arena, types, h.field_type, reader) });
            if (t.base() == h.holder.base()) return holds;
            const via = ts.threadVia(t) orelse return holds;
            if (via.type.base() == h.holder.base()) return holds;
            return diags.print("`{s}.{s}` is {f}, and {s}", .{ try typeNameIn(diags.arena, types, t.base(), reader), via.name, diag.an(try typeNameIn(diags.arena, types, via.type, reader)), holds });
        },
    };
}

/// The fix for a value that stays on its thread, `b`, in the file `reader` (see `threadWhy`).
pub fn threadFix(diags: *diag.List, ts: *const Types, b: Types.ThreadBound, reader: ?*const diag.Source) ![]const u8 {
    const types = ts.typeSlice();
    return switch (b) {
        .param => |p| blk: {
            const name = try typeNameIn(diags.arena, types, p, reader);
            break :blk diags.print("constrain `{s}` where it is declared, `{s}: std::AnyThread`", .{ name, name });
        },
        .pointer => "give the task the value the pointer reaches, read with `ptr::read`, or keep the pointer in this task",
        .iface => |p| blk: {
            const name = try typeNameIn(diags.arena, types, p, reader);
            const pass = try diags.print("pass the type that implements `{s}`, or a type parameter constrained by it and `std::AnyThread`", .{name});
            // `std`'s interfaces are not the program's to change.
            if (infoAt(types, p.namedIndex().?).src.in_std) break :blk pass;
            const k = p.namedIndex().?;
            break :blk diags.print("if every type that implements `{s}` may go to another task, say so where it is declared: `interface {s} extends std::AnyThread`; or {s}", .{ name, ownName(infoAt(types, k).*), pass });
        },
        .handle => |h| blk: {
            const i = h.holder.base().namedIndex().?;
            const d = infoAt(types, i).decl(i);
            const holder = infoAt(types, d).*;
            const theirs = if (holder.src.package) |pkg| (if (pkg.dep) try diags.print(" (the word goes in package `{s}`)", .{pkg.name}) else "") else "";
            // The line as written, an enum's too, with what it implements already.
            break :blk diags.print("if the C library allows one `{s}` on different threads, one at a time, say so on its line: `{s}`{s}; if it doesn't, keep the value in this task, and send it work on a `std::Channel`", .{ spelledIn(reader, holder.src, holder.name), try implementsLine(diags, types, d, "std::AnyThread"), theirs });
        },
    };
}
