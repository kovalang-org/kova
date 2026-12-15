//! Emit the runtime callbacks for an admitted task record. No checked syntax.
const std = @import("std");
const G = @import("graph.zig");
const V = @import("values.zig");
const D = @import("descriptor.zig");
const Task = @import("task_record.zig");
const Plan = @import("plan.zig").Plan;

pub fn emit(a: std.mem.Allocator, p: *const Plan, record: Task.Record, role: Task.Callback) !G.Graph {
    if (role == .publish) return @import("translate.zig").publication(a, p, record);
    var g = try G.Graph.init(a, Task.shape(role));
    g.sanitize = p.sanitizer;
    g.checks = p.checks;
    // A development trace ends at the task's own frame.
    if (p.trace and role == .run) g.trace = .stop;
    const payload: G.Value = @fromBackingInt(0);
    const result: G.Value = @fromBackingInt(@backingInt(payload) + 1);
    const types = p.module.typeDecls();
    switch (role) {
        .run => {
            const worker = p.index.get(record.worker).?;
            const entry = p.entries.items[@backingInt(worker)];
            const args = try a.alloc(G.Value, entry.shape.?.params.len);
            const first: usize = @intFromBool(entry.result_home);
            if (entry.result_home) args[0] = result;
            const backing = try a.alloc(?G.Value, record.args.len);
            @memset(backing, null);
            var next = first;
            for (record.args, backing) |arg, *allocation| {
                const addr = try V.itemAddress(&g, payload, arg.offset);
                const input = &args[next];
                next += 1;
                switch (arg.transport) {
                    .list => {
                        const run = try D.layout(types, arg.stored).?.project(&g, addr);
                        input.* = (try run.view(&g, types, arg.formal)).address;
                        const list = V.list(types, arg.stored).?;
                        const gap = try V.read(&g, G.word, try V.itemAddress(&g, addr, list.gap.offset));
                        const stride = try g.emit(G.word, .{ .iconst = V.layout(types, list.item).?.bytes().size });
                        const bytes = try g.emit(G.word, .{ .arithmetic = .{ .op = .mul, .operands = .{ gap, stride } } });
                        const delta = try g.emit(G.word, .{ .arithmetic = .{ .op = .sub, .operands = .{
                            try g.emit(G.word, .{ .iconst = 0 }), bytes,
                        } } });
                        allocation.* = try g.emit(.ptr, .{ .ptr_add = .{ run.items, delta } });
                    },
                    // The items stay in the record's payload until it is freed.
                    .array => input.* = (try (try D.layout(types, arg.stored).?.project(&g, addr)).view(&g, types, arg.formal)).address,
                    .retained => |view| {
                        const owner: V.Value = .{ .type = arg.stored, .repr = .{ .object = .{ .address = addr } } };
                        input.* = switch (view) {
                            .address, .read => try V.readArgument(&g, types, arg.formal, owner, true),
                            .run => (try (try D.layout(types, arg.stored).?.project(&g, addr)).view(&g, types, arg.formal)).address,
                        };
                    },
                    .item => |copy| {
                        const item: V.Value = .{ .type = copy.type, .repr = .{ .object = .{ .address = try V.itemAddress(&g, payload, copy.offset) } } };
                        input.* = try V.readArgument(&g, types, arg.formal, item, true);
                    },
                    .receiver => |copy| {
                        const table = try V.read(&g, .ptr, try V.itemAddress(&g, addr, 8));
                        input.* = (try @import("witness.zig").pack(&g, try V.itemAddress(&g, payload, copy.offset), table)).address;
                    },
                    .value, .forward => switch (V.layout(types, arg.formal).?) {
                        // A scoped callable keeps its code and context words.
                        .callback => {
                            input.* = try V.read(&g, .ptr, addr);
                            args[next] = try V.read(&g, .ptr, try V.itemAddress(&g, addr, 8));
                            next += 1;
                        },
                        else => |layout| {
                            // A borrowed snapshot reads the record's own copy.
                            input.* = if (!std.meta.eql(arg.stored, arg.formal))
                                V.address(try V.readStored(&g, types, .{ .type = arg.formal }, arg.stored, addr))
                            else if (layout.isHome()) addr else try V.read(&g, layout.laneFor().?, addr);
                        },
                    },
                }
            }
            std.debug.assert(next == args.len);
            // The worker inherits the spawn's site, which the runtime passes as this body's own.
            const call: G.Op = .{ .call = .{ .callee = worker, .args = args, .site = null } };
            if (entry.shape.?.result) |lane| {
                try V.write(&g, result, try g.emit(lane, call));
            } else try g.effect(call);
            // The callee has taken its inputs. The detached List allocations
            // and the owners it borrowed remain, in reverse argument order.
            var i = backing.len;
            while (i != 0) {
                i -= 1;
                if (backing[i]) |allocation| try V.free(&g, allocation);
                const arg = record.args[i];
                if (arg.retain) try p.drop(&g, arg.stored, try V.itemAddress(&g, payload, arg.offset));
            }
            const failed = if (record.occurrence.propagates_error)
                try V.read(&g, .bool_, try V.sumTag(&g, types, record.result, result))
            else
                try g.emit(.bool_, .{ .iconst = 0 });
            g.end(.{ .ret = failed });
        },
        .discard => {
            var i = record.args.len;
            while (i != 0) {
                i -= 1;
                const arg = record.args[i];
                if (arg.discard) try p.drop(&g, arg.stored, try V.itemAddress(&g, payload, arg.offset));
            }
            g.end(.{ .ret = null });
        },
        .drop => {
            try p.drop(&g, record.result, payload);
            g.end(.{ .ret = null });
        },
        .publish => unreachable,
    }
    return g;
}
