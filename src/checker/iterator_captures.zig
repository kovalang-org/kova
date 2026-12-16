//! Collect free locals and their uses from a checked iterator-loop body.

const std = @import("std");
const C = @import("../checked.zig");
const Checker = @import("../checker.zig").Checker;
const Error = std.mem.Allocator.Error;
const Capture = C.Iterate.Capture;
const Uses = C.Iterate.Uses;
const Walk = @import("../checked.zig").walk.Walk(Collector, false);

pub fn collect(c: *Checker, before: []const Checker.LocalDecl, body: []const C.Stmt) Error![]const Capture {
    var by_local: std.AutoArrayHashMapUnmanaged(u32, Uses) = .empty;
    const scratch = c.scratchAlloc();
    defer by_local.deinit(scratch);
    const w: Walk = .{ .hooks = .{ .checker = c, .first = @intCast(before.len), .uses = &by_local } };
    try w.of(body);
    const captures = try c.arena.alloc(Capture, by_local.count());
    for (captures, by_local.keys(), by_local.values()) |*capture, local, uses| {
        const old = before[local];
        const new = c.locals.items[local];
        // Checked operands determine which slots the body needs. The checker
        // counts writable access even when the operand is just a view or a slice.
        capture.* = .{ .local = local, .uses = uses.merge(.{
            .write = new.writes != old.writes or new.indirect_writes != old.indirect_writes,
        }) };
    }
    std.mem.sortUnstable(Capture, captures, {}, lessLocal);
    return captures;
}

fn lessLocal(_: void, a: Capture, b: Capture) bool {
    return a.local < b.local;
}

const Collector = struct {
    checker: *Checker,
    first: u32,
    uses: *std.AutoArrayHashMapUnmanaged(u32, Uses),

    fn add(s: Collector, local: u32, use: Uses) Error!void {
        if (local >= s.first) return;
        const slot = try s.uses.getOrPut(s.checker.scratchAlloc(), local);
        slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.merge(use) else use;
    }

    pub fn stmt(s: Collector, w: Walk, node: C.Stmt) Error!void {
        switch (node) {
            .local => |l| if (l.value) |v| {
                // A read-only binding of a non-plain place names the place;
                // an initializer that produces an owner isn't a place.
                if (!s.checker.locals.items[l.local].mutable and !s.checker.isPlain(v.type)) return s.borrow(w, v);
            },
            .assign => |a| {
                try s.add(a.local, .{ .read = a.op != null or a.func != null });
                if (a.path.len == 0 and s.checker.locals.items[a.local].once and !s.checker.isPlain(a.value.type)) {
                    try w.of(a.bind);
                    return s.borrow(w, a.value);
                }
            },
            .ret => |r| if (r.value) |x| {
                if (s.checker.sig) |sig| if (sig.view != null) return s.borrow(w, x);
            },
            .yield => |y| if (s.checker.iter.sig) |sig| {
                if (sig.view != null) return s.borrow(w, y.value);
            },
            .copy_run => |a| try s.add(a.local, .{}),
            .spawn => |a| {
                try s.add(a.group, .{ .borrow = true });
                try s.callWith(w, a.call, true);
                try w.of(a.write);
                return w.of(a.slots);
            },
            .iterate => |it| {
                // The nested header runs here. Reuse the body's facts without
                // walking it again for every enclosing continuation.
                try w.of(it.call);
                for (it.captures) |capture| try s.add(capture.local, capture.uses);
                return;
            },
            .each => |e| {
                try s.borrow(w, e.list);
                return w.of(e.body);
            },
            .lock => |l| {
                try s.borrow(w, l.mutex);
                return w.of(l.body);
            },
            else => {},
        }
        try w.parts(node);
    }

    pub fn kind(s: Collector, w: Walk, node: C.Expr.Kind, _: C.Type) Error!void {
        switch (node) {
            .local => |i| try s.add(i, .{ .read = true }),
            .moved => |i| try s.add(i, .{ .move = true }),
            .taken => |t| {
                try s.add(t.local, .{ .move = true });
                try w.of(t.projection);
            },
            .ref => |r| {
                try s.add(r.local, .{ .read = true, .borrow = true });
                try w.of(r.path);
            },
            .anon => |i| {
                // The anonymous body's local numbers are in a different frame.
                // Its checked captures name the reads at this construction site.
                for (s.checker.anons.items[i].captures) |capture| {
                    try s.add(capture.local, .{ .read = true, .borrow = true });
                }
            },
            .as_slice, .array_slice, .str_bytes, .bytes_str, .borrowed_slice => |x| try s.borrow(w, x),
            .borrowed_items => |items| try s.borrowItems(w, items),
            .struct_lit => |x| if (x.view or x.borrowed) try s.borrowItems(w, x.fields) else try w.of(x.fields),
            .variant => |x| if (x.borrowed) try s.borrowItems(w, x.fields) else try w.of(x.fields),
            .list_slice => |x| {
                try s.borrow(w, x.object);
                try w.of(x.start);
                try w.of(x.end);
            },
            .str_slice => |x| {
                try s.borrow(w, x.object);
                try w.of(x.start);
                try w.of(x.end);
            },
            .dyn => |x| try s.borrow(w, x.operand),
            .upcast => |x| try s.borrow(w, x.operand),
            else => try w.parts(node),
        }
    }

    fn borrowItems(s: Collector, w: Walk, items: []*C.Expr) Error!void {
        for (items) |item| if (s.checker.primitive(item.type)) try w.of(item) else try s.borrow(w, item);
    }

    /// A borrow reaches the base of a place, not the values used to find it.
    fn borrow(s: Collector, w: Walk, operand: *const C.Expr) Error!void {
        var x = operand;
        while (true) switch (x.kind) {
            .local => |i| return s.add(i, .{ .read = true, .borrow = true }),
            .field => |f| x = f.object,
            .payload, .error_of, .wrap => |v| x = v,
            .ok => |v| x = v orelse return,
            .place_bound => |v| {
                try w.of(v.call);
                x = v.then;
            },
            .list_index => |v| {
                try w.of(v.at.index);
                x = v.object;
            },
            else => return w.of(x.*),
        };
    }

    pub fn call(s: Collector, w: Walk, node: C.Call) Error!void {
        return s.callWith(w, node, false);
    }

    fn callWith(s: Collector, w: Walk, node: C.Call, task: bool) Error!void {
        const c = s.checker;
        const through = if (node.through) |x| c.table.list.funcOf(x.type) else null;
        const sig = if (node.through == null and node.func < c.table.sigCount()) c.table.sigAt(node.func) else null;
        const view = if (sig) |d| d.view else null;
        for (node.args, 0..) |arg, i| {
            const read_only = if (through) |f|
                i < f.modes.len and f.modes[i] == .borrow
            else if (sig) |d|
                i < d.params.len and !d.params[i].mut and !d.params[i].own
            else
                false;
            const view_source = if (view) |k| k == i else false;
            const copied = if (task) c.isPlain(arg.type) else c.primitive(arg.type);
            if (read_only and (view_source or !copied)) try s.borrow(w, arg) else try w.of(arg);
        }
        try w.of(node.through);
    }

    pub fn funcValue(_: Collector, _: @FieldType(C.Expr.Kind, "func"), _: C.Type) Error!void {}
};
