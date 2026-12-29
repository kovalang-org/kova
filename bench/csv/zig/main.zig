const std = @import("std");
const csv = @import("csvzero");
const Io = std.Io;
const eql = std.mem.eql;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [65536]u8 = undefined;
    var rows: usize = 0;
    var total: usize = 0;
    if (eql(u8, args[1], "write")) {
        const pairs = try std.fmt.parseInt(usize, args[3], 10);
        const file = try Io.Dir.cwd().createFile(io, args[2], .{});
        defer file.close(io);
        var writer = file.writerStreaming(io, &buffer);
        var emitter = csv.Emitter.init(&writer.interface);
        for (args[4..10]) |name| try emitter.emit(name);
        for (0..pairs) |_| {
            for ([_][]const [:0]const u8{ args[10..16], args[16..22] }) |cells| {
                emitter.next_row();
                for (cells) |cell| try emitter.emit(cell);
                rows += 1;
                total += cells.len;
            }
        }
        try writer.interface.writeByte('\n');
        try writer.interface.flush();
    } else {
        const file = try Io.Dir.cwd().openFile(io, args[2], .{});
        defer file.close(io);
        var reader = file.readerStreaming(io, &buffer);
        var it = csv.Iterator.init(&reader.interface);
        const lengths = eql(u8, args[1], "lengths");
        const filter = eql(u8, args[1], "filter");
        var target: ?usize = null;
        var col: usize = 0;
        while (true) : (col += 1) {
            var field = try it.next();
            if (filter and eql(u8, field.unescaped(), args[3])) target = col;
            if (field.last_column) break;
        }
        col = 0;
        while (true) {
            var field = it.next() catch |err| switch (err) {
                error.EOF => break,
                else => return err,
            };
            if (lengths) {
                total += field.unescaped().len;
            } else if (!filter or (col == target.? and eql(u8, field.unescaped(), args[4]))) total += 1;
            col += 1;
            if (field.last_column) {
                rows += 1;
                col = 0;
            }
        }
    }
    var out = Io.File.stdout().writerStreaming(io, &buffer);
    try out.interface.print("{d} {d}\n", .{ rows, total });
    try out.interface.flush();
}
