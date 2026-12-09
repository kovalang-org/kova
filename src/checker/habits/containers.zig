//! Container habits: other languages' lists, maps, sets and heaps.

const std = @import("std");
const binaryRangeBound = @import("../../format.zig").binaryRangeBound;
const ast = @import("../../ast.zig");
const C = @import("../../checked.zig");
const diag = @import("../../diag.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const strings = @import("strings.zig");
const isOneOf = @import("../helpers.zig").isOneOf;
const isPlace = @import("../helpers.zig").isPlace;
const stripParens = @import("../helpers.zig").stripParens;
const needsContext = @import("../helpers.zig").needsContext;
const literalValue = @import("../loops.zig").literalValue;
const isCall = @import("../helpers.zig").isCall;
const Signature = @import("../tables.zig").Signature;
const TypeRow = @import("types.zig").TypeRow;
const TypeFix = @import("types.zig").TypeFix;
const ImportRow = @import("types.zig").ImportRow;

pub const type_rows = [_]TypeRow{
    .{ .names = &.{ "Vec", "Vector", "ArrayList" }, .bare = bare_list, .std_root = TypeFix.replace("List") },
    .{ .names = &.{"list"}, .match = .std_casefold, .bare = bare_list, .std_root = TypeFix.replace("List") },
    .{ .names = &.{"vector"}, .bare = bare_list },
    .{ .names = &.{ "VecDeque", "Deque", "ArrayDeque" }, .std_root = TypeFix.replace("List"), .bare = .{ .why = "`List` is the queue and deque", .action = .{ .replace = "List" } } },
    .{ .names = &.{"deque"}, .std_root = TypeFix.replace("List"), .bare = .{ .why = "`List` is the queue and deque", .action = .{ .advice = list_fix } } },
    .{ .names = &.{ "HashMap", "map", "Dictionary", "Dict", "dict", "unordered_map", "Hashtable", "HashTable" }, .std_root = TypeFix.replace("Map"), .bare = .{ .why = "the hash map is `Map`", .action = .{ .advice = "write `Map<K, V>`, with the types of its keys and values, as in `Map<String, u64>`" } } },
    .{ .names = &.{ "HashSet", "set", "unordered_set", "LinkedHashSet" }, .std_root = TypeFix.replace("Set"), .bare = .{ .why = "the hash set is `Set`", .action = .{ .advice = "write `Set<T>`, with the type of its items for `T`, as in `Set<String>`" } } },
    .{ .names = max_heap_names, .std_root = TypeFix.replace("std::MaxHeap"), .bare = .{ .action = .{ .replace = "std::MaxHeap" }, .needs_std = true } },
    .{ .names = &.{ "Heap", "PriorityQueue", "heapq" }, .std_root = TypeFix.advice(heap_types), .bare = .{ .action = .{ .advice = heap_types }, .needs_std = true } },
    .{ .names = &.{ "BTreeMap", "TreeMap", "SortedMap", "SortedDictionary", "SortedList" }, .std_root = ordered_map, .bare = ordered_map },
    .{ .names = &.{ "BTreeSet", "TreeSet", "SortedSet" }, .std_root = ordered_set, .bare = ordered_set },
    .{ .names = &.{ "Pool", "SlotMap", "Slotmap", "DenseSlotMap", "Slab", "Arena", "ObjectPool" }, .std_root = TypeFix.replace("std::HandleMap"), .bare = .{ .why = "the map of values reached by the handles it gives is `std::HandleMap`", .action = .{ .advice = handle_map_fix }, .needs_std = true } },
    .{ .names = &.{"HandleMap"}, .bare = .{ .in_module = true, .why = "the map of values reached by the handles it gives is `std::HandleMap`, a type of `std`", .action = .{ .advice = handle_map_fix }, .needs_std = true } },
    .{ .names = &.{"Handle"}, .bare = .{ .in_module = true, .why = "the handle of a handle map's value is `std::Handle`, a type of `std`", .action = .{ .advice = "write `std::Handle<T>`, with the type of the handle map's values for `T`, as in `std::Handle<Node>`" }, .needs_std = true } },
    .{ .names = &.{ @import("../types.zig").slice_decl, "Slice", "slice", "Span", "ReadOnlySpan" }, .bare = .{ .why = "a slice is written `[]T`", .action = .{ .advice = "write `[]T`, with the type of its items for `T`, as in `[]u32`" } } },
    .{ .names = &.{"Entry"}, .std_root = TypeFix.advice("write `std::MapEntry`: an entry of a map, as `for e in m.entries()` gives each, its key `e.key` and its value `e.value`") },
};
const list_fix = "write `List<T>`, with the type of its items for `T`, as in `List<u32>`";
const bare_list: TypeFix = .{ .why = "the growable list is `List`", .action = .{ .advice = list_fix } };
const handle_map_fix = "write `std::HandleMap<T>`, with the type of its values for `T`, as in `std::HandleMap<Node>`";
const ordered_map = TypeFix.advice("`std` has no map ordered by key: `Map` is a hash map, with no order by key and no range; keep the entries in a `List` sorted by key and find one by a binary search, or keep a `Map` and sort a list of its keys with `keys->sort()` when they implement `std::Order`, or `keys->sort_by(less)` with a comparator");
const ordered_set = TypeFix.advice("`std` has no set ordered by its items: `Set` is a hash set, with no order and no range; keep the items in a `List` sorted and find one by a binary search, or keep a `Set` and sort a list of its items with `items->sort()` when they implement `std::Order`, or `items->sort_by(less)` with a comparator");

pub const import_rows = [_]ImportRow{
    .{ .names = &.{"heapq"}, .match = .bare_or_std, .fix = .{ .advice = "write `import std`; " ++ heap_types } },
};

pub const CheckerState = struct {
    /// The comparison whose search side is being checked, as `xs.find(3) != null` (see
    /// `searchTest`): a search's fix asks `contains` of the whole.
    search_test: ?SearchTest = null,

    /// Whether a walk of a loop changes each field (see `Checker.walk_state`).
    pub const walk_state = .{
        .search_test = .unchanged, // `operators.binary` and `nullTest` restore it
    };
};

/// `e`, a comparison that asks only whether `call`, a search (or, from `sideTest`, any side),
/// finds a match: true where it does when `holds`, else where it doesn't. `minus_one`: tested
/// as Java and JavaScript test a position, against -1 or 0, not null.
pub const SearchTest = struct {
    e: *const ast.Expr,
    call: *const ast.Expr,
    holds: bool,
    minus_one: bool,
};

/// `e`, `l op r`, as a `SearchTest`, a call on either side: `!= null` and `== null`; `!= -1`,
/// `> -1` and `>= 0`, which hold for a match, and `== -1`, `<= -1` and `< 0`, which hold for
/// none. Null for any other, as `> 0`, which misses a match at 0.
pub fn searchTest(e: *const ast.Expr, op: ast.BinOp, l: *const ast.Expr, r: *const ast.Expr) ?SearchTest {
    const left = isCall(stripParens(l));
    if (!left and !isCall(stripParens(r))) return null;
    return sideTest(e, op, l, r, left);
}

/// `e`, `l op r`, as a `SearchTest` of its side `l` where `left`, else `r`, a call or not
/// (see `searchTest`).
pub fn sideTest(e: *const ast.Expr, op: ast.BinOp, l: *const ast.Expr, r: *const ast.Expr, left: bool) ?SearchTest {
    const call = stripParens(if (left) l else r);
    const other = stripParens(if (left) r else l);
    // As if the call were on the left: `-1 < x` is `x > -1`.
    const o: ast.BinOp = if (left) op else switch (op) {
        .lt => .gt,
        .le => .ge,
        .gt => .lt,
        .ge => .le,
        else => op,
    };
    if (other.kind == .null) return switch (o) {
        .ne, .eq => .{ .e = e, .call = call, .holds = o == .ne, .minus_one = false },
        else => null,
    };
    if (other.kind != .int) return null;
    const v = literalValue(other).?;
    const holds = if (v == -1) switch (o) {
        .ne, .gt => true,
        .eq, .le => false,
        else => return null,
    } else if (v == 0) switch (o) {
        .ge => true,
        .lt => false,
        else => return null,
    } else return null;
    return .{ .e = e, .call = call, .holds = holds, .minus_one = true };
}

/// The search test whose call is `call`, being checked; null where `call` is none's.
pub fn searchTestOf(c: *Checker, call: *const ast.Expr) ?SearchTest {
    const t = c.containers.search_test orelse return null;
    return if (t.call == stripParens(call)) t else null;
}

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = filledHabit },
    .{ .handler = listEdit },
    .{ .handler = associativeEdit },
    .{ .handler = pushFront },
    .{ .handler = listSearch },
    .{ .handler = list },
    .{ .handler = heap },
};

const binary_search_names = [_][]const u8{ "lower_bound", "upper_bound", "bisect", "bisect_left", "bisect_right", "partition_point", "BinarySearch", "binarySearch", "search_sorted" };

pub const call_rows = [_]habits.Row{
    .{ .qualifiers = &.{"maps"}, .names = &.{ "Keys", "Values", "Collect", "DeleteFunc" }, .handler = goMaps },
    .{ .qualifiers = &.{""}, .names = &.{ "heapq", "priority_queue", "heappush", "heappop", "heapify" }, .handler = heapCall },
    .{ .qualifiers = &.{"heapq"}, .names = &.{ "heappush", "heappop", "heapify" }, .handler = heapCall },
    .{ .qualifiers = &.{ "", "bisect", "std", "slices", "Array", "Collections" }, .names = &binary_search_names, .handler = binarySearchCall },
    .{ .qualifiers = &.{"sort"}, .names = &.{"Search"}, .handler = binarySearchCall },
    // Go's `copy(dst, src)`, C's `memcpy(dst, src, n)` and `memmove`.
    .{ .qualifiers = &.{""}, .names = &.{ "copy", "memcpy", "memmove" }, .handler = copyCall },
    // `ptr::copy(to, from, count)` in a package: `std`'s own.
    .{ .module = "std::ptr", .names = &.{"copy"}, .handler = copyCall },
};

pub const value_rows = [_]habits.ValueRow{.{ .handler = copyFrom }};

/// What a copy of items over a run is, for the message of another language's.
const copy_form = "the items of a list, an array or a slice are copied over a run of another's with `=`, for plain data";

