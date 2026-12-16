//! Observe-only rows of a written link before its writer: each binding's archive pulls,
//! then where every section lands and what every fixup binds. Text rows, so another
//! linker can write the same bytes; nothing here changes what the link decides.
const std = @import("std");
const image = @import("../image/image.zig");
const binding = @import("static_bind.zig");
const layout = @import("static_layout.zig");
const target = @import("machine.zig");
const Io = std.Io;

pub var active: ?*Rows = null;

pub const Rows = struct {
    out: Io.Writer.Allocating,
    binds: usize = 0,
    failed: bool = false,

    pub fn init(a: std.mem.Allocator) Rows {
        var r: Rows = .{ .out = .init(a) };
        r.out.writer.writeAll("placement\t1\n") catch {
            r.failed = true;
        };
        return r;
    }

    /// One binding: its inputs' counts, then each archive member it pulled, in order.
    pub fn bound(r: *Rows, b: binding.Bound, generated: usize, direct: usize, archives: usize) void {
        if (r.failed) return;
        r.writeBound(b, generated, direct, archives) catch {
            r.failed = true;
        };
    }

    fn writeBound(r: *Rows, b: binding.Bound, generated: usize, direct: usize, archives: usize) !void {
        const w = &r.out.writer;
        try w.print("bind\t{d}\t{d}\t{d}\t{d}\t{d}\n", .{ r.binds, generated, direct, archives, b.objects.len });
        for (b.pulled, generated + direct..) |c, fi| try w.print("pull\t{d}\t{d}\t{d}\t{d}\n", .{ r.binds, fi, c.archive, c.member });
        r.binds += 1;
    }

    /// The final layout of the last binding, once every section is placed and filled.
    pub fn placed(r: *Rows, l: *const layout.Layout, b: binding.Bound) void {
        if (r.failed) return;
        r.writePlaced(l, b) catch {
            r.failed = true;
        };
    }

    fn writePlaced(r: *Rows, l: *const layout.Layout, b: binding.Bound) !void {
        const w = &r.out.writer;
        try w.print("layout\t{d}\t{x}\t{d}\n", .{ r.binds -| 1, l.format.base, l.page });
        for (l.segments, 0..) |seg, k| try w.print("segment\t{d}\t{}\t{x}\t{x}\t{x}\t{x}\t{x}\n", .{ k, seg.present, seg.file, seg.addr, seg.size, seg.backed, seg.alignment });
        for (std.enums.values(layout.Class)) |class| {
            const range = l.ranges.get(class);
            const reserve = l.reserved.get(class);
            try w.print("class\t{t}\t{x}\t{x}\t{x}\t{x}\t{x}\n", .{ class, range.start, range.end, reserve.offset, reserve.size, reserve.alignment });
        }
        for (std.enums.values(target.Boundary)) |boundary| {
            if (l.boundaries.get(boundary)) |offset| try w.print("boundary\t{t}\t{x}\n", .{ boundary, offset });
        }
        if (l.tls) |tls| try w.print("tls\t{x}\t{x}\t{x}\t{x}\t{d}\n", .{ tls.offset, tls.alignment, tls.backed, tls.size, tls.bias });
        for (l.imports.items, 0..) |import, i| try w.print("import\t{d}\t{x}\t{x}\t{}\n", .{ i, import.name.scope, import.name.spelling, import.weak });
        for (std.enums.values(@import("static_input.zig").Array.Kind)) |kind| {
            for (l.arrays.get(kind).items) |ref| try w.print("array\t{t}\t{d}\t{d}\n", .{ kind, ref.fragment, ref.section });
        }
        for (b.objects, l.placed, 0..) |m, ps, fi| {
            const f = m.object.fragment;
            for (ps, 0..) |p, si| {
                if (!p.live) {
                    try w.print("section\t{d}\t{d}\tdead\n", .{ fi, si });
                    continue;
                }
                try w.print("section\t{d}\t{d}\t{t}\t{x}\t{x}\t{x}\t{}\n", .{ fi, si, p.class, p.offset, p.size, p.backed, p.strings != null });
                var ri = p.first_fixup;
                while (ri != layout.no_fixup) : (ri = l.next_fixup[fi][ri]) {
                    const rel = f.fixups[ri];
                    const value = b.resolve(.{ .fragment = fi, .symbol = rel.symbol });
                    try w.print("fixup\t{d}\t{d}\t{x}\t{d}\t{t}", .{ fi, ri, p.offset + rel.offset, @backingInt(rel.kind), value });
                    switch (value) {
                        .absent, .undefined_symbol => try w.writeAll("\t-\t-\n"),
                        else => {
                            const at, const addend = l.relocationTarget(b, value, rel);
                            switch (at) {
                                .address => |x| try w.print("\taddress:{x}", .{x}),
                                .thread_offset => |x| try w.print("\tthread:{d}", .{x}),
                                .weak_zero => try w.writeAll("\tweak-zero"),
                            }
                            try w.print("\t{d}\n", .{addend});
                        },
                    }
                }
            }
        }
    }

    /// Publish the rows beside the link fixture of the same number.
    pub fn save(r: *Rows, sink: @import("../seam_wire.zig").Sink, index: usize) void {
        if (r.failed) return @import("../seam_wire.zig").failed(sink, "placement.failed", error.OutOfMemory);
        var dir = Io.Dir.cwd().openDir(sink.io, sink.dir, .{}) catch return;
        defer dir.close(sink.io);
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "placement-{d}.tsv", .{index}) catch return;
        dir.writeFile(sink.io, .{ .sub_path = name, .data = r.out.written(), .flags = .{ .exclusive = true } }) catch |err| @import("../seam_wire.zig").failed(sink, "placement.failed", err);
    }
};
