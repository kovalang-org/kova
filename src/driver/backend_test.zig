//! Tests that span optimisation, native lowering and file linking.
const std = @import("std");
const G = @import("../core/graph.zig");
const Memory = @import("../core/opt/memory.zig");
const Frame = @import("../mir/frame.zig");
const M = @import("../mir/mir.zig");
const E = @import("../mir/arm64_env.zig");
const image = @import("../image/image.zig");
const Bindings = @import("../core/bindings.zig").Set;
const Constant = @import("../core/constant.zig");
const Kind = @import("../native/arm64/relocate.zig").Kind;
const EmitArm64 = @import("../mir/emit_arm64.zig");

test "building a record at its copy removes the private home and keeps other extents" {
    const Ix = @import("../core/index.zig");
    const V = @import("../core/values.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = try G.Graph.init(a, .{ .params = &.{}, .result = G.word });
    const bytes = 72;
    const temporary = try g.emit(.ptr, .{ .slot_addr = try g.slot(bytes, 8) });
    g.bounding = true;
    const dest_slot = try g.slot(bytes, 8);
    const dest = try g.emit(.ptr, .{ .slot_addr = dest_slot });
    // What the destination holds is seen outside the body.
    g.slots.items[@backingInt(dest_slot)].exposed = true;
    const peer_slot = try g.slot(bytes, 8);
    const peer = try g.emit(.ptr, .{ .slot_addr = peer_slot });
    g.bounding = false;
    const word = try g.emit(G.word, .{ .iconst = 42 });
    // The second home's last word is unknown: it is read outside its copy
    // and keeps its extent.
    for ([_]G.Value{ temporary, peer }, [_]usize{ bytes / 8, bytes / 8 - 1 }) |record, words| {
        for (0..words) |i| {
            const field = if (i == 0) record else try V.itemAddress(&g, record, i * 8);
            try g.effect(.{ .store = .{ .pointer = field, .value = word } });
        }
    }
    try V.copyBytes(&g, dest, temporary, .{ .size = bytes, .alignment = 8 });
    const last = try V.read(&g, G.word, try V.itemAddress(&g, peer, bytes - 8));
    try V.copyBytes(&g, dest, peer, .{ .size = bytes, .alignment = 8 });
    try g.effect(.{ .lifetime = .{ .slot = peer_slot, .live = false } });
    try g.effect(.{ .lifetime = .{ .slot = dest_slot, .live = false } });
    g.end(.{ .ret = last });

    var fault: Ix.Fault = .{};
    var ix = try Ix.build(a, &g, &fault);
    var counts: Memory.Counts = .{};
    const output = (try Memory.run(a, &ix, {}, false, &counts)).?;
    try std.testing.expectEqual(1, counts.built);
    try std.testing.expectEqual(2, output.slots.items.len);
    try @import("../core/verify.zig").body(&output, &.{}, &.{}, 0, 0, 0);
    var offsets: [2]u64 = undefined;
    try Frame.packTestGraph(&output, &offsets);
    try std.testing.expect(offsets[0] != offsets[1]);
}

test "a loop body linked with a bare entry exits with its result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // main() u8 { var i = 0; while i < 100 { i += 1 }; return i % 58 }, a body C calls.
    var g = try G.Graph.init(a, .{ .params = &.{}, .result = .{ .int = .{ .bits = 8, .signed = false } }, .foreign = true });
    const head = try g.blockWith(&.{G.word});
    const body = try g.block();
    const done = try g.block();
    try g.jumpWith(head, &.{try g.emit(G.word, .{ .iconst = 0 })});
    g.begin(head);
    const index = g.param(head, 0);
    const more = try g.emit(.bool_, .{ .compare = .{ .op = .lt, .operands = .{ index, try g.emit(G.word, .{ .iconst = 100 }) } } });
    g.end(.{ .branch = .{ .cond = more, .yes = body, .no = done } });
    g.begin(body);
    const next = try g.emit(G.word, .{ .arithmetic = .{ .op = .add, .operands = .{ index, try g.emit(G.word, .{ .iconst = 1 }) } } });
    try g.jumpWith(head, &.{next});
    g.begin(done);
    const rest = try g.emit(G.word, .{ .arithmetic = .{ .op = .rem, .operands = .{ index, try g.emit(G.word, .{ .iconst = 58 }) } } });
    g.end(.{ .ret = try g.emit(.{ .int = .{ .bits = 8, .signed = false } }, .{ .convert = rest }) });

    const m = try M.select(&g, .{ .rules = &E.rules });
    const name: image.Name = .init("test", "main");
    const bindings: Bindings = .{ .private = &.{}, .imports = &.{}, .callbacks = &.{}, .outlines = &.{}, .closures = &.{}, .shapes = &.{}, .import_shapes = &.{}, .pic = false, .hosted = false };
    var gap: EmitArm64.Gap = .{ .what = "" };
    var constants: Constant.Pool = .{ .a = a, .pointer = Kind.abs64.tag() };
    const leaf = try EmitArm64.fragment(a, &m, name, bindings, &constants, .fast, &gap);
    // `_start`: `bl main`, then `exit_group` with its result; no C library or runtime.
    const start: image.Fragment = .{
        .sections = &.{.{ .permissions = .code, .alignment = .@"4", .bytes = std.mem.sliceAsBytes(&[_]u32{ 0x94000000, 0xd2800bc8, 0xd4000001 }) }},
        .symbols = &.{ .{ .linkage = .{ .local = .{ .section = 0, .size = 12 } } }, .{ .linkage = .{ .imported = name } } },
        .fixups = &.{.{ .section = 0, .offset = 0, .symbol = 1, .kind = Kind.call26.tag() }},
    };
    const machine: @import("../native/machine.zig").Machine = .arm64_linux_musl;
    var out: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectEqual(null, try @import("../native/writer.zig").fileWriter(machine)(a, .{
        .target = machine,
        .image = .{ .entry = .{ .fragment = 0, .symbol = 0 }, .fragments = &.{ start, leaf } },
    }, &out.writer));
    const file = out.written();
    const header = std.mem.bytesToValue(std.elf.Elf64.Ehdr, file[0..@sizeOf(std.elf.Elf64.Ehdr)]);
    try std.testing.expectEqual(std.elf.EM.AARCH64, header.machine);
    const load = std.mem.bytesToValue(std.elf.Elf64.Phdr, file[header.phoff..][0..@sizeOf(std.elf.Elf64.Phdr)]);
    try std.testing.expectEqual(64 << 10, load.@"align");
    // Run it where it runs: on an arm64 Linux host.
    if (!@import("../host/target.zig").target.eql(.arm64_linux)) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "loop", .data = file, .flags = .{ .permissions = .executable_file } });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "loop", a);
    var child = try std.process.spawn(std.testing.io, .{ .argv = &.{path} });
    defer child.kill(std.testing.io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 100 % 58 }, try child.wait(std.testing.io));
}