/// `copy(dst, src)`, `memcpy(dst, src, n)`, or `ptr::copy(to, from, count)` in a package:
/// a copy over a run is `=`. Given two lists, arrays or slices of one type of item on a line
/// of their own, the fix copies over the run of `dst` as long as `src`, as Go's `copy` does
/// where `src` fits.
fn copyCall(c: *Checker, s: habits.Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    const own = s.module != null;
    const message = if (own)
        try c.print("`ptr::copy` is `std`'s own, of its lowest layer: {s}", .{copy_form})
    else
        try c.print("{s}: {s}", .{ try s.missing(c), copy_form });
    const at = if (own) s.name_at else s.missingAt();
    const alone = if (c.statement.alone) |l| l.e == s.e and !l.ret else false;
    if (s.args.len == 2) if (c.table.list.itemsOf(a.types[0])) |item| if (c.table.list.itemsOf(a.types[1]) == item) {
        const dst = stripParens(if (s.args[0].kind == .borrow_mut) s.args[0].kind.borrow_mut else s.args[0]);
        if (!c.isPlain(item)) {
            try c.report(at, "unknown-function", message, try cloneLoop(c, dst, a.texts[1], item));
            return true;
        }
        if (alone) {
            // A literal's length is its number.
            const len = if (c.table.list.arrayOf(a.types[1])) |ar| try c.print("{d}", .{ar.len}) else try c.print("{s}.len()", .{a.texts[1]});
            try c.reportEdit(at, "unknown-function", message, s.edit(try copyOver(c, dst, a.texts[1], len)));
            return true;
        }
    };
    const fix = if (own and a.types.len > 0 and c.table.list.pointee(a.types[0]) != null)
        "between raw pointers, copy each item: `ptr::write(ptr::add(to, i), ptr::read(ptr::add(from, i)))`"
    else
        comptime "name the run that changes on the left of `=`, as long as the value on the right, as `buf[at..<" ++ binaryRangeBound("at + src.len()") ++ "] = src`";
    try c.report(at, "unknown-function", message, fix);
    return true;
}

/// `src`, `len` items long, copied over the start of `dst` as `=` writes it: over the run of
/// `dst` from its start as long as `src`, as `buf[at..<(at + src.len())] = src`; a run with an
/// end, as it is.
fn copyOver(c: *Checker, dst: *const ast.Expr, src: []const u8, len: []const u8) ![]const u8 {
    if (dst.kind != .slice) return c.print("{s}[..<{s}] = {s}", .{ c.source(dst), len, src });
    const x = dst.kind.slice;
    if (x.end != null) return c.print("{s} = {s}", .{ c.source(dst), src });
    const object = c.source(x.object);
    const start = x.start orelse return c.print("{s}[..<{s}] = {s}", .{ object, len, src });
    const at = try c.boundText(start);
    return c.print("{s}[{s}..<" ++ binaryRangeBound("{s} + {s}") ++ "] = {s}", .{ object, at, at, len, src });
}

/// The fix that copies `src` over `dst`, items of type `item` that own: a loop, a `.clone()`
/// an item, as for a run of them (`not-built`).
fn cloneLoop(c: *Checker, dst: *const ast.Expr, src: []const u8, item: Type) ![]const u8 {
    const object = if (dst.kind == .slice) dst.kind.slice.object else dst;
    const at = if (dst.kind == .slice) (if (dst.kind.slice.start) |s| try c.print("{s} + ", .{c.source(s)}) else "") else "";
    return c.print("`{s}`s own what they hold, and a copy of them over a run is not built yet: copy each in a loop, with `.clone()`: `for i, y in {s} {{ {s}[{s}i] = y.clone() }}`", .{ try c.tn(item), src, c.source(object), at });
}

/// `dst.copy_from_slice(src)`, Rust's, `clone_from_slice`, and `copy_from`, on a list,
/// an array or a slice, of type `t`: the copy over every item is `dst[..] = src`.
pub fn copyFrom(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    if (e.kind != .method_call) return false;
    const call = e.kind.method_call;
    const names = [_][]const u8{ "copy_from_slice", "clone_from_slice", "copy_from" };
    for (names) |n| {
        if (std.mem.eql(u8, n, call.name.text)) break;
    } else return false;
    if (c.table.list.listOf(t) == null and c.table.list.arrayOf(t) == null) return false;
    for (call.args) |a| try c.argAlone(a);
    const message = try c.print("`{s}` has no function `{s}`: {s}", .{ try c.tn(t), call.name.text, copy_form });
    const object = stripParens(call.object);
    const item = c.table.list.itemsOf(t).?;
    if (!c.isPlain(item) and call.args.len == 1) {
        try c.report(call.name.start, "unknown-function", message, try cloneLoop(c, object, c.source(call.args[0]), item));
        return true;
    }
    // `=` is a statement: the edit stands for a call on a line of its own.
    const alone = if (c.statement.alone) |l| l.e == e and !l.ret else false;
    if (call.args.len != 1 or !alone) {
        try c.report(call.name.start, "unknown-function", message, try c.print("write `{s}{s} = {s}` on a line of its own", .{ c.source(object), if (object.kind == .slice) "" else "[..]", if (call.args.len == 1) c.source(call.args[0]) else "src" }));
        return true;
    }
    try c.reportEdit(call.name.start, "unknown-function", message, Checker.Edit.of(e, try c.print("{s}{s} = {s}", .{ c.source(object), if (object.kind == .slice) "" else "[..]", c.source(call.args[0]) })));
    return true;
}

/// Another language's list of `n` items of one value, `m`: Rust's `resize(n, x)` on a list,
/// and on the type a list of `n` zeros, as `List<u8>.with_len(n)`. Both are `filled(n, x)`,
/// whose edit gives the zero of the item's type, where it has one, for a call on the type
/// given `n` alone.
fn filledHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    const t = Type.ofNamed(m.s);
    const l = c.table.list.listOf(t) orelse return false;
    if (c.table.list.isSlice(t)) return false;
    const name = m.name.text;
    const on_type = m.on_type and isOneOf(name, &.{ "with_len", "with_length", "with_size", "of_len", "of_length", "zeroed", "zeros", "repeat", "from_elem", "n_copies", "nCopies" });
    const grown = !m.on_type and m.args.len == 2 and isOneOf(name, &.{ "resize", "resize_with", "fill_to" });
    if (!on_type and !grown) return false;
    _ = try c.argsAlone(m.args);
    const list_type = try c.named(c.table.types()[m.s]);
    const message = try c.print("`{s}` has no function `{s}`: a list of `n` copies of one value is made by `{s}.filled(n, x)`", .{ list_type, name, list_type });
    if (grown) {
        const x = c.source(m.object);
        try c.report(m.name.start, "unknown-function", message, try c.print("make `{s}` with `{s}.filled({s}, {s})`; a list grows by `{s}->push(x)` and shortens by `{s}->keep_first(n)`", .{ x, list_type, c.source(m.args[0]), c.source(m.args[1]), x, x }));
        return true;
    }
    const zero = if (m.args.len == 1) try c.leaveValue(l.item) else null;
    const fix: Checker.Fix = if (zero) |z| try c.fixOf(m.edit(try c.print("{s}.filled({s}, {s})", .{ c.source(m.object), c.source(m.args[0]), z }))) else .{ .text = try c.print("write `{s}.filled(n, x)`", .{c.source(m.object)}) };
    try c.reportFix(m.name.start, "unknown-function", message, fix);
    return true;
}

