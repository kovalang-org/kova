const std = @import("std");
const vt = @import("ghostty-vt");

// The library logs unknown sequences; its C build throws that away unless the program asks for it. So does this one.
pub const std_options: std.Options = .{ .logFn = silent };
fn silent(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cols = try std.fmt.parseInt(u16, args[1], 10);
    const rows = try std.fmt.parseInt(u16, args[2], 10);
    const flag: []const u8 = if (args.len > 4) args[4] else "";
    // The default is 10,000 bytes, which keeps almost nothing: 10,000 lines, as the others.
    var t: vt.Terminal = try .init(init.io, init.gpa, .{ .cols = cols, .rows = rows, .max_scrollback_bytes = null, .max_scrollback_lines = 10_000 });
    var stream = t.vtStream();
    const file = try std.Io.Dir.cwd().openFile(init.io, args[3], .{});
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = file.readStreaming(init.io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        stream.nextSlice(buf[0..n]);
    }
    if (std.mem.eql(u8, flag, "-q")) return;
    var obuf: [65536]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &obuf);
    const w = &out.interface;
    const screen = t.screens.active;
    for (0..rows) |y| {
        var blanks: usize = 0;
        for (0..cols) |x| {
            const got = screen.pages.getCell(.{ .active = .{ .x = @intCast(x), .y = @intCast(y) } }).?;
            const c = got.cell;
            if (c.wide == .spacer_tail) continue;
            const cp: u21 = switch (c.content_tag) {
                .codepoint, .codepoint_grapheme => c.content.codepoint.data,
                else => 0,
            };
            const more: []const u21 = if (c.content_tag == .codepoint_grapheme) got.node.page().lookupGrapheme(c).? else &.{};
            if (cp == 0 or cp == ' ') {
                blanks += 1;
                continue;
            }
            try w.splatByteAll(' ', blanks);
            blanks = 0;
            try w.print("{u}", .{cp});
            for (more) |m| try w.print("{u}", .{m});
        }
        try w.writeByte('\n');
    }
    try w.print("cursor {d} {d}\n", .{ screen.cursor.y, screen.cursor.x });
    try w.flush();
}
