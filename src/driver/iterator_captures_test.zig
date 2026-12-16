//! Check the capture list after checking a package that can reach the standard library.
const std = @import("std");
const Uses = @import("../checked.zig").Iterate.Uses;

const Expected = struct { name: []const u8, uses: Uses };

fn expectCaptures(source: []const u8, checks: []const struct { name: []const u8, captures: []const Expected, container: enum { root, range, group } = .root }) !void {
    const checker = @import("../checker.zig");
    const parser = @import("../parser.zig");
    const diag = @import("../diag.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const std_units = @import("std_units.zig");
    const src = try diag.Source.init(a, "captures.kova", source);
    var diags: diag.List = .{ .arena = a };
    const own = [_]checker.Unit{.{ .src = &src, .file = try parser.parseStd(a, &src, &diags) }};
    var reach: std_units.StdUnits = .{};
    const units = try std.mem.concat(a, checker.Unit, &.{ &own, try reach.reached(a, &diags, &own) });
    const checked = try checker.check(a, units, std_units.std_modules, &diags, .{ .purpose = .fast, .every = true, .emit = true }, "");
    if (checked == null) {
        var text: std.Io.Writer.Allocating = .init(a);
        try diag.render(&text.writer, diags.items.items);
        std.debug.print("{s}", .{text.written()});
        return error.TestUnexpectedResult;
    }
    for (checks) |wanted| {
        errdefer std.debug.print("checking captures of {s}\n", .{wanted.name});
        const body = for (checked.?.localFunctions()) |f| {
            if (std.mem.eql(u8, f.name, wanted.name)) break f.body;
        } else return error.TestUnexpectedResult;
        const stmts = switch (wanted.container) {
            .root => body.stmts,
            .range => for (body.stmts) |stmt| {
                if (stmt == .range) break stmt.range.body;
            } else return error.TestUnexpectedResult,
            .group => for (body.stmts) |stmt| {
                if (stmt == .group) break stmt.group.body;
            } else return error.TestUnexpectedResult,
        };
        const captures = for (stmts) |stmt| {
            if (stmt == .iterate) break stmt.iterate.captures;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(wanted.captures.len, captures.len);
        for (wanted.captures, captures) |want, got| {
            try std.testing.expectEqualStrings(want.name, body.locals[got.local].name);
            errdefer std.debug.print("{s}: expected {any}, got {any}\n", .{ want.name, want.uses, got.uses });
            try std.testing.expectEqual(want.uses, got.uses);
        }
    }
}

// An executable histogram case checks the result, not the checked capture list.
test "iterator captures exclude the header and distinguish reads from updates" {
    try expectCaptures(
        \\struct Ring {
        \\    slots: List<String>,
        \\    head: usize,
        \\}
        \\
        \\iterator (r: Ring).oldest_first() String in r {
        \\    for i in 0..<r.slots.len() {
        \\        yield r.slots[(r.head + i) % r.slots.len()]
        \\    }
        \\}
        \\
        \\fn (r: Ring).histogram(buckets: usize) List<u64> {
        \\    var out = List<u64>.new()
        \\    for k in 0..<buckets {
        \\        out->push(0)
        \\        for s in r.oldest_first() {
        \\            if s.len() == k {
        \\                out[k] += 1
        \\            }
        \\        }
        \\    }
        \\    return out
        \\}
    , &.{.{ .name = "histogram", .container = .range, .captures = &.{
        .{ .name = "out", .uses = .{ .read = true, .write = true } },
        .{ .name = "k", .uses = .{ .read = true } },
    } }});
}

test "iterator captures include checked writes through aliases" {
    const writable: Uses = .{ .read = true, .borrow = true, .write = true };
    const read: Uses = .{ .read = true };
    const read_write: Uses = .{ .read = true, .write = true };
    const write: Uses = .{ .write = true };
    try expectCaptures(
        \\import std
        \\
        \\iterator once() u64 {
        \\    yield 1
        \\}
        \\
        \\fn bump(xs: mut []u64) {
        \\    xs[0] += 1
        \\}
        \\
        \\fn each_item(xs: mut List<u64>) {
        \\    for _ in once() {
        \\        for x in mut xs {
        \\            x.* += 1
        \\        }
        \\    }
        \\}
        \\
        \\fn slice_argument(ys: mut List<u64>) {
        \\    for _ in once() {
        \\        bump(mut ys)
        \\    }
        \\}
        \\
        \\fn sliced_argument(ys: mut List<u64>, start: usize) {
        \\    for _ in once() {
        \\        bump(mut ys[start..])
        \\    }
        \\}
        \\
        \\fn writable_view(xs: mut List<u64>, at: usize, value: u64) {
        \\    for _ in once() {
        \\        let run = mut xs[at..]
        \\        run[0..<2] = [value, value]
        \\    }
        \\}
        \\
        \\fn captured_view(xs: mut []u64, value: u64) {
        \\    let item = mut xs[0]
        \\    for _ in once() {
        \\        item.* = value
        \\    }
        \\}
        \\
        \\struct Pair {
        \\    left: u64,
        \\    right: u64,
        \\}
        \\
        \\fn (p: mut Pair)->set(value: u64) {
        \\    p.left = value
        \\}
        \\
        \\fn receiver(ps: mut []Pair, at: usize, value: u64) {
        \\    for _ in once() {
        \\        ps[at]->set(value)
        \\    }
        \\}
        \\
        \\fn (p: mut Pair)->disjoint() u64 {
        \\    let left = mut p.left
        \\    var sum: u64 = 0
        \\    for x in once() {
        \\        left.* += x
        \\        sum += p.right
        \\    }
        \\    return sum
        \\}
        \\
        \\fn nested(xs: mut List<u64>, n: usize) {
        \\    for _ in once() {
        \\        for x in once() {
        \\            for i in 0..<n {
        \\                xs[i] += x
        \\            }
        \\        }
        \\    }
        \\}
        \\
        \\fn invoke(xs: mut []u64, f: fn(mut []u64)) {
        \\    f(mut xs)
        \\}
        \\
        \\fn anonymous(xs: mut List<u64>, by: u64) {
        \\    for _ in once() {
        \\        invoke(mut xs, fn(run: mut []u64) {
        \\            run[0] += by
        \\        })
        \\    }
        \\}
        \\
        \\fn run_now(f: fn()) {
        \\    f()
        \\}
        \\
        \\fn shared(cell: std::Mutex<u64>) {
        \\    for x in once() {
        \\        run_now(fn() {
        \\            lock mut cell {
        \\                cell.* += x
        \\            }
        \\        })
        \\    }
        \\}
        \\
        \\fn tasks(xs: mut List<u64>, out: mut List<u64>, io: std::Io) {
        \\    for x in once() {
        \\        taskgroup (io) {
        \\            spawn bump(mut xs)
        \\            out->push(spawn number(x))
        \\        }
        \\    }
        \\}
        \\
        \\fn publications(out: mut List<u64>, io: std::Io) {
        \\    taskgroup (io) {
        \\        for x in once() {
        \\            out->push(spawn number(x))
        \\        }
        \\    }
        \\}
        \\
        \\fn number(x: u64) u64 {
        \\    return x + 1
        \\}
        \\
        \\fn moved(xs: own List<u64>) List<u64> {
        \\    for _ in once() {
        \\        return xs
        \\    }
        \\    return List<u64>.new()
        \\}
        \\
        \\struct Parcel {
        \\    label: String,
        \\    count: u64,
        \\}
        \\
        \\fn (p: own Parcel).unpack() String {
        \\    for _ in once() {
        \\        return p.label
        \\    }
        \\    return ""
        \\}
        \\
        \\struct Guard implements std::Cleanup {}
        \\
        \\fn (_: mut Guard)->cleanup() {}
        \\
        \\fn retained(input: u64, value: mut u64) {
        \\    for x in once() {
        \\        hold (Guard{}) {
        \\            value.* = x + input
        \\        }
        \\    }
        \\}
        \\
        \\enum Slot {
        \\    Empty,
        \\    Full { pair: Pair },
        \\}
        \\
        \\fn (slot: mut Slot)->pattern() {
        \\    for x in once() {
        \\        match slot {
        \\            Slot.Full => {
        \\                let p = mut slot.pair
        \\                p->set(p.right + x)
        \\            }
        \\            Slot.Empty => {}
        \\        }
        \\    }
        \\}
        \\
        \\fn closed_scope(xs: mut []u64, take_first: bool) {
        \\    if take_first {
        \\        let at: usize = 0
        \\        xs[at] = 8
        \\    } else {
        \\        let at: usize = 1
        \\        xs[at] = 9
        \\    }
        \\    for at in once() {
        \\        let old = xs[usize(at)]
        \\        if old == 9 {
        \\            break
        \\        }
        \\    }
        \\}
    , &.{
        .{ .name = "each_item", .captures = &.{.{ .name = "xs", .uses = writable }} },
        .{ .name = "slice_argument", .captures = &.{.{ .name = "ys", .uses = writable }} },
        .{ .name = "sliced_argument", .captures = &.{ .{ .name = "ys", .uses = writable }, .{ .name = "start", .uses = read } } },
        .{ .name = "writable_view", .captures = &.{ .{ .name = "xs", .uses = writable }, .{ .name = "at", .uses = read }, .{ .name = "value", .uses = read } } },
        .{ .name = "captured_view", .captures = &.{ .{ .name = "value", .uses = read }, .{ .name = "item", .uses = write } } },
        .{ .name = "receiver", .captures = &.{ .{ .name = "ps", .uses = writable }, .{ .name = "at", .uses = read }, .{ .name = "value", .uses = read } } },
        .{ .name = "disjoint", .captures = &.{ .{ .name = "p", .uses = read_write }, .{ .name = "left", .uses = read_write }, .{ .name = "sum", .uses = read_write } } },
        .{ .name = "nested", .captures = &.{ .{ .name = "xs", .uses = read_write }, .{ .name = "n", .uses = read } } },
        .{ .name = "anonymous", .captures = &.{ .{ .name = "xs", .uses = writable }, .{ .name = "by", .uses = .{ .read = true, .borrow = true } } } },
        .{ .name = "shared", .captures = &.{.{ .name = "cell", .uses = writable }} },
        .{ .name = "tasks", .captures = &.{ .{ .name = "xs", .uses = writable }, .{ .name = "out", .uses = writable }, .{ .name = "io", .uses = .{ .read = true, .borrow = true } } } },
        .{ .name = "publications", .container = .group, .captures = &.{ .{ .name = "out", .uses = writable }, .{ .name = "2taskgroup", .uses = .{ .borrow = true } } } },
        .{ .name = "unpack", .captures = &.{.{ .name = "p", .uses = .{ .move = true } }} },
        .{ .name = "retained", .captures = &.{ .{ .name = "input", .uses = read }, .{ .name = "value", .uses = write } } },
        .{ .name = "moved", .captures = &.{.{ .name = "xs", .uses = .{ .move = true } }} },
        .{ .name = "pattern", .captures = &.{.{ .name = "slot", .uses = writable }} },
        .{ .name = "closed_scope", .captures = &.{.{ .name = "xs", .uses = read }} },
    });
}

test "iterator captures follow a shared field through a callback" {
    try expectCaptures(
        \\import std
        \\
        \\iterator once() u64 {
        \\    yield 1
        \\}
        \\
        \\struct Shelf {
        \\    cell: std::Mutex<u64>,
        \\    tag: u64,
        \\}
        \\
        \\fn run_now(f: fn()) {
        \\    f()
        \\}
        \\
        \\fn (s: Shelf).locked() u64 {
        \\    let alias: std::Mutex<u64> = s.cell
        \\    var total: u64 = 0
        \\    for x in once() {
        \\        run_now(fn() {
        \\            lock mut alias {
        \\                alias.* += x
        \\            }
        \\        })
        \\        total += s.tag
        \\    }
        \\    return total
        \\}
    , &.{
        .{ .name = "locked", .captures = &.{
            .{ .name = "s", .uses = .{ .read = true, .write = true } },
            .{ .name = "alias", .uses = .{ .read = true, .borrow = true, .write = true } },
            .{ .name = "total", .uses = .{ .read = true, .write = true } },
        } },
    });
}

test "iterator captures follow named and optional writable places" {
    try expectCaptures(
        \\iterator once() u64 {
        \\    yield 1
        \\}
        \\
        \\struct Board {
        \\    items: [2]u64,
        \\    label: u64,
        \\}
        \\
        \\fn (b: mut Board)->at() mut u64 in b {
        \\    return b.items[0]
        \\}
        \\
        \\fn (b: mut Board)->first() ?mut u64 in b {
        \\    if b.items[0] == 0 {
        \\        return null
        \\    }
        \\    return b.items[0]
        \\}
        \\
        \\fn (b: mut Board)->via_method() u64 {
        \\    let item: mut u64 = mut b->at()
        \\    var out: u64 = 0
        \\    for x in once() {
        \\        item.* += x
        \\        out += b.label
        \\        break
        \\    }
        \\    return out
        \\}
        \\
        \\fn (b: mut Board)->via_optional() u64 {
        \\    let item: ?mut u64 = mut b->first()
        \\    var out: u64 = 0
        \\    for x in once() {
        \\        if item != null {
        \\            item.* += x
        \\        }
        \\        out += b.label
        \\        break
        \\    }
        \\    return out
        \\}
        \\
        \\struct Frame {
        \\    board: Board,
        \\    row: List<u64>,
        \\}
        \\
        \\fn (f: mut Frame)->via_field() {
        \\    for x in once() {
        \\        let row: mut []u64 = mut f.row[0..]
        \\        row[0] += x
        \\    }
        \\}
        \\
        \\fn (f: mut Frame)->via_nested_view() u64 {
        \\    let board: mut Board = mut f.board
        \\    let item: mut u64 = mut board->at()
        \\    var out: u64 = 0
        \\    for x in once() {
        \\        item.* += x
        \\        out += board.label
        \\        break
        \\    }
        \\    return out
        \\}
    , &.{
        .{ .name = "via_method", .captures = &.{
            .{ .name = "b", .uses = .{ .read = true, .write = true } },
            .{ .name = "item", .uses = .{ .read = true, .write = true } },
            .{ .name = "out", .uses = .{ .read = true, .write = true } },
        } },
        .{ .name = "via_optional", .captures = &.{
            .{ .name = "b", .uses = .{ .read = true, .write = true } },
            .{ .name = "item", .uses = .{ .read = true, .write = true } },
            .{ .name = "out", .uses = .{ .read = true, .write = true } },
        } },
        .{ .name = "via_nested_view", .captures = &.{
            .{ .name = "board", .uses = .{ .read = true, .write = true } },
            .{ .name = "item", .uses = .{ .read = true, .write = true } },
            .{ .name = "out", .uses = .{ .read = true, .write = true } },
        } },
        .{ .name = "via_field", .captures = &.{.{ .name = "f", .uses = .{ .read = true, .borrow = true, .write = true } }} },
    });
}

test "iterator captures a replacement and a field moved to a task" {
    try expectCaptures(
        \\import std
        \\
        \\iterator once() u64 {
        \\    yield 1
        \\}
        \\
        \\fn replace(old: own String, input: String) String {
        \\    var value: String = own old
        \\    for _ in once() {
        \\        value = input.clone()
        \\    }
        \\    return value
        \\}
        \\
        \\struct Parcel {
        \\    label: String,
        \\    tag: u64,
        \\}
        \\
        \\fn consume(label: own String) {
        \\    var labels = List<String>.new()
        \\    labels->push(own label)
        \\    if labels.len() != 1 {
        \\        panic("missing label")
        \\    }
        \\}
        \\
        \\fn (p: own Parcel).hand_off(io: std::Io) {
        \\    for _ in once() {
        \\        taskgroup (io) {
        \\            spawn consume(own p.label)
        \\        }
        \\        break
        \\    }
        \\}
    , &.{
        .{ .name = "replace", .captures = &.{
            .{ .name = "input", .uses = .{ .read = true } },
            .{ .name = "value", .uses = .{ .write = true } },
        } },
        .{ .name = "hand_off", .captures = &.{
            .{ .name = "p", .uses = .{ .move = true } },
            .{ .name = "io", .uses = .{ .read = true, .borrow = true } },
        } },
    });
}