/// Another language's insert, remove or filter in place, `m`, on a list: `insert(i, x)`,
/// `Insert`, `add(i, x)` and `splice(i, 0, x)` are `insert_at(i, x)`; `remove(i)`, `erase`,
/// `delete`, `Delete` and `removeAt` given a position (`positionText`) are
/// `remove_at(i)`, a position not a `usize` converted; `retain` and `filter` as a statement
/// are `keep_where(test)`. The edit where the arguments carry over, words otherwise: a
/// `remove` of a value finds its position first; on a list of integers, an integer reads
/// as both, which the words give, but to `removeAt`, which names a position; and
/// `removeIf` and its kin pass the test reversed (design/collections.md, The standard
/// library).
fn listEdit(c: *Checker, m: habits.Method) habits.Error!bool {
    const t = Type.ofNamed(m.s);
    const l = c.table.list.listOf(t) orelse return false;
    if (m.on_type or c.table.list.isSlice(t)) return false;
    const name = m.name.text;
    const n = m.args.len;
    const Kind = enum { insert, remove, keep, keep_reversed };
    const kind: Kind = if (isOneOf(name, &.{ "insert", "Insert" }) or (n == 2 and std.mem.eql(u8, name, "add")) or (n == 3 and std.mem.eql(u8, name, "splice") and literalValue(m.args[1]) == 0))
        .insert
    else if (isOneOf(name, &.{ "remove", "erase", "delete", "Delete", "removeAt" }))
        .remove
    else if (isOneOf(name, &.{ "retain", "filter" }))
        .keep
    else if (isOneOf(name, &.{ "DeleteFunc", "removeIf", "remove_if", "erase_if", "RemoveAll" }))
        .keep_reversed
    else
        return false;
    const types = try c.arena.alloc(Type, n);
    for (m.args, types) |arg, *at| at.* = try c.argAloneType(arg);
    const x = c.source(m.object);
    const alone = if (c.statement.alone) |s| s.e == m.e and !s.ret else false;
    const fix: Checker.Fix = switch (kind) {
        .insert => if (n == 2 or n == 3) fix: {
            const at = m.args[0];
            const item = m.args[n - 1];
            var edit = m.edit(try c.print("{s}->insert_at({s}, {s})", .{ x, try positionText(c, at, types[0]) orelse c.source(at), try c.givenText(item, types[n - 1]) }));
            edit.note = ", which shifts the shorter side by one place";
            break :fix try c.fixOf(edit);
        } else .{ .text = try c.print("an item is put at position `i` with `{s}->insert_at(i, x)`, which shifts the shorter side by one place, and at the end with `{s}->push(x)`", .{ x, x }) },
        .remove => try removeFix(c, m, l.item, types),
        .keep => if (n == 1 and alone) fix: {
            // The test, often an anonymous function of some lines, stays as it is.
            break :fix try c.fixOf(.{ .start = m.e.start, .end = m.name.start + @as(u32, @intCast(name.len)), .text = try c.print("{s}->keep_where", .{x}), .note = ", given the same test: it keeps the items the test passes, in place, and drops the rest" });
        } else .{ .text = try c.print("`{s}->keep_where(test)` keeps the items the test passes, in place, and drops the rest, and gives nothing back: a new list of them is `var kept = {s}.clone()`, then `kept->keep_where(test)`", .{ x, x }) },
        .keep_reversed => .{ .text = try c.print("`{s}->keep_where(test)` keeps the items the test passes and drops the rest, so its test is the reverse of the one `{s}` takes, true for the items to keep: `{s}->keep_where(fn(x: {s}) bool {{ return !(…) }})`", .{ x, name, x, try c.tn(l.item) }) },
    };
    try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`", .{ try c.named(c.table.types()[m.s]), name }), fix);
    return true;
}

const SetAlgebra = enum { union_loop, intersection, difference, subset };

fn setAlgebraFix(c: *Checker, kind: SetAlgebra, x: []const u8, other: []const u8, item: Type, inplace: bool) ![]const u8 {
    return switch (kind) {
        .union_loop => if (inplace)
            c.print("add the other set's items in a loop: `for x in {s}.items() {{ {s}->add(x.clone()) }}`", .{ other, x })
        else
            c.print("for a new set, start with `var joined = {s}.clone()`, then `for x in {s}.items() {{ joined->add(x.clone()) }}`; to change `{s}` in place, add to it instead", .{ x, other, x }),
        .intersection, .difference => c.print("write `{s}->keep_where(fn(x: {s}) bool {{ return {s}{s}.contains(x) }})`; to keep the original, apply it to a clone", .{ x, try c.tn(item), if (kind == .difference) "!" else "", other }),
        .subset => c.print("loop over `{s}.items()` and return false if `!{s}.contains(x)` for any item, true after the loop otherwise", .{ x, other }),
    };
}

/// Set algebra operators are another language's spelling, not a reason to clone silently.
pub fn setOperator(c: *Checker, op: ast.BinOp, at: u32, l: *const ast.Expr, r: *const ast.Expr, lt: Type, rt: Type, assign: bool) !bool {
    const kind: SetAlgebra = switch (op) {
        .bit_or => .union_loop,
        .bit_and => if (!assign) .intersection else return false,
        .sub => if (!assign) .difference else return false,
        else => return false,
    };
    if (lt != rt) return false;
    const item = c.table.list.setOf(lt) orelse return false;
    const symbol = if (assign) "|=" else op.symbol();
    try c.report(at, "operand-type", try c.print("`{s}` does not combine two `{s}`s", .{ symbol, try c.tn(lt) }), try setAlgebraFix(c, kind, try c.receiverText(l), try c.receiverText(r), item, assign));
    return true;
}

/// Match the predicate's sense before offering an edit. `retain` keeps the passed
/// entries; the delete spellings do the opposite, so their tests don't carry over.
fn associativeEdit(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type) return false;
    const name = m.name.text;
    const kind: enum { keep, drop, union_loop, intersection, difference, subset, list } =
        if (isOneOf(name, &.{ "retain", "filter" })) .keep else if (isOneOf(name, &.{ "DeleteFunc", "removeIf", "remove_if", "erase_if" })) .drop else if (isOneOf(name, &.{ "union", "extend" })) .union_loop else if (isOneOf(name, &.{ "intersection", "retainAll" })) .intersection else if (std.mem.eql(u8, name, "difference") or (std.mem.eql(u8, name, "removeAll") and m.args.len == 1)) .difference else if (std.mem.eql(u8, name, "is_subset")) .subset else if (isOneOf(name, &.{ "to_list", "as_list", "toList", "asList", "into_iter" })) .list else return false;
    const ty = Type.ofNamed(m.s);
    const ts = c.table.list;
    const set = ts.setOf(ty);
    const map = ts.mapOf(ty);
    const handle_map = ts.handleMapOf(ty);
    if (set == null and map == null and handle_map == null) return false;
    switch (kind) {
        .union_loop, .intersection, .difference, .subset => if (set == null) return false,
        .list => if (handle_map != null) return false,
        else => {},
    }
    var matching_keep = false;
    for (m.args) |arg| {
        const arg_type = try c.argAloneType(arg);
        if (kind != .keep or m.args.len != 1) continue;
        // A name-only edit needs a known callback signature. In particular, a map's
        // callback takes an entry, not a key or a key/value pair.
        const sig = ts.funcOf(arg_type) orelse continue;
        if (sig.params.len != 1 or sig.ret != .bool or sig.modes[0] != .borrow) continue;
        const param = sig.params[0];
        if (set) |t| {
            matching_keep = param == t;
        } else if (param.namedIndex()) |i| {
            const types = c.table.types();
            const info = types[i];
            const name_wanted = if (map != null) "std::MapEntry" else "std::HandleEntry";
            const args_wanted: []const Type = if (map) |kv| &.{ kv.key, kv.value } else &.{handle_map.?};
            matching_keep = info.src.in_std and std.mem.eql(u8, types[info.decl(i)].name, name_wanted) and std.mem.eql(Type, info.args, args_wanted);
        }
    }
    const x = c.source(m.object);
    const other = if (m.args.len == 1) c.source(m.args[0]) else "other";
    const alone = if (c.statement.alone) |a| a.e == m.e and !a.ret else false;
    const item = if (set) |t| try c.tn(t) else if (map) |kv|
        try c.print("std::MapEntry<{s}, {s}>", .{ try c.tn(kv.key), try c.tn(kv.value) })
    else
        try c.print("std::HandleEntry<{s}>", .{try c.tn(handle_map.?)});
    const fix: Checker.Fix = switch (kind) {
        .keep => if (alone and matching_keep)
            try c.fixOf(.{ .start = m.e.start, .end = m.name.start + @as(u32, @intCast(name.len)), .text = try c.print("{s}->keep_where", .{x}), .note = ", which keeps the items the test passes, in place, and drops the rest" })
        else if (alone)
            .{ .text = try c.print("write `{s}->keep_where(keep)`, with one `{s}` parameter to `keep` and a `bool` result", .{ x, item }) }
        else
            .{ .text = try c.print("`{s}->keep_where(keep)` keeps the items the test passes in place and gives nothing back; to keep the original, `var kept = {s}.clone()`, then `kept->keep_where(keep)`", .{ x, x }) },
        .drop => .{ .text = try c.print("`{s}->keep_where(fn(x: {s}) bool {{ return !(…) }})` keeps the items its test passes, so reverse the test from `{s}`", .{ x, item, name }) },
        .union_loop, .intersection, .difference, .subset => .{ .text = try setAlgebraFix(c, switch (kind) {
            .union_loop => .union_loop,
            .intersection => .intersection,
            .difference => .difference,
            .subset => .subset,
            else => unreachable,
        }, x, other, set.?, std.mem.eql(u8, name, "extend")) },
        .list => .{ .text = try intoListFix(c, x, if (set != null) "items" else "entries") },
    };
    try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`", .{ try c.named(c.table.types()[m.s]), name }), fix);
    return true;
}

/// A push at the front in another language: the position is 0, with the item as given.
fn pushFront(c: *Checker, m: habits.Method) habits.Error!bool {
    const t = Type.ofNamed(m.s);
    const name = m.name.text;
    if (m.on_type or !isOneOf(name, &.{ "push_front", "appendleft", "unshift", "addFirst" })) return false;
    if (c.table.list.listOf(t) == null or c.table.list.isSlice(t)) return false;
    const x = c.source(m.object);
    const a = try c.argsAlone(m.args);
    const fix: Checker.Fix = if (m.args.len == 1) fix: {
        var edit = m.edit(try c.print("{s}->insert_at(0, {s})", .{ x, try c.givenText(m.args[0], a.types[0]) }));
        edit.note = ", which puts the item at the front";
        break :fix try c.fixOf(edit);
    } else .{ .text = try c.print("`{s}->insert_at(0, x)` puts one item at the front", .{x}) };
    try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`", .{ try c.named(c.table.types()[m.s]), name }), fix);
    return true;
}

fn intoListFix(c: *Checker, x: []const u8, items: []const u8) ![]const u8 {
    return c.print("`(own {s}).into_list()` hands the {s} over in order; `{s}.clone().into_list()` keeps the original by copying it first, and `{s}.{s}()` walks it without copying", .{ x, items, x, x, items });
}

/// `xs.into_iter().collect()` of a local map or set: the two calls give way to one.
pub fn collectChain(c: *Checker, e: *const ast.Expr) habits.Error!bool {
    const call = e.kind.method_call;
    if (call.arrow or call.args.len != 0 or !std.mem.eql(u8, call.name.text, "collect")) return false;
    const iter = stripParens(call.object);
    if (iter.kind != .method_call) return false;
    const inner = iter.kind.method_call;
    if (inner.arrow or inner.args.len != 0 or !std.mem.eql(u8, inner.name.text, "into_iter")) return false;
    const xs = stripParens(inner.object);
    if (xs.kind != .name) return false;
    const local = c.findLocal(xs.kind.name) orelse return false;
    const t = c.locals.items[local].type;
    const items = if (c.table.list.mapOf(t) != null) "entries" else if (c.table.list.setOf(t) != null) "items" else return false;
    _ = try c.argAloneType(xs);
    try c.report(inner.name.start, "unknown-function", try c.print("`{s}` has no function `into_iter`", .{try c.tn(t)}), try intoListFix(c, xs.kind.name, items));
    return true;
}

/// Go's `maps` helpers, where the first argument names a Kova map.
fn goMaps(c: *Checker, s: habits.Shape) habits.Error!bool {
    const deletes = std.mem.eql(u8, s.name, "DeleteFunc");
    if (s.args.len != @as(usize, if (deletes) 2 else 1)) return false;
    const t = try c.argAloneType(s.args[0]);
    const kv = c.table.list.mapOf(t);
    for (s.args[1..]) |arg| try c.argAlone(arg);
    const x = c.source(s.args[0]);
    const fix = if (kv == null)
        "walk a `Map` in place with `m.entries()`, or take its entries with `(own m).into_list()`"
    else if (deletes)
        try c.print("write `{s}->keep_where(fn(e: std::MapEntry<{s}, {s}>) bool {{ return !(…) }})`: reverse the delete test, reading its key and value as `e.key` and `e.value`", .{ x, try c.tn(kv.?.key), try c.tn(kv.?.value) })
    else if (std.mem.eql(u8, s.name, "Collect"))
        try intoListFix(c, x, "entries")
    else if (std.mem.eql(u8, s.name, "Values"))
        try c.print("read the values with `for v in {s}.values()`; `(own {s}).into_list()` hands over whole entries, each with a key and value", .{ x, x })
    else
        try c.print("read `e.key` in `for e in {s}.entries()`; `(own {s}).into_list()` hands over whole entries, each with a key and value", .{ x, x });
    try c.report(s.missingAt(), "unknown-function", try s.missing(c), fix);
    return true;
}

/// The fix of `m`, a `remove` of another language on a list of items of type `item`, given
/// `types`, checked (see `listEdit`).
fn removeFix(c: *Checker, m: habits.Method, item: Type, types: []const Type) !Checker.Fix {
    const x = c.source(m.object);
    if (m.args.len != 1) return .{ .text = try c.print("`{s}->remove_at(i)` takes out the item at position `i`, a `usize`, and gives it back; `{s}->drop_first(n)` drops the first `n` items, and `{s}->keep_first(n)` drops those from `n` on", .{ x, x, x }) };
    const a = c.source(m.args[0]);
    const i = try positionText(c, m.args[0], types[0]) orelse
        return .{ .text = try c.print("`{s}->remove_at(i)` takes out the item at position `i`, a `usize`, and gives it back: the item equal to `{s}` is at `{s}.index_of({s})`, null where there is none, then `remove_at` takes it out", .{ x, a, x, a }) };
    if (item.isInt() and !std.mem.eql(u8, m.name.text, "removeAt")) {
        const v = if (stripParens(m.args[0]).kind == .int or types[0] == item) a else try c.print("{s}({s})", .{ try c.tn(item), a });
        return .{ .text = try c.print("on a list of integers, `{s}` reads two ways: the item at position `{s}` is taken out by `{s}->remove_at({s})`, which gives it back; the item equal to `{s}` is at `{s}.index_of({s})`, null where there is none, then `remove_at` takes it out", .{ a, a, x, i, a, x, v }) };
    }
    var edit = m.edit(try c.print("{s}->remove_at({s})", .{ x, i }));
    edit.note = try c.print(", which takes out the item at position `{s}` and gives it back", .{a});
    return c.fixOf(edit);
}

/// Another language's search of a list or a slice, `m` (see `searchFix`).
fn listSearch(c: *Checker, m: habits.Method) habits.Error!bool {
    const l = c.table.list.listOf(Type.ofNamed(m.s)) orelse return false;
    if (m.on_type or !isSearch(m.name.text)) return false;
    const types = try c.arena.alloc(Type, m.args.len);
    for (m.args, types) |arg, *at| at.* = try c.argAloneType(arg);
    try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`", .{ try c.named(c.table.types()[m.s]), m.name.text }), try searchFix(c, c.source(m.object), m.name.text, m.e, m.args, types, l.item));
    return true;
}

