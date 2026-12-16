//! Typed layout and callback roles for a CPU spawn record.
const std = @import("std");
const C = @import("../checked.zig");
const F = @import("../checked.zig").facts;
const G = @import("graph.zig");
const V = @import("values.zig");
const D = @import("descriptor.zig");
const image = @import("../native/image.zig");

pub const Argument = struct {
    capture: F.Capture,
    formal: F.ValueTypeId,
    stored: F.ValueTypeId,
    offset: u32,
    transport: Transport = .value,
    /// An unstarted record drops it.
    discard: bool = false,
    /// The worker borrows it from the record, which drops it on completion.
    retain: bool = false,
};

/// What the record holds for an argument, and what the worker gets from it.
pub const Transport = union(enum) {
    /// The formal's representation, written on the spawn line; for a borrow
    /// of plain data that addresses its operand, a copy of the value it
    /// reads (`stored`), which the worker borrows in the record.
    value,
    /// A whole List, split into items and backing at invocation.
    list: List,
    /// An owned array (its source occurrence): the worker takes its items in
    /// place, and the record's payload stays their backing.
    array: F.OccId,
    /// The remaining items of a run the caller forwarded.
    forward,
    /// An owner given to a worker that borrows it, which it borrows there.
    retained: OwnerView,
    /// An owner given to a worker that reads an item of it (an item of a
    /// constant array). The record holds the owner and a copy of the item's
    /// bytes, of the item's stored type at `offset`, which the worker reads.
    /// What the copy addresses is the owner's, which outlives the worker.
    item: struct { type: F.ValueTypeId, offset: u32 },
    /// An interface pair and its own copy of a detached receiver, which the
    /// worker's pair addresses.
    receiver: struct { type: F.ValueTypeId, offset: u32 },
};

/// How a worker borrows an owner the record retains: the owner's address, a
/// view of its contiguous run, or an ordinary read of the stored value.
pub const OwnerView = enum { address, run, read };

pub fn ownerView(types: V.Types, formal: F.ValueTypeId, stored: F.ValueTypeId) ?OwnerView {
    // A view of another type (a slice of a kept array) views its run, even
    // where the owner's bytes and the view's have the same extent.
    if (formal.source == stored.source and V.readArgumentCovered(types, formal, stored, true)) return if (V.layout(types, formal).? == .address) .address else .read;
    const from = D.layout(types, stored) orelse return null;
    const to = D.layout(types, formal) orelse return null;
    if (to.backing != .descriptor or V.layout(types, formal).? == .address or !std.meta.eql(from.item, to.item)) return null;
    return .run;
}

/// The stored type of the item a worker reads, where the operand
/// it borrows is an item of the retained owner; null otherwise.
pub fn ownerItem(facts: *const F.Body, types: V.Types, formal: F.ValueTypeId, owner: F.OccId, operand: F.OccId) ?F.ValueTypeId {
    const place = facts.value(operand).?.place orelse return null;
    const p = switch (facts.place(place)) {
        .projected => |p| p,
        else => return null,
    };
    if (p.base != .operand or p.base.operand != owner or p.step != .item or formal.mode != .read_view) return null;
    const item: F.ValueTypeId = .{ .source = facts.placeType(place, types) orelse return null };
    if (!(V.layout(types, item) orelse return null).isHome() or !V.readArgumentCovered(types, formal, item, true)) return null;
    return item;
}

pub const List = struct {
    parent: F.OccId,
    home: F.PlaceId,
    backing: F.PlaceId,
};

/// The checked publication statement runs at the successful join, in a
/// callback of its own. It reaches the parent's original binding storage
/// through saved addresses and reads the indexes saved on the spawn line.
pub const Publication = struct {
    statement: F.OccId,
    write: *const C.Stmt,
    /// Every binding the statement reads or replaces, each saved as
    /// `binding_words` words from `bindings[i].offset`: its cell, its owner
    /// home and its live flag (each null where the parent has none), then
    /// one word per tracked part flag.
    bindings: []const Saved,
    /// The record offset of each `task_slot` value.
    slots: []const u32,
};

pub const Saved = struct { binding: F.BindingId, offset: u32, parts: u32 };
pub const binding_words = 3;

pub const Record = struct {
    parent: u32,
    /// The body the spawn stands in, whose occurrences and bindings the
    /// record's facts index: the parent's, or an anonymous function's own.
    body: *const F.Body,
    /// The anonymous function entry the spawn stands in, if any.
    lexical: ?G.Closure,
    occurrence: F.TaskRecord,
    worker: u32,
    args: []const Argument,
    result: F.ValueTypeId,
    /// One more than the index of a propagated error's type among the group's
    /// `try spawn` error types; zero when the task's error doesn't propagate.
    error_tag: u32,
    publication: ?Publication,
    bytes: V.Extent,
    names: [std.enums.values(Callback).len]image.Name,

    pub fn hasCallback(r: Record, role: Callback, types: V.Types) bool {
        return switch (role) {
            .run => true,
            .discard => for (r.args) |arg| {
                if (arg.discard) break true;
            } else false,
            .drop => r.result.needsDrop(types),
            .publish => r.publication != null,
        };
    }
};

