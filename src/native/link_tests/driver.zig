//! Test-only file linker for the pinned ELF/ar inputs. See differential.py.
const std = @import("std");
const target = @import("src/native/machine.zig");
const input = @import("src/native/static_input.zig");
const elf = @import("src/native/elf_object.zig");
const ar = @import("src/native/ar.zig");

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.MissingArguments;
    const cwd = std.Io.Dir.cwd();
    var objects: std.ArrayList(input.Object) = .empty;
    var archives: std.ArrayList(input.Archive) = .empty;
    var entry: ?@import("src/image/image.zig").Ref = null;
    for (args[2..]) |path| {
        const bytes = try cwd.readFileAlloc(init.io, path, a, .limited(64 * 1024 * 1024));
        if (std.mem.endsWith(u8, path, ".a")) {
            try archives.append(a, try ar.open(a, bytes));
        } else {
            // Match FileProgram's input contract; do not silently reorder
            // interleaved inputs in a differential test.
            if (archives.items.len != 0) return error.ObjectAfterArchive;
            const object = try elf.read(a, bytes);
            for (object.fragment.symbols, 0..) |sym, i| {
                if (sym.linkage == .global and std.mem.eql(u8, sym.linkage.global.name.spelling, "_start")) {
                    entry = .{ .fragment = objects.items.len, .symbol = i };
                    break;
                }
            }
            try objects.append(a, object);
        }
    }
    const program: target.FileProgram = .{
        .target = .x86_64_linux_musl,
        .image = .{ .fragments = &.{}, .entry = entry orelse return error.MissingEntry },
        .objects = objects.items,
        .archives = archives.items,
    };
    var out: std.Io.Writer.Allocating = .init(a);
    if (try @import("src/native/writer.zig").fileWriter(program.target)(a, program, &out.writer)) |issue| {
        switch (issue) {
            .duplicate_symbol => |name| std.debug.print("duplicate symbol: {s}\n", .{name.spelling}),
            .undefined_symbol => |name| std.debug.print("undefined symbol: {s}\n", .{name.spelling}),
            .unsupported_relocation => |name| std.debug.print("unsupported relocation: {s}\n", .{name}),
            .branch_range => |bytes| std.debug.print("code past a branch's range: {d} bytes\n", .{bytes}),
        }
        return 1;
    }
    try cwd.writeFile(init.io, .{ .sub_path = args[1], .data = out.written(), .flags = .{ .permissions = .executable_file } });
    return 0;
}