/// Another language's names for a search of a list, an array or a slice: for a position,
/// whether an item is there, and whether any passes a test.
const position_names = [_][]const u8{ "find", "position", "Index", "IndexFunc", "findIndex", "indexOf", "index" };
const contains_names = [_][]const u8{ "includes", "Contains" };
const any_names = [_][]const u8{ "any", "some", "ContainsFunc" };

/// Whether `name` is one of `searchFix`'s.
pub fn isSearch(name: []const u8) bool {
    return isOneOf(name, &position_names) or isOneOf(name, &contains_names) or isOneOf(name, &any_names);
}

/// The fix of `e`, another language's search, `name` (`isSearch`), of `x` as written, a list,
/// an array or a slice of items of type `item`, given `args` of `types`, checked: a position
/// is `index_of(x)` given an item, `index_where(test)` given a function, a test; whether an
/// item is there `contains(x)`, and whether any passes `index_where(test) != null`
/// (design/collections.md, The standard library). `index_of` and `contains` need items `==`
/// compares, else the fix names `index_where`. A position compared with null or -1
/// (`searchTest`) asks whether there is one: the fix is of the whole comparison.
pub fn searchFix(c: *Checker, x: []const u8, name: []const u8, e: *const ast.Expr, args: []const *const ast.Expr, types: []const Type, item: Type) !Checker.Fix {
    const position = isOneOf(name, &position_names);
    const where = try c.print("`{s}.index_where(test)` gives the position of the first item a test passes, `fn(x: {s}) bool`, null where there is none", .{ x, try c.tn(item) });
    if (args.len != 1) return .{ .text = if (position)
        try c.print("`{s}.index_of(x)` gives the position of the first item equal to `x`, null where there is none; {s}", .{ x, where })
    else
        try c.print("`{s}.contains(x)` tells whether an item is equal to `x`; whether any item passes a test is `{s}.index_where(test) != null`", .{ x, x }) };
    const arg = c.source(args[0]);
    // A position compared with null, or with -1 as Java's, asks only whether there is one.
    const asked = if (position) searchTestOf(c, e) else null;
    if (stripParens(args[0]).kind == .anon or c.table.list.funcOf(types[0]) != null) {
        if (asked) |t| {
            if (std.mem.indexOfScalar(u8, arg, '\n') != null) return .{ .text = try c.print("whether {s} item passes a test is `{s}.index_where(test) {s} null`: call `{s}.index_where` with the same test, and compare what it gives with `null`", .{ if (t.holds) "any" else "no", x, if (t.holds) "!=" else "==", x }) };
            return try c.fixOf(.{ .start = t.e.start, .end = t.e.end, .text = try c.print("{s}.index_where({s}) {s} null", .{ x, arg, if (t.holds) "!=" else "==" }), .note = if (t.holds) ", true where an item passes the test" else ", true where no item passes the test" });
        }
        if (position) return try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}.index_where({s})", .{ x, arg }), .note = try c.print(", which gives the position of the first item the test passes, null where there is none; the item is `{s}[i]`", .{x}) });
        // A test of some lines beside `!= null` is formatted in a way the edit can't know.
        if (std.mem.indexOfScalar(u8, arg, '\n') != null) return .{ .text = try c.print("whether any item passes a test is `{s}.index_where(test) != null`: call `{s}.index_where` with the same test, and compare what it gives with `null`", .{ x, x }) };
        return try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}.index_where({s}) != null", .{ x, arg }), .note = ", true where an item passes the test" });
    }
    const ours = if (position) "index_of" else "contains";
    // A part of a `[]u8` is searched as a `String`'s; another value of the wrong type has no
    // edit that compiles.
    const literal = stripParens(args[0]).kind == .int or stripParens(args[0]).kind == .float;
    if (types[0] != item and types[0] != .err and !literal) {
        if (item == .u8 and types[0] == .string) return try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("String.over({s}).{s}({s})", .{ x, ours, arg }), .note = ", the bytes read as a `String`, whose search takes a part" });
        return .{ .text = try c.print("`{s}.{s}(x)` takes an item, {f}, and `{s}` is {f}: give it {f}", .{ x, ours, diag.an(try c.tn(item)), arg, diag.an(try c.tn(types[0])), diag.an(try c.tn(item)) }) };
    }
    if (c.table.list.unequal(item) != null) {
        const by_test = if (position) where else try c.print("whether any item passes a test, `fn(x: {s}) bool`, is `{s}.index_where(test) != null`", .{ try c.tn(item), x });
        return .{ .text = try c.print("`{s}.{s}(x)` needs items that `==` compares, and `{s}` doesn't: {s}", .{ x, ours, try c.tn(item), by_test }) };
    }
    if (asked) |t| return try c.fixOf(.{ .start = t.e.start, .end = t.e.end, .text = try c.print("{s}{s}.contains({s})", .{ if (t.holds) "" else "!", x, arg }), .note = if (t.holds) ", true where an item is equal to it" else ", true where no item is equal to it" });
    const note = if (position) ", which gives the position of the first item equal to it, null where there is none" else ", true where an item is equal to it";
    return try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}.{s}({s})", .{ x, ours, arg }), .note = note });
}