pub const Callback = enum { run, discard, drop, publish };

/// The runtime calls each role as a C function: the payload and result
/// addresses the role reads (drop: the result; discard: the payload), then its
/// `at` word, the spawn's effective site. Each body is a private entry whose
/// trailing inherited site is that word, so the worker's call and every cleanup
/// forward it: a panic in a task, or in its record's cleanup, that hidden std
/// code spawns names the line outside std.
pub fn shape(role: Callback) G.Shape {
    const words = &[_]G.Ty{ .ptr, .ptr };
    const count: usize = switch (role) {
        .run, .publish => 2,
        .discard, .drop => 1,
    };
    return .{ .params = words[0..count], .result = if (role == .run) .bool_ else null };
}

pub fn field(extent: *V.Extent, layout: V.Layout) u32 {
    const bytes = layout.bytes();
    const offset = std.mem.alignForward(u32, extent.size, bytes.alignment);
    extent.size = offset + bytes.size;
    extent.alignment = @max(extent.alignment, bytes.alignment);
    return offset;
}

pub fn list(facts: *const F.Body, record: F.TaskRecord, ordinal: u32, adaptation: @FieldType(F.Boundary.ItemAdaptation, "list")) ?List {
    const home = adaptation.record orelse return null;
    const parent = facts.storageAt(adaptation.owner) orelse return null;
    const stored = facts.storageAt(home) orelse return null;
    const backing = facts.storageAt(adaptation.backing) orelse return null;
    if (parent.acquisition != .owned_value or stored.acquisition != .task_argument or stored.acquisition.task_argument != adaptation.owner or
        backing.acquisition != .list_backing or backing.acquisition.list_backing != home or
        !std.meta.eql(stored.begin, F.TaskRecord.argumentPoint(record.site, .task_enqueue, ordinal)) or
        !std.meta.eql(backing.begin, F.TaskRecord.argumentPoint(record.site, .task_invoked, ordinal))) return null;
    return .{ .parent = parent.acquisition.owned_value, .home = home, .backing = adaptation.backing };
}

/// The one ownership action at an argument's checkpoint. A producer may also
/// end the storage of the owner that leaves there (the place producer ends a
/// transferred temporary's); that row is a no-op for core.
pub fn checkpoint(facts: *const F.Body, types: V.Types, record: F.TaskRecord, ordinal: u32, phase: F.Point.Role, want: F.Action) bool {
    var actions = facts.actionsAt(F.TaskRecord.argumentPoint(record.site, phase, ordinal)) orelse return false;
    const row = actions.next(types) orelse return false;
    if (!std.meta.eql(row[1], want)) return false;
    const after = actions.next(types) orelse return true;
    return want.target == .temporary and std.meta.eql(after[1], F.Action{ .target = want.target, .kind = .end_storage }) and actions.next(types) == null;
}

/// The ordinary captures share a record-wide sequence. Qualify it once, then
/// interleave the distinct List homes by boundary ordinal at emission: a
/// worker that takes an owner gets it at invocation; one that borrows a
/// retained owner leaves it to the record's completion. An unstarted record
/// drops every owner it holds, in reverse argument order.
pub fn recordActions(facts: *const F.Body, types: V.Types, record: F.TaskRecord, args: []Argument) bool {
    var invoked = facts.actionsAt(.{ .site = record.site, .role = .task_invoked }) orelse return false;
    var unstarted = facts.actionsAt(.{ .site = record.site, .role = .task_unstarted }) orelse return false;
    var completed = facts.actionsAt(.{ .site = record.site, .role = .task_completed }) orelse return false;
    for (args) |*arg| {
        if (arg.transport == .list) {
            arg.discard = true;
            continue;
        }
        const run = arg.transport == .array or arg.transport == .forward;
        if (arg.capture.action != .take or !(run or arg.stored.needsDrop(types))) continue;
        arg.discard = true;
        arg.retain = arg.capture.delivery == .retained_by_task;
        if (arg.retain) continue;
        const take = (invoked.next(types) orelse return false)[1];
        if (!std.meta.eql(take, F.Action{ .kind = .transfer, .target = ownerTarget(arg.*) })) return false;
    }
    if (invoked.next(types) != null) return false;
    var i = args.len;
    while (i != 0) {
        i -= 1;
        const arg = args[i];
        if (arg.discard and arg.transport != .list) {
            const drop = (unstarted.next(types) orelse return false)[1];
            if (!std.meta.eql(drop, F.Action{ .kind = if (arg.transport == .forward) .drop_remainder else .drop, .target = ownerTarget(arg) })) return false;
        }
        if (arg.retain) {
            const drop = (completed.next(types) orelse return false)[1];
            if (!std.meta.eql(drop, F.Action{ .kind = .drop, .target = ownerTarget(arg) })) return false;
        }
    }
    return unstarted.next(types) == null and completed.next(types) == null;
}

fn ownerTarget(arg: Argument) F.Target {
    return .{ .temporary = if (arg.transport == .array) arg.transport.array else arg.capture.source.operand };
}
