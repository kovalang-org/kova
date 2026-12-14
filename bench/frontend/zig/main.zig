//! Time the pinned front end over a NUL-separated manifest of source files.

const std = @import("std");
const Io = std.Io;
const arena_backing = @import("upstream/arena_backing.zig");
const diag = @import("upstream/diag.zig");
const format = @import("upstream/format.zig");
const fresh_stack = @import("upstream/host/fresh_stack.zig");
const host_process = @import("upstream/host/process.zig");
const lexer = @import("upstream/lexer.zig");
const parser = @import("upstream/parser.zig");

const Input = struct { path: []const u8, text: []const u8, in_std: bool };

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 3) {
        std.debug.print("usage: zig-bench CORPUS_ROOT MANIFEST\n", .{});
        return 2;
    }
    host_process.pinMallocThresholds();
    const dir = try Io.Dir.cwd().openDir(io, args[1], .{});
    defer dir.close(io);
    const manifest = try Io.Dir.cwd().readFileAlloc(io, args[2], allocator, .unlimited);
    if (manifest.len == 0 or manifest[manifest.len - 1] != 0) return error.InvalidManifest;
    var paths = std.mem.splitScalar(u8, manifest[0 .. manifest.len - 1], 0);
    var inputs: std.ArrayList(Input) = .empty;
    while (paths.next()) |path| {
        if (path.len == 0 or std.fs.path.isAbsolute(path)) return error.InvalidManifest;
        const text = dir.readFileAlloc(io, path, allocator, .limited(std.math.maxInt(u32))) catch |err| {
            std.debug.print("{s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
        try inputs.append(allocator, .{ .path = path, .text = text, .in_std = std.mem.startsWith(u8, path, "lib/std/") });
    }
    return fresh_stack.callOrHere(run, .{ io, inputs.items });
}

// Mix a file outcome, then the byte count and every byte for a changed file.
fn mix(hash: u64, value: u64) u64 {
    return (hash ^ value) *% 1099511628211;
}

fn now(io: Io) i96 {
    return Io.Clock.awake.now(io).toNanoseconds();
}

fn run(io: Io, inputs: []const Input) !u8 {
    var report_buffer: [4096]u8 = undefined;
    var report = Io.File.stderr().writerStreaming(io, &report_buffer);
    const details = &report.interface;
    var input_bytes: usize = 0;
    var output_bytes: usize = 0;
    var output_hash: u64 = 14695981039346656037;
    var token_count: usize = 0;
    var rejected: usize = 0;
    var changed: usize = 0;
    var failed: usize = 0;
    var lex_ns: i96 = 0;
    var parse_ns: i96 = 0;
    var format_ns: i96 = 0;
    const start = now(io);
    for (inputs) |input| {
        var arena: std.heap.ArenaAllocator = .init(arena_backing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        input_bytes += input.text.len;

        const before_lex = now(io);
        const lexed = try lexer.tokenize(a, input.text);
        const before_parse = now(io);
        lex_ns += before_parse - before_lex;

        var src = try diag.Source.init(a, input.path, input.text);
        src.in_std = input.in_std;
        var diags: diag.List = .{ .arena = a };
        const tree = if (src.in_std)
            try parser.parseStdTokens(a, &src, lexed.tokens, &diags)
        else
            try parser.parseIn(a, &src, lexed.tokens, &diags, parser.declaredHabits(src.text, lexed.tokens));
        const after_parse = now(io);
        parse_ns += after_parse - before_parse;
        token_count += lexed.tokens.len;
        if (diags.items.items.len != 0) {
            rejected += 1;
            output_hash = mix(output_hash, 0);
            continue;
        }

        const before_format = now(io);
        const result = try format.formatChecked(a, &src, tree, lexed, a);
        format_ns += now(io) - before_format;
        switch (result) {
            .unchanged => {
                output_bytes += input.text.len;
                output_hash = mix(output_hash, 1);
            },
            .changed => |new| {
                changed += 1;
                const text = new.src.text;
                output_bytes += text.len;
                output_hash = mix(mix(output_hash, 2), text.len);
                for (text) |byte| output_hash = mix(output_hash, byte);
            },
            .bug => {
                failed += 1;
                try details.print("formatter rejected its output: {s}\n", .{input.path});
            },
        }
    }
    const whole_ns = now(io) - start;
    try details.flush();

    var out_buffer: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buffer);
    try out.interface.print(
        "files={d} input_bytes={d} tokens={d} unchanged={d} changed={d} parse_rejected={d} format_failed={d} output_bytes={d} output_hash={d}\n" ++
            "wall_ns lex={d} parse={d} format={d} whole={d}\n",
        .{ inputs.len, input_bytes, token_count, inputs.len - rejected - changed - failed, changed, rejected, failed, output_bytes, output_hash, lex_ns, parse_ns, format_ns, whole_ns },
    );
    try out.interface.flush();
    return if (failed != 0) 1 else 0;
}