/// Another language's function of a list, a map, a set or a handle map, as `xs.size()`.
fn list(c: *Checker, m: habits.Method) habits.Error!bool {
    if (try drainRange(c, m)) return true;
    const fix = try listHabit(c, m.s, m.object, m.name.text, if (m.on_type) null else m.e) orelse return false;
    try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`", .{ try c.named(c.table.types()[m.s]), m.name.text }), fix);
    return true;
}

/// Writes anew the parser's error of `m`, Rust's `xs.drain(a..b)` on a list: a list
/// drops its first `n` items with `drop_first(n)`, and those from `n` on with
/// `keep_first(n)`, in place, and gives none back, so the edit stands only for a call on a
/// line of its own; a run from the middle is kept apart. Returns whether `m` is one.
fn drainRange(c: *Checker, m: habits.Method) !bool {
    if (m.on_type or m.args.len != 1 or m.args[0].kind != .bad or !std.mem.eql(u8, m.name.text, "drain")) return false;
    const r = for (c.file.drain_ranges) |*r| {
        if (r.at == m.args[0].start) break r;
    } else return false;
    const t = Type.ofNamed(m.s);
    if (c.table.list.listOf(t) == null or c.table.list.isSlice(t)) return false;
    const x = c.source(m.object);
    const from: ?[]const u8 = if (r.lo) |a| (if (literalValue(a) == 0) null else c.source(a)) else null;
    const to: ?[]const u8 = if (r.hi) |b| (if (r.inclusive) try c.print("{s} + 1", .{c.source(b)}) else c.source(b)) else null;
    const from_bound = if (from != null) try c.boundText(r.lo.?) else "";
    const to_bound = if (r.hi) |b| (if (r.inclusive)
        try c.print(binaryRangeBound("{s} + 1"), .{try c.boundText(b)})
    else
        try c.boundText(b)) else "";
    // The statement that drops what `drain` takes out, what it does, and a copy of them.
    const drop: ?[3][]const u8 = if (from == null and to == null)
        .{ try c.print("{s}->clear()", .{x}), ", which drops every item and keeps the room", try c.print("{s}.clone()", .{x}) }
    else if (from == null)
        .{ try c.print("{s}->drop_first({s})", .{ x, to.? }), try c.print(", which drops the items before `{s}` and advances the start without moving the rest", .{to.?}), try c.print("{s}[..<{s}].clone()", .{ x, to_bound }) }
    else if (to == null)
        .{ try c.print("{s}->keep_first({s})", .{ x, from.? }), try c.print(", which drops the items from `{s}` on and keeps the room", .{from.?}), try c.print("{s}[{s}..].clone()", .{ x, from_bound }) }
    else
        null;
    const alone = if (c.statement.alone) |a| a.e == m.e and !a.ret else false;
    const fix: Checker.Fix = if (drop) |d| (if (alone)
        try c.fixOf(.{ .start = m.e.start, .end = m.e.end, .text = d[0], .note = d[1] })
    else
        .{ .text = try c.print("`{s}` drops them and gives none back: to use them, copy them out first, `{s}`, then drop them on a line of its own", .{ d[0], d[2] }) }) else .{ .text = try c.print("a list drops items only from its end, with `{s}->keep_first(n)`, or its front, with `{s}->drop_first(n)`; the items before `{s}` and from `{s}` on make a new list, `var rest = {s}[..<{s}].clone()`, then `rest->append({s}[{s}..].clone())`", .{ x, x, from.?, to.?, x, from_bound, x, to_bound }) };
    r.written = .{ .message = "a range is not a value, and a list has no `drain`: it drops items in place, from its end or its front, and gives nothing back", .fix = fix.text, .edit = fix.edit };
    return true;
}

/// A row of a container's habits: the names it catches and the fix, each `{s}` the
/// container as written and each `{t}` its type's name; with `code`, the call written so,
/// where it is given as many arguments as `code` has `{a}`, its argument, the fix in place
/// of the call (`fix` then its words, `note` after the code).
pub const Habit = struct {
    names: []const []const u8,
    fix: []const u8,
    code: ?[]const u8 = null,
    note: []const u8 = "",
};

/// The fix of the habit in `table` that names `name`, called in `call` (null on the type),
/// with each `{s}` of it `x` and each `{t}` the name of type `s`; null when none does.
pub fn habitFix(c: *Checker, table: []const Habit, s: u32, x: []const u8, name: []const u8, call: ?*const ast.Expr) !?Checker.Fix {
    for (table) |h| for (h.names) |n| if (std.mem.eql(u8, n, name)) {
        if (h.code) |code| if (call) |e| {
            const args = e.kind.method_call.args;
            const wants: usize = if (std.mem.indexOf(u8, code, "{a}") != null) 1 else 0;
            if (args.len == wants) {
                const filled = try std.mem.replaceOwned(u8, c.arena, code, "{s}", x);
                const written = if (wants == 1) try std.mem.replaceOwned(u8, c.arena, filled, "{a}", c.source(args[0])) else filled;
                return try c.fixOf(.{ .start = e.start, .end = e.end, .text = written, .note = h.note });
            }
        };
        const named = try std.mem.replaceOwned(u8, c.arena, h.fix, "{t}", try c.named(c.table.types()[s]));
        return .{ .text = try std.mem.replaceOwned(u8, c.arena, named, "{s}", x) };
    };
    return null;
}

/// Another language's heap name when it doesn't say which end comes out first.
pub const heap_types = "write `std::MinHeap<T>` for smallest first, or `std::MaxHeap<T>` for largest first";

const heapify_fix = "move the items in with `heap->append(own items)` for an owned list, or `heap->append(items.clone())` for a borrowed slice";
const max_heap_names = &.{ "BinaryHeap", "priority_queue" };

/// Another language's unqualified call or a Python `heapq` module call.
fn heapCall(c: *Checker, s: habits.Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    const fix = if (isOneOf(s.name, max_heap_names))
        "write `std::MaxHeap<T>.new()`, for largest first"
    else if (std.mem.eql(u8, s.name, "heapify"))
        heap_types ++ "; make an empty heap with `.new()`, then " ++ heapify_fix
    else if (std.mem.eql(u8, s.name, "heappush"))
        "put an item in with `h->push(x)` on a heap; " ++ heap_types
    else if (std.mem.eql(u8, s.name, "heappop"))
        "take an item out with `h->pop()` on a heap; " ++ heap_types
    else
        heap_types;
    try c.report(s.missingAt(), "unknown-function", try s.missing(c), fix);
    return true;
}

/// A heap function spelled as in C++, Java, Python or Rust. Keep the direction
/// and name `own` for a named item taken by `push`.
fn heap(c: *Checker, m: habits.Method) habits.Error!bool {
    const types = c.table.types();
    const info = types[m.s];
    if (!info.src.in_std) return false;
    const name = types[info.decl(m.s)].name;
    const min = std.mem.eql(u8, name, "std::MinHeap");
    if (!min and !std.mem.eql(u8, name, "std::MaxHeap")) return false;
    const foreign = m.name.text;
    const heapify = std.mem.eql(u8, foreign, "heapify");
    if (m.on_type and !heapify) return false;
    const peek = isOneOf(foreign, &.{ "top", "first" });
    const push = isOneOf(foreign, &.{ "offer", "add", "insert", "heappush" });
    const pop_min = isOneOf(foreign, &.{ "pop_min", "extract_min" });
    const pop = pop_min or isOneOf(foreign, &.{ "poll", "heappop" });
    if (!heapify and !peek and !push and !pop) return false;

    const heap_name = try c.named(info);
    const message = try c.print("`{s}` has no function `{s}`", .{ heap_name, foreign });
    const args = try c.argsAlone(m.args);
    const x = c.source(m.object);
    if (heapify) {
        try c.report(m.name.start, "unknown-function", message, try c.print("make an empty heap with `var heap = {s}.new()`, then " ++ heapify_fix, .{heap_name}));
    } else if (pop_min and !min) {
        try c.report(m.name.start, "unknown-function", message, "use `std::MinHeap<T>` and `h->pop()` to take the smallest item; a `std::MaxHeap` pops the largest");
    } else if (if (push) m.args.len == 1 else m.args.len == 0) {
        const arg = if (push) try c.givenText(m.args[0], args.types[0]) else "";
        const method = if (push) "->push" else if (peek) ".peek" else "->pop";
        var edit = m.edit(try c.print("{s}{s}({s})", .{ x, method, arg }));
        if (!peek) {
            if ((try c.pathOf(m.object)).local) |i| {
                const local = c.locals.items[i];
                if (!local.mutable and !Checker.placeIn(local)) {
                    edit.note = if (local.param) ", with the heap taken as `mut`" else ", with the heap held in a `var`";
                }
            }
        }
        if (push and std.mem.startsWith(u8, arg, "own ")) {
            const item = @import("../helpers.zig").pastOwn(m.args[0]);
            if ((try c.pathOf(item)).local) |i| {
                const local = c.locals.items[i];
                if (local.param) {
                    edit.note = try c.print("{s}; take `{s}` with `own` in the signature, since `push` takes ownership", .{ edit.note, local.name });
                }
            }
        }
        try c.reportFix(m.name.start, "unknown-function", message, try c.fixIf(edit.note.len == 0, edit));
    } else {
        const call = if (peek) ".peek()" else if (pop) "->pop()" else "->push(x)";
        try c.report(m.name.start, "unknown-function", message, try c.print("write `{s}{s}`", .{ x, call }));
    }
    return true;
}

/// The fix for `name`, another language's name for a function of `List`, `Map`,
/// `Set` or `std::HandleMap`, called on `object`, a list, a map, a set or a handle map, in
/// `call`, or with none, on the type; null for any other.
pub fn listHabit(c: *Checker, s: u32, object: *const ast.Expr, name: []const u8, call: ?*const ast.Expr) !?Checker.Fix {
    const on_type = call == null;
    // Every container empties with `clear`, which keeps the room, and frees it by being
    // made anew.
    const clear_names = [_][]const u8{ "reset", "drain", "remove_all", "removeAll", "clear_retaining_capacity", "clearRetainingCapacity" };
    const free_names = [_][]const u8{ "clear_and_free", "clearAndFree" };
    const map_habits = [_]Habit{
        .{ .names = &.{ "length", "size", "count" }, .fix = "the number of entries is `{s}.len()`" },
        .{ .names = &.{ "insert", "set", "add", "store" }, .fix = "a key is given a value with `{s}->put(key, value)`" },
        .{ .names = &.{ "get_mut", "entry" }, .fix = "`{s}.at(key)` reads the value of a key that has one, and `{s}->at(key)` changes it in place, each panicking for a key with none; `{s}->get(key)` gives an optional place, and only `put` inserts" },
        .{ .names = &.{ "contains_key", "containsKey", "has", "has_key" }, .fix = "write `{s}.contains(key)`", .code = "{s}.contains({a})" },
        .{ .names = &.{ "delete", "erase", "del", "pop", "take" }, .fix = "`{s}->remove(key)` takes the entry of a key out, and gives back its value, or null" },
        .{ .names = &.{ "keys", "values", "items", "iter" }, .fix = "`for e in {s}.entries() {` reads each entry in place, its key `e.key` and its value `e.value`" },
        .{ .names = &.{ "is_empty", "empty" }, .fix = "write `{s}.len() == 0`", .code = "{s}.len() == 0" },
        .{ .names = &.{ "with_capacity", "init", "create" }, .fix = "a map is made with `.new()`, which allocates nothing, then `{s}->reserve(n)` makes room for `n` entries" },
        .{ .names = &clear_names, .fix = "`{s}->clear()` drops every entry and keeps the room" },
        .{ .names = &free_names, .fix = "`{s} = {t}.new()` drops every entry and frees the room; `{s}->clear()` drops them and keeps it" },
    };
    if (c.table.list.mapOf(Type.ofNamed(s)) != null) return habitFix(c, &map_habits, s, if (on_type) "m" else c.source(object), name, call);
    // `add` is the word of Java, C#, Python, JavaScript and Kotlin; `insert` Rust's and C++'s.
    const set_habits = [_]Habit{
        .{ .names = &.{ "length", "size", "count" }, .fix = "the number of items is `{s}.len()`" },
        .{ .names = &.{ "insert", "push", "put", "emplace" }, .fix = "an item is added with `{s}->add(x)`" },
        .{ .names = &.{ "has", "includes", "contains_key" }, .fix = "write `{s}.contains(x)`", .code = "{s}.contains({a})" },
        .{ .names = &.{ "delete", "erase", "discard", "take" }, .fix = "`{s}->remove(x)` takes the item equal to `x` out, and gives it back, or null" },
        .{ .names = &.{ "values", "iter", "keys" }, .fix = "`for x in {s}.items() {` reads each item in place" },
        .{ .names = &.{ "is_empty", "empty" }, .fix = "write `{s}.len() == 0`", .code = "{s}.len() == 0" },
        .{ .names = &.{ "with_capacity", "init", "create" }, .fix = "a set is made with `.new()`, which allocates nothing, then `{s}->reserve(n)` makes room for `n` items" },
        .{ .names = &clear_names, .fix = "`{s}->clear()` drops every item and keeps the room" },
        .{ .names = &free_names, .fix = "`{s} = {t}.new()` drops every item and frees the room; `{s}->clear()` drops them and keeps it" },
    };
    if (c.table.list.setOf(Type.ofNamed(s)) != null) return habitFix(c, &set_habits, s, if (on_type) "s" else c.source(object), name, call);
    // `free` is the manual-memory word, which a handle map calls `remove`; `put` is `Map`'s,
    // whose caller picks the key.
    const handle_map_habits = [_]Habit{
        .{ .names = &.{ "length", "size", "count" }, .fix = "the number of values is `{s}.len()`" },
        .{ .names = &.{ "put", "insert", "push", "alloc", "create", "emplace" }, .fix = "a value is put in with `{s}->add(x)`, which gives its handle" },
        .{ .names = &.{ "free", "delete", "erase", "release", "destroy", "dealloc", "take" }, .fix = "`{s}->remove(h)` takes the value of a handle out, and gives it back; the handle is stale after" },
        .{ .names = &.{ "deref", "lookup", "value" }, .fix = "`{s}.at(h)` reads the value of a handle, and panics for a stale one, `{s}->at(h)` changes it; `{s}.get(h)` gives an optional" },
        .{ .names = &.{ "contains_key", "containsKey", "has", "is_valid", "valid", "alive" }, .fix = "write `{s}.contains(h)`, true while the value of `h` is in the handle map", .code = "{s}.contains({a})", .note = ", true while the value of the handle is in the handle map" },
        .{ .names = &.{ "is_empty", "empty" }, .fix = "write `{s}.len() == 0`", .code = "{s}.len() == 0" },
        .{ .names = &.{ "with_capacity", "init" }, .fix = "a handle map is made with `.new()`, which allocates nothing, then `{s}->reserve(n)` makes room for `n` values" },
        .{ .names = &clear_names, .fix = "`{s}->clear()` drops every value and keeps the room; every handle given before is stale" },
        .{ .names = &free_names, .fix = "`{s} = {t}.new()` drops every value and frees the room; `{s}->clear()` drops them and keeps it" },
    };
    if (c.table.list.handleMapOf(Type.ofNamed(s)) != null) return habitFix(c, &handle_map_habits, s, if (on_type) "m" else c.source(object), name, call);
    if (c.table.list.listOf(Type.ofNamed(s)) == null) return null;
    const x = if (on_type) "xs" else c.source(object);
    if (try sliceHabit(c, s, x, name, call, null)) |fix| return fix;
    if (c.table.list.isSlice(Type.ofNamed(s))) {
        const slice_habits = [_]Habit{
            .{ .names = &.{ "length", "size", "count" }, .fix = "the number of items is `{s}.len()`" },
            .{ .names = &.{ "at", "item" }, .fix = "item `i` is `{s}[i]`, which panics past the end; `{s}.get(i)` gives an optional, null past the end" },
            .{ .names = &.{ "is_empty", "empty" }, .fix = "write `{s}.len() == 0`", .code = "{s}.len() == 0" },
            .{ .names = &.{ "push", "pop", "pop_first", "append", "add", "insert", "remove", "extend", "clear", "truncate", "insert_at", "remove_at", "keep_where", "retain" }, .fix = "a slice views a run of items another value holds, so it can't grow or shrink: change the `List` it views, or `{s}.clone()`, a list of its own" },
            .{ .names = &.{ "to_vec", "to_list", "to_owned", "collect" }, .fix = "a list of a clone of each item is `{s}.clone()`" },
            .{ .names = &.{ "slice", "sub", "subslice", "range" }, .fix = "a part of it is `{s}[a..<b]`" },
        };
        return habitFix(c, &slice_habits, s, x, name, call);
    }
    for ([_][]const u8{ "of", "list_of", "listOf" }) |n| if (std.mem.eql(u8, n, name)) {
        return .{ .text = try c.print("a list of items is made by `from`, which moves the items of an array in: `{s}.from([a, b])`", .{try c.named(c.table.types()[s])}) };
    };
    if (try shortenHabit(c, x, name, call)) |fix| return fix;
    const list_habits = [_]Habit{
        .{ .names = &.{ "length", "size", "count" }, .fix = "the number of items is `{s}.len()`" },
        .{ .names = &.{ "add", "push_back", "add_last" }, .fix = "an item is added at the end with `{s}->push(x)`" },
        .{ .names = &.{ "extend", "extend_from_slice", "appendSlice", "add_all", "addAll", "push_all" }, .fix = "the items of an array, a list or a slice are added at the end with `{s}->append(items)`: a list given whole is consumed, and a view of other than primitives is given as `.clone()`" },
        .{ .names = &.{ "at", "item" }, .fix = "item `i` is `{s}[i]`, which panics past the end; `{s}.get(i)` gives an optional, null past the end" },
        .{ .names = &.{ "is_empty", "empty" }, .fix = "write `{s}.len() == 0`", .code = "{s}.len() == 0" },
        .{ .names = &.{ "with_capacity", "init", "create" }, .fix = "a list is made with `.new()`, which allocates nothing, then `{s}->reserve(n)` makes room for `n` items" },
        .{ .names = &.{ "popleft", "shift", "pop_front", "poll" }, .fix = "the first item is taken out with `{s}->pop_first()`, which gives an optional", .code = "{s}->pop_first()", .note = ", which gives back the first item, null when the list is empty" },
        .{ .names = &.{ "pop_back", "remove_last" }, .fix = "the last item is taken out with `{s}->pop()`, which gives an optional" },
        .{ .names = &.{ "set", "replace" }, .fix = "item `i` is assigned with `{s}[i] = x`; `mem::replace(mut {s}[i], x)` gives back the old one" },
        .{ .names = &.{ "sort_by_key", "sorted", "sort_unstable", "sort_unstable_by", "stable_sort" }, .fix = "sort in place with `{s}->sort_by(less)`, passing a function that returns true when its first item comes before its second" },
        .{ .names = &clear_names, .fix = "`{s}->clear()` drops every item and keeps the room" },
        .{ .names = &free_names, .fix = "`{s} = {t}.new()` drops every item and frees the room; `{s}->clear()` drops them and keeps it" },
    };
    return habitFix(c, &list_habits, s, x, name, call);
}

/// The fix for `name`, another language's call on a list, an array or a slice, `x`, whose
/// functions are those of `s`, in `call` (null on the type). `array` is `x`'s type when it
/// is an array. Null when the name is none of these habits.
pub fn sliceHabit(c: *Checker, s: u32, x: []const u8, name: []const u8, call: ?*const ast.Expr, array: ?Type) !?Checker.Fix {
    if (call != null and isOneOf(name, &binary_search_names)) return .{ .text = try binarySearchFix(c, x, name) };
    return try endHabit(c, s, x, name, call) orelse try copyHabit(c, x, name, call, array);
}

/// Free or qualified searches, including Go's `sort.Search(n, f)`: give a test of the
/// item in the sorted run itself, not a test of an index with a separately passed length.
fn binarySearchCall(c: *Checker, s: habits.Shape) habits.Error!bool {
    var x: ?[]const u8 = null;
    for (s.args, 0..) |arg, i| {
        const t = try c.argAloneType(arg);
        if (i == 0 and c.table.list.itemsOf(t) != null and stripParens(arg).kind == .name) x = c.source(stripParens(arg));
    }
    try c.report(s.missingAt(), "unknown-function", try s.missing(c), try binarySearchFix(c, x, s.name));
    return true;
}

/// Words, not a rewrite: the test's direction and whether to check for an exact match
/// depend on what the caller is searching for (design/collections.md, The standard library).
fn binarySearchFix(c: *Checker, receiver: ?[]const u8, name: []const u8) ![]const u8 {
    const call = if (receiver) |x| try c.print("`{s}.binary_search(passes)`", .{x}) else "`binary_search` on the sorted run";
    const lookup = isOneOf(name, &.{ "BinarySearch", "binarySearch", "search_sorted" });
    const hint = if (lookup or isOneOf(name, &.{ "lower_bound", "bisect_left" }))
        " For a lower bound, test `item >= key`."
    else if (isOneOf(name, &.{ "upper_bound", "bisect", "bisect_right" }))
        " For an upper bound, test `item > key`."
    else if (std.mem.eql(u8, name, "partition_point"))
        " If the old test passes the prefix (as in Rust), negate it."
    else
        " Test the item, not its index, and don't pass the length.";
    const exact = if (lookup)
        " For an exact lookup, check that the position is in range and the item matches."
    else
        "";
    return c.print("use {s}. Pass a test of one item: false before the bound, true from there onward.{s} The result is the first passing position, or the run's length if none pass.{s}", .{ call, hint, exact });
}

/// A key given in place of the test need not be ordered by `>=` or `>` itself.
fn binarySearchArgFix(c: *Checker, e: *const ast.Expr) ![]const u8 {
    return c.print("pass a function to `{s}.binary_search` that compares an item or a field to the key, returning false before the bound and true from there onward", .{c.source(e.kind.method_call.object)});
}

/// The fix for `name`, another language's reversed or filtered copy of `x`, in `call` (null
/// on the type), of type `array` when an array: `reversed()`, `rev()` and `Reverse()` as a
/// statement are `->reverse()`, which reverses in place, and as a value a copy, then reversed;
/// `filter` a list of a clone of each item, then `keep_where`, which an array hasn't (a
/// list's own `filter` is `listEdit`'s; see `changedCopy`). Null for any other name.
pub fn copyHabit(c: *Checker, x: []const u8, name: []const u8, call: ?*const ast.Expr, array: ?Type) !?Checker.Fix {
    if (isOneOf(name, &.{ "reversed", "rev", "Reverse" })) {
        const alone = if (call) |e| (if (c.statement.alone) |l| l.e == e and !l.ret else false) else false;
        if (alone and call.?.kind.method_call.args.len == 0) return try c.fixOf(.{ .start = call.?.start, .end = call.?.end, .text = try c.print("{s}->reverse()", .{x}), .note = ", which reverses the items in place" });
        const in_place = try c.print("`{s}->reverse()` reverses the items in place and gives nothing back", .{x});
        return .{ .text = if (try changedCopy(c, x, array, .reverse)) |copy| try c.print("{s}: {s}", .{ in_place, copy }) else in_place };
    }
    if (std.mem.eql(u8, name, "filter")) return .{ .text = try c.print("{s}, which keeps them in place and drops the rest", .{(try changedCopy(c, x, array, .keep)).?}) };
    return null;
}

/// Reports a checked sort statement whose comparator only spells the item's order.
pub fn redundantSortComparator(c: *Checker, e: *const ast.Expr, call: C.Call) !bool {
    if (!naturalSortComparator(c, e, call)) return false;
    const method = e.kind.method_call;
    try c.reportEdit(method.args[0].start, "sort-natural-order", "`sort_by` is for a custom order, and this comparator repeats the item's `std::Order`", .{
        .start = method.name.start,
        .end = e.end,
        .text = "sort()",
        .lead = "replace the method and its argument with ",
    });
    return true;
}

fn naturalSortComparator(c: *Checker, e: *const ast.Expr, call: C.Call) bool {
    if (call.through != null or e.kind != .method_call) return false;
    const sig = c.table.sigs[call.func];
    if (!sig.src.in_std or !std.mem.eql(u8, sig.name, "[]T.sort_by")) return false;
    const arg = stripParens(e.kind.method_call.args[0]);
    if (arg.kind != .anon) return false;
    const a = arg.kind.anon;
    if (a.reported != null or a.params.len != 2 or a.body.stmts.len != 1) return false;
    const result = switch (a.body.stmts[0]) {
        .ret => |r| stripParens(r.value orelse return false),
        else => return false,
    };
    if (result.kind != .binary) return false;
    const cmp = result.kind.binary;
    const lhs = stripParens(cmp.lhs);
    const rhs = stripParens(cmp.rhs);
    if (lhs.kind != .name or rhs.kind != .name) return false;
    const first, const second = switch (cmp.op) {
        .lt => .{ lhs.kind.name, rhs.kind.name },
        .gt => .{ rhs.kind.name, lhs.kind.name },
        else => return false,
    };
    return std.mem.eql(u8, first, a.params[0].name.text) and
        std.mem.eql(u8, second, a.params[1].name.text) and c.table.list.ordered(call.type_args[0]);
}

/// A change of a list, an array or a slice in place, which gives nothing back.
const Change = enum { reverse, sort, sort_by, keep };

/// How a copy of `x`, of type `array` when an array, is changed as `change` changes it in
/// place: a copy, then changed. A copy is `.clone()`, an array's its own (`copyOf`: plain
/// data copied without a word); for `keep_where`, a list's, which an array's isn't. Null
/// where the items have no copy.
fn changedCopy(c: *Checker, x: []const u8, array: ?Type, change: Change) !?[]const u8 {
    const copy = if (change == .keep)
        try c.print("{s}{s}.clone()", .{ x, if (array != null) "[0..]" else "" })
    else if (array) |t|
        try c.copyOf(x, t) orelse return null
    else
        try c.print("{s}.clone()", .{x});
    return switch (change) {
        .reverse => try c.print("a reversed copy is `var copy = {s}`, then `copy->reverse()`", .{copy}),
        .sort => try c.print("a sorted copy is `var sorted = {s}`, then `sorted->sort()`", .{copy}),
        .sort_by => try c.print("a sorted copy is `var sorted = {s}`, then `sorted->sort_by(less)` with the same comparator", .{copy}),
        .keep => try c.print("a list of the items a test passes is `var kept = {s}`, then `kept->keep_where(test)`", .{copy}),
    };
}

/// `e`, a call of `std`'s `[]T.reverse`, `[]T.sort`, `[]T.sort_by` or `List<T>.keep_where`, checked as
/// `call`, as a value: each changes the items in place and gives nothing back, so the value
/// meant is a copy, then changed (`changedCopy`). Returns whether `e` is one, reported.
pub fn inPlaceValue(c: *Checker, e: *const ast.Expr, call: C.Call) !bool {
    if (call.through != null or e.kind != .method_call) return false;
    const sig = c.table.sigs[call.func];
    if (!sig.src.in_std) return false;
    const change: Change = if (std.mem.eql(u8, sig.name, "[]T.reverse"))
        .reverse
    else if (std.mem.eql(u8, sig.name, "[]T.sort"))
        .sort
    else if (std.mem.eql(u8, sig.name, "[]T.sort_by"))
        .sort_by
    else if (std.mem.eql(u8, sig.name, "List<T>.keep_where"))
        .keep
    else
        return false;
    const x = c.source(e.kind.method_call.object);
    // A `mut` slice of an array is a copy of the view of its items, borrowed.
    const receiver = if (call.args[0].kind == .borrowed_slice) call.args[0].kind.borrowed_slice else call.args[0];
    const array: ?Type = if (receiver.kind == .array_slice) receiver.kind.array_slice.type else null;
    const what = switch (change) {
        .reverse => try c.print("`{s}->reverse()` reverses the items in place", .{x}),
        .sort => try c.print("`{s}->sort()` sorts the items in place", .{x}),
        .sort_by => try c.print("`{s}->sort_by(less)` sorts the items in place", .{x}),
        .keep => try c.print("`{s}->keep_where(test)` keeps the items the test passes, in place, drops the rest", .{x}),
    };
    const repair: Change = if (change == .sort_by and naturalSortComparator(c, e, call)) .sort else change;
    const line = if (repair != change) try c.print("use `{s}->sort()` on a line of its own", .{x}) else "call it on a line of its own";
    const fix = if (try changedCopy(c, x, array, repair)) |copy| try c.print("{s}; {s}", .{ line, copy }) else line;
    try c.report(e.start, "no-value", try c.print("{s} and gives nothing back, so its call has no value", .{what}), fix);
    return true;
}

/// The fix for `name`, another language's read of the first or the last item, called on `x`,
/// a list, an array or a slice, whose functions are those of `s`, in `call` (null on the
/// type): the last item is `get_last()`, as is `at(-1)` (or `item(-1)`), a literal -1, and
/// the first `get(0)` (design/collections.md, The standard library). Null for any other name,
/// and for `at` given other than a literal -1, which keeps the fix of `xs[i]`.
pub fn endHabit(c: *Checker, s: u32, x: []const u8, name: []const u8, call: ?*const ast.Expr) !?Checker.Fix {
    const last_note = ", which gives the last item, or null where there is none";
    if (isOneOf(name, &.{ "at", "item" })) {
        const e = call orelse return null;
        const args = e.kind.method_call.args;
        if (args.len != 1 or literalValue(args[0]) != -1) return null;
        return try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}.get_last()", .{x}), .note = last_note });
    }
    // A `_mut` read is there to change the item, which the view `get` gives can't: words
    // that name the item in place, not an edit that leads to a second error.
    const end_habits = [_]Habit{
        .{ .names = &.{ "last", "peek", "back" }, .fix = "the last item, or null where there is none, is `{s}.get_last()`", .code = "{s}.get_last()", .note = last_note },
        .{ .names = &.{ "first", "get_first", "front" }, .fix = "the first item, or null where there is none, is `{s}.get(0)`", .code = "{s}.get(0)", .note = ", which gives the first item, or null where there is none" },
        .{ .names = &.{ "last_mut", "get_last_mut" }, .fix = "the last item is changed in place as `{s}[{s}.len() - 1]`, after a check of the length; `{s}.get_last()` reads it, or null where there is none" },
        .{ .names = &.{"first_mut"}, .fix = "the first item is changed in place as `{s}[0]`, after a check of the length; `{s}.get(0)` reads it, or null where there is none" },
    };
    return habitFix(c, &end_habits, s, x, name, call);
}

/// The fix for `name`, another language's way to shorten a list, called on `x` in `call`
/// (null on the type): `truncate(n)` and its kin keep the first `n`, which `keep_first(n)`
/// does, and given a literal 0 none, which `clear()` does; `remove_first`, `take`, `splice`
/// and `RemoveRange` keep or drop a run that differs by language, so their fix names both
/// functions. Null for any other name, and for `resize` given other than one value, which
/// may grow the list.
fn shortenHabit(c: *Checker, x: []const u8, name: []const u8, call: ?*const ast.Expr) !?Checker.Fix {
    const both = try c.print("`{s}->keep_first(n)` keeps the first `n` items and drops the rest, and `{s}->drop_first(n)` drops the first `n` and advances the start without moving the rest; the run from `a` up to `b` is kept by two lines, `{s}->keep_first(b)`, then `{s}->drop_first(a)`", .{ x, x, x, x });
    for ([_][]const u8{ "remove_first", "take", "splice", "RemoveRange", "removeRange" }) |n| if (std.mem.eql(u8, n, name)) return .{ .text = both };
    for ([_][]const u8{ "truncate", "shorten_to", "resize", "set_len", "shrinkRetainingCapacity" }) |n| if (std.mem.eql(u8, n, name)) {
        const e = call orelse return .{ .text = both };
        const args = e.kind.method_call.args;
        if (args.len != 1) return if (std.mem.eql(u8, name, "resize")) null else .{ .text = both };
        if (literalValue(args[0]) == 0) return try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}->clear()", .{x}), .note = ", which drops every item and keeps the room" });
        const n_text = c.source(args[0]);
        // Rust's `truncate` past the length does nothing, and `keep_first` panics.
        return try c.fixOf(.{ .start = e.start, .end = e.end, .text = try c.print("{s}->keep_first({s})", .{ x, n_text }), .note = try c.print(", which drops the items from `{s}` on and keeps the room; `keep_first` panics where `{s}` is past the length, so test `{s}.len() > {s}` first if it may be", .{ n_text, n_text, x, n_text }) });
    };
    return null;
}

/// The fix of `xs = xs[a..<b]`, Go's reslice, `target = value`, where both sides name one
/// place, a list: the list keeps the run in place, with `keep_first(b)` where `a` is left
/// out or 0, `drop_first(a)` where `b` is left out, else both, in two lines. Null for any
/// other value, which keeps the fix of an owner, `.clone()`.
pub fn resliceFix(c: *Checker, target: *const ast.Expr, value: *const ast.Expr) !?Checker.Fix {
    const v = stripParens(value);
    if (v.kind != .slice) return null;
    const s = v.kind.slice;
    if (!isPlace(target) or !std.mem.eql(u8, c.source(stripParens(target)), c.source(stripParens(s.object)))) return null;
    const x = c.source(stripParens(target));
    const from: ?[]const u8 = if (s.start) |a| (if (literalValue(a) == 0) null else c.source(a)) else null;
    const to: ?[]const u8 = if (s.end) |b| (if (s.inclusive) try c.print("{s} + 1", .{c.source(b)}) else c.source(b)) else null;
    const lead = "a list is shortened in place, not by a slice of itself: write ";
    // Keeping none is `clear`'s (`keepNone`).
    if (s.end) |b| if (from == null and !s.inclusive and literalValue(b) == 0) return try c.fixOf(.{ .start = target.start, .end = value.end, .text = try c.print("{s}->clear()", .{x}), .lead = lead, .note = ", which drops every item and keeps the room" });
    if (to) |b| {
        if (from) |a| return .{ .text = try c.print("a list is shortened in place, not by a slice of itself: write two lines, `{s}->keep_first({s})`, then `{s}->drop_first({s})`, which keep the items from `{s}` up to `{s}`", .{ x, b, x, a, a, b }) };
        return try c.fixOf(.{ .start = target.start, .end = value.end, .text = try c.print("{s}->keep_first({s})", .{ x, b }), .lead = lead, .note = try c.print(", which drops the items from `{s}` on and keeps the room", .{b}) });
    }
    const a = from orelse return null;
    return try c.fixOf(.{ .start = target.start, .end = value.end, .text = try c.print("{s}->drop_first({s})", .{ x, a }), .lead = lead, .note = try c.print(", which drops the items before `{s}` and advances the start without moving the rest", .{a}) });
}

pub const args_rows = [_]habits.ArgsRow{
    .{ .functions = &.{"List<T>.keep_first"}, .handler = keepNone },
    .{ .functions = &.{ "[]T.get", "String.get" }, .handler = getItem },
    .{ .functions = &.{"[]T.get_last"}, .handler = lastByte },
    .{ .functions = &.{"List<T>.pop"}, .handler = popAt },
    .{ .functions = &.{ "[]T.starts_with", "[]T.ends_with" }, .handler = emptyRun },
    .{ .functions = &.{ "[]T.index_of", "[]T.contains" }, .handler = searchArg },
    .{ .functions = &.{"[]T.binary_search"}, .handler = binarySearchLiteral },
};

/// A contextual literal fails before `searchArgFix` sees a typed argument.
fn binarySearchLiteral(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call or a.args.len != 1) return false;
    const arg = stripParens(a.args[0]);
    const what = switch (arg.kind) {
        .null => "`null`",
        .array_lit => "an array literal",
        else => if (needsContext(arg)) "a number" else return false,
    };
    _ = try c.expr(arg, .err);
    try c.report(arg.start, "type-mismatch", try c.print("`[]T.binary_search` takes a test of one item, not {s}", .{what}), try binarySearchArgFix(c, a.e));
    return true;
}

/// `xs.index_of(fn(x: u32) bool { … })`, a test where an item is taken, whose search is
/// `index_where`; `bytes.contains("ab")`, a part of a `[]u8`, which a `String` searches for
/// (see `searchFix`).
fn searchArg(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call or a.args.len != 1) return false;
    const item = c.table.list.listOf((a.receiver orelse return false).type) orelse return false;
    const kind = stripParens(a.args[0]).kind;
    if (kind != .anon and !(item.item == .u8 and kind == .string)) return false;
    const types = [_]Type{try c.argAloneType(a.args[0])};
    const position = std.mem.eql(u8, a.sig.short, "index_of");
    const why = if (kind == .anon)
        (if (position) "the position of the first item a test passes is `index_where`" else "whether any item passes a test is `index_where(test) != null`")
    else
        "a part of the bytes is searched for in a `String`";
    try c.reportFix(a.args[0].start, "type-mismatch", try c.print("`{s}` takes an item, {f}, and this is {s}: {s}", .{ a.sig.name, diag.an(try c.tn(item.item)), if (kind == .anon) "a test" else "a `String`", why }), try searchFix(c, c.source(a.e.kind.method_call.object), if (position) "indexOf" else "includes", a.e, a.args, &types, item.item));
    return true;
}

/// The fix of `arg`, of type `t`, given to `e`, a call of `sig` that takes `want`: a function
/// given to a `[]T`'s `index_of` or `contains` is a test, which `index_where` takes (see
/// `searchFix`); an item given to `starts_with` or `ends_with` the run of it alone, `[x]`;
/// a value given to `binary_search` needs a test instead. Null for any other.
pub fn searchArgFix(c: *Checker, e: *const ast.Expr, sig: Signature, arg: *const ast.Expr, t: Type, want: Type) !?Checker.Fix {
    if (!sig.src.in_std or e.kind != .method_call) return null;
    if (std.mem.eql(u8, sig.name, "[]T.binary_search") and c.table.list.funcOf(t) == null) {
        return .{ .text = try binarySearchArgFix(c, e) };
    }
    if (isOneOf(sig.name, &.{ "[]T.index_of", "[]T.contains" }) and c.table.list.funcOf(t) != null) {
        const position = std.mem.eql(u8, sig.short, "index_of");
        return try searchFix(c, c.source(e.kind.method_call.object), if (position) "indexOf" else "includes", e, &.{arg}, &.{t}, want);
    }
    if (isOneOf(sig.name, &.{ "[]T.starts_with", "[]T.ends_with" }) and c.table.list.sliceItem(want) == t) return try oneRun(c, arg);
    return null;
}

/// The fix of `arg`, an item given where a run is taken: the run of it alone.
fn oneRun(c: *Checker, arg: *const ast.Expr) !Checker.Fix {
    return c.fixOf(.{ .start = arg.start, .end = arg.end, .text = try c.print("[{s}]", .{c.source(arg)}), .note = ", a run of one item" });
}

/// `xs.starts_with([])`, an empty literal for a run, which panics, as a string's empty part
/// `""` does (design/collections.md, The standard library); `xs.starts_with(1)`, a literal item,
/// the run of it alone (`searchArgFix` has an item of a type).
fn emptyRun(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call or a.args.len != 1) return false;
    const arg = stripParens(a.args[0]);
    const item = (c.table.list.listOf((a.receiver orelse return false).type) orelse return false).item;
    // Only a literal the item type holds: `[1.5]` of `u32`s is a second error.
    const literal = switch (arg.kind) {
        .int => item.isFloat() or (item.isInt() and literalValue(arg).? >= item.min() and literalValue(arg).? <= item.max()),
        .float => item.isFloat(),
        .char => item == .u8,
        .string => item == .string,
        else => false,
    };
    if (literal) {
        try c.reportFix(arg.start, "type-mismatch", try c.print("`{s}` takes a run of items, {f}, and `{s}` is one item", .{ a.sig.name, diag.an(try c.tn(try c.table.list.slice(item))), c.source(arg) }), try oneRun(c, a.args[0]));
        return true;
    }
    if (arg.kind != .array_lit or arg.kind.array_lit.len > 0) return false;
    const x = c.source(a.e.kind.method_call.object);
    try c.report(arg.start, "empty-part", try c.print("`{s}` takes a run of one item or more, and `[]` is empty: an empty run means something different in each language", .{a.sig.name}), try c.print("give it a run of one item or more, as `{s}.{s}([x])`", .{ x, a.sig.short }));
    return true;
}

/// `arg`, of type `t`, as a position, a `usize`, where it can be one: as written where it is
/// a `usize` or an integer literal of no type, not negative; `usize(i)` where an integer of
/// another type. Null for any other, as `'a'`, a byte.
fn positionText(c: *Checker, arg: *const ast.Expr, t: Type) !?[]const u8 {
    const e = stripParens(arg);
    if (e.kind == .int) return if (e.kind.int.negative) null else c.source(arg);
    if (t == .usize) return c.source(arg);
    if (!t.isInt() or e.kind == .char) return null;
    return try c.print("usize({s})", .{c.source(arg)});
}

/// `xs.pop(i)`, Python's, given a position: the item there is taken out by `remove_at(i)`,
/// which gives it back; `pop(0)` is `pop_first()` and `pop(-1)` is `pop()`
/// (design/collections.md, The standard library).
fn popAt(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call or a.args.len != 1) return false;
    const t = (try c.argsAlone(a.args)).types[0];
    const x = c.source(a.e.kind.method_call.object);
    const i = c.source(a.args[0]);
    if (stripParens(a.args[0]).kind == .int and literalValue(a.args[0]) == 0) {
        try c.reportEdit(a.e.start, "argument-count", try c.print("`{s}->pop()` takes no arguments and removes the last item", .{x}), .{ .start = a.e.start, .end = a.e.end, .text = try c.print("{s}->pop_first()", .{x}), .note = ", which gives back the first item, null when the list is empty" });
        return true;
    }
    const message = try c.print("`{s}->pop()` takes out the last item and is given nothing: the item at a position is taken out by `remove_at`", .{x});
    const at = try positionText(c, a.args[0], t) orelse {
        const last = (literalValue(a.args[0]) orelse 0) == -1;
        try c.report(a.e.start, "argument-count", message, if (last) try c.print("the last item is `{s}->pop()`, an optional, null when the list is empty", .{x}) else try c.print("`{s}->remove_at(i)` takes out the item at position `i`, a `usize`, and gives it back", .{x}));
        return true;
    };
    try c.reportEdit(a.e.start, "argument-count", message, .{ .start = a.e.start, .end = a.e.end, .text = try c.print("{s}->remove_at({s})", .{ x, at }), .note = try c.print(", which gives back the item at position `{s}`, not an optional, and panics past the end", .{i}) });
    return true;
}

/// Keep the empty-case fix ahead of the redundancy fix for `s.bytes().get(s.len() - 1)`.
fn getItem(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call or a.e.kind.method_call.arrow or a.args.len != 1) return false;
    const receiver = a.receiver orelse return false;
    if (try getLast(c, a, receiver)) return true;
    if (receiver.kind != .str_bytes) return false;
    _ = try c.argsAlone(a.args);
    return strings.byteRead(c, a.e, a.e.kind.method_call.object, receiver);
}

/// `s.bytes().get_last()`: a string's last byte is `s.get_last()`.
fn lastByte(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call or a.e.kind.method_call.arrow) return false;
    const receiver = a.receiver orelse return false;
    return strings.byteRead(c, a.e, a.e.kind.method_call.object, receiver);
}

/// `xs.get(xs.len() - 1)`, both `xs` naming the same place, looks like it handles the empty
/// case, but `0 - 1` panics first. `get_last()` gives null when there is no item.
fn getLast(c: *Checker, a: habits.Args, receiver: *const C.Expr) habits.Error!bool {
    const call = a.e.kind.method_call;
    const arg = stripParens(a.args[0]);
    if (arg.kind != .binary or arg.kind.binary.op != .sub or literalValue(arg.kind.binary.rhs) != 1) return false;
    const len = stripParens(arg.kind.binary.lhs);
    if (len.kind != .method_call or len.kind.method_call.arrow or len.kind.method_call.args.len != 0 or !std.mem.eql(u8, len.kind.method_call.name.text, "len")) return false;
    const of_bytes = receiver.kind == .str_bytes;
    const object = if (of_bytes) strings.stringOfBytes(call.object) orelse return false else call.object;
    const counted = stripParens(len.kind.method_call.object);
    const counted_place = if (of_bytes) strings.stringOfBytes(counted) orelse counted else counted;
    if (!isPlace(object) or !std.mem.eql(u8, c.source(stripParens(object)), c.source(stripParens(counted_place)))) return false;
    _ = try c.argsAlone(a.args);
    const x = c.source(object);
    const last = if (of_bytes or receiver.type == .string) "byte" else "item";
    try c.reportEdit(a.e.start, "get-last", try c.print("`{s}` looks as if it gives null where `{s}` is empty, but there `{s}.len() - 1` is `0 - 1`, which panics first: the last {s}, or null where there is none, is `get_last`", .{ c.source(a.e), x, x, last }), .of(a.e, try c.print("{s}.get_last()", .{x})));
    return true;
}

/// `xs->keep_first(0)`, a literal 0: keeping none is `clear()`, every container's name for
/// it (design/collections.md, The standard library).
fn keepNone(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.e.kind != .method_call or a.args.len != 1 or literalValue(a.args[0]) != 0) return false;
    const x = c.source(a.e.kind.method_call.object);
    try c.reportEdit(a.e.start, "keep-none", try c.print("`{s}->keep_first(0)` keeps none of the items: a list is emptied by `clear`", .{x}), .{ .start = a.e.start, .end = a.e.end, .text = try c.print("{s}->clear()", .{x}), .note = ", which drops every item and keeps the room" });
    return true;
}

/// Rust's `*m.entry(k).or_insert(d) += x`, `a`, with `m` a `Map`: a value changes in
/// place by its key, and only `put` inserts (design/collections.md, The standard library), as in the count
/// `let n = mut m->get(k)`, `put` where it is null, `n.* += x` where it isn't; with `=`,
/// `put` alone.
/// False for another target, its errors not reported.
pub fn entryAssign(c: *Checker, a: ast.Assign) !bool {
    var place = stripParens(a.target);
    if (place.kind == .unary and place.kind.unary.op == .deref) place = stripParens(place.kind.unary.operand);
    if (place.kind != .method_call) return false;
    const insert = place.kind.method_call;
    if (!std.mem.eql(u8, insert.name.text, "or_insert") or insert.args.len != 1) return false;
    const inner = stripParens(insert.object);
    if (inner.kind != .method_call) return false;
    const entry = inner.kind.method_call;
    if (!std.mem.eql(u8, entry.name.text, "entry") or entry.args.len != 1) return false;
    const t = try c.argAloneType(entry.object);
    // The map's own error is reported.
    if (t == .err) return true;
    if (c.table.list.mapOf(t) == null) return false;
    const key_type = try c.argAloneType(entry.args[0]);
    try c.argAlone(insert.args[0]);
    const value_type = try c.argAloneType(a.value);
    const m = c.source(entry.object);
    const k = c.source(entry.args[0]);
    const key = (if (key_type == .err) null else try c.copyOf(k, key_type)) orelse k;
    const d = c.source(insert.args[0]);
    const x = c.source(a.value);
    // `put` takes the value: a place is given with `own`.
    const given = try c.givenText(a.value, value_type);
    const message = "a `Map` has no `entry`: a value changes in place by its key, `m->at(key)` or `m->get(key)`, and only `put` inserts one";
    const op = a.op orelse {
        try c.reportEdit(a.target.start, "assign-target", message, .{ .start = a.target.start, .end = a.value.end, .text = try c.print("{s}->put({s}, {s})", .{ m, key, given }), .note = ", which keeps a key that has an entry, with the new value" });
        return true;
    };
    const first = if (op == .add and literalValue(insert.args[0]) == 0) given else try c.print("{s} {s} {s}", .{ d, op.symbol(), x });
    try c.report(a.target.start, "assign-target", message, try c.print("look the key up once: `let n = mut {s}->get({s})`, then `{s}->put({s}, {s})` where `n == null`, and `n.* {s}= {s}` where it isn't", .{ m, k, m, key, first, op.symbol(), x }));
    return true;
}
