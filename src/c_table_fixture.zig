//! Native parity fixture for the archive and its Kova consumer.
const std = @import("std");
const header = @import("c_header.zig");
const wire = @import("c_header_wire.zig");
const Target = @import("target.zig").Target;
const abi = @import("c_target.zig");
const names = &.{ "covered", "API", "FIRST", "NEGATIVE", "FRACTION", "BYTES", "FROM_SYSTEM", "FROM_LOCAL", "MEMBER", "API" };

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) return error.BadArguments;
    const target = Target.parse(args[1]) orelse return error.BadArguments;
    const path = args[2];
    const dir = std.Io.Dir.cwd();
    var env: std.process.Environ.Map = .init(a);
    try env.put("SOURCE_DATE_EPOCH", "1");
    var encoded = try header.readEncoded(a, .{
        .env = &env,
        .includes = &.{ "input/absent", "input/includes" },
    }, target, path, null, names, .traced);
    defer encoded.deinit();
    const root = wire.rootOf(path);
    const table = try wire.readFreshTable(a, root, encoded.tableBytes(), target);
    const receipt = try wire.readReceipt(a, encoded.receiptBytes());
    var rebuilt: wire.Encoder = .{ .a = a, .root = root };
    try wire.appendTable(&rebuilt, &table);
    if (!std.mem.eql(u8, rebuilt.bytes.items, encoded.tableBytes())) return error.TableChanged;
    const split = rebuilt.bytes.items.len;
    try wire.appendReceipt(&rebuilt, receipt);
    if (!std.mem.eql(u8, rebuilt.bytes.items[split..], encoded.receiptBytes())) return error.ReceiptChanged;
    if (std.mem.endsWith(u8, path, "/missing.h")) {
        if (table.errors.len == 0 or receipt.trace != null) return error.ExpectedDiagnostic;
    } else {
        const trace = receipt.trace orelse return error.ExpectedTrace;
        if (table.errors.len != 0 or table.files.len != 3 or trace.observations.len < 4 or table.records.count() < 3 or
            table.functions.count() < 4 or table.constants.count() < 4) return error.IncompleteFixture;
        if (table.functions.contains("covered") or !std.mem.eql(u8, table.functions.keys()[0], "call_last"))
            return error.UnexercisedSwapRemoval;
    }
    try dir.writeFile(init.io, .{ .sub_path = args[3], .data = rebuilt.bytes.items });
    try dir.writeFile(init.io, .{ .sub_path = "zig-target-check", .data = abi.target_check });
}
