//! C entry for the Aro header reader. The input borrows end before this call returns.
const std = @import("std");
const abi = @import("cread_c");
const reader = @import("c_header_reader.zig");
const wire = @import("c_header_wire.zig");
const Stamp = wire.Stamp;
const Source = wire.Source;
const Target = @import("target.zig").Target;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const heap = std.heap.c_allocator;
const empty: abi.kova_cread_buffer = .{ .data = null, .len = 0, .table_len = 0 };

// The host owns the signal stacks. This library has no Zig main or worker threads.
pub const std_options: std.Options = .{ .signal_stack_size = null };

export fn kova_cread(request: ?*const abi.kova_cread_request, out: ?*abi.kova_cread_buffer) c_int {
    const result = out orelse return abi.KOVA_CREAD_INVALID_REQUEST;
    result.* = empty;
    result.* = read(request orelse return abi.KOVA_CREAD_INVALID_REQUEST) catch |err| return switch (err) {
        error.InvalidRequest => abi.KOVA_CREAD_INVALID_REQUEST,
        error.OutOfMemory => abi.KOVA_CREAD_OUT_OF_MEMORY,
        error.NoHeader => abi.KOVA_CREAD_NO_HEADER,
        else => abi.KOVA_CREAD_FAILED,
    };
    return abi.KOVA_CREAD_OK;
}

export fn kova_cread_free(buffer: ?*abi.kova_cread_buffer) void {
    const b = buffer orelse return;
    if (b.data != null) heap.free(b.data[0..b.len]);
    b.* = empty;
}

fn optional(s: abi.kova_cread_span) error{InvalidRequest}!?[]const u8 {
    if (s.data != null) return s.data[0..s.len];
    if (s.len != 0) return error.InvalidRequest;
    return null;
}

fn spans(a: Allocator, items: [*c]const abi.kova_cread_span, len: usize) ![]const []const u8 {
    if (len == 0) return &.{};
    if (items == null) return error.InvalidRequest;
    const slices = try a.alloc([]const u8, len);
    for (slices, items[0..len]) |*slice, s| slice.* = (try optional(s)) orelse return error.InvalidRequest;
    return slices;
}

fn read(request: *const abi.kova_cread_request) !abi.kova_cread_buffer {
    if (request.abi_version != abi.KOVA_CREAD_ABI_VERSION or request.mode > abi.KOVA_CREAD_PROFILE) return error.InvalidRequest;
    const target = Target.parse((try optional(request.target)) orelse return error.InvalidRequest) orelse return error.InvalidRequest;
    const path = (try optional(request.path)) orelse return error.InvalidRequest;
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidRequest;
    const root = wire.rootOf(path);
    var state: std.heap.ArenaAllocator = .init(@import("arena_backing.zig").allocator);
    defer state.deinit();
    const a = state.allocator();
    const env: ?reader.Environment = if (request.env != null) .{
        .includes = try spans(a, request.env.*.includes, request.env.*.includes_len),
        .cpath = try optional(request.env.*.cpath),
        .c_include_path = try optional(request.env.*.c_include_path),
        .source_date_epoch = try optional(request.env.*.source_date_epoch),
    } else null;
    var trace: Trace = .{ .temp = a, .root = root };
    // Only synchronous file I/O is needed. In particular, do not install process-wide
    // signal handlers when the reader is called from a foreign executable.
    const io = Io.Threaded.global_single_threaded.io();
    var encoder: wire.Encoder = .{ .a = heap, .root = root };
    errdefer encoder.bytes.deinit(heap);
    var receipt: wire.Receipt = .{ .profile = undefined, .trace = null };
    const traced = request.mode == abi.KOVA_CREAD_TRACE;
    if (request.mode == abi.KOVA_CREAD_PROFILE) {
        receipt.profile = try reader.inspect(a, io, env, target, null);
    } else {
        const text = try optional(request.text);
        const names = try spans(a, request.names, request.names_len);
        const table = try reader.read(a, io, env, target, path, text, names, if (traced) trace.callbacks() else null, if (traced) &receipt.profile else null);
        try wire.appendTable(&encoder, &table);
        if (traced and trace.valid and table.errors.len == 0) receipt.trace = trace.observations() catch null;
    }
    const table_len = encoder.bytes.items.len;
    if (request.mode != abi.KOVA_CREAD_TABLE) try wire.appendReceipt(&encoder, receipt);
    const data = try encoder.bytes.toOwnedSlice(heap);
    return .{ .data = data.ptr, .len = data.len, .table_len = table_len };
}

const Trace = struct {
    temp: Allocator,
    root: []const u8,
    portable: bool = true,
    valid: bool = true,
    inputs: std.StringArrayHashMapUnmanaged(?Source) = .empty,

    fn observations(t: *const Trace) !wire.Trace {
        const items = try t.temp.alloc(wire.Observation, t.inputs.count());
        for (items, t.inputs.keys(), t.inputs.values()) |*obs, path, source| {
            obs.* = .{ .path = .from(t.root, path), .source = source };
        }
        return .{ .portable = t.portable, .observations = items };
    }

    fn callbacks(t: *Trace) reader.InputTrace {
        return .{ .context = t, .file = file, .candidate = candidate, .include_next = includeNext, .imported = imported, .missing = missing, .uncacheable = uncacheable };
    }

    fn self(ctx: *anyopaque) *Trace {
        return @ptrCast(@alignCast(ctx));
    }

    fn file(ctx: *anyopaque, path: []const u8, data: []const u8, before: ?Io.File.Stat, after: ?Io.File.Stat) void {
        const t = self(ctx);
        if (!t.valid) return;
        const a = Stamp.of(before orelse return uncacheable(ctx)) orelse return uncacheable(ctx);
        const b = Stamp.of(after orelse return uncacheable(ctx)) orelse return uncacheable(ctx);
        if (!std.meta.eql(a, b) or a.size != data.len) return uncacheable(ctx);
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(data, &digest, .{});
        t.add(path, .{ .stamp = a, .digest = digest });
    }

    fn candidate(ctx: *anyopaque, path: []const u8, base: []const u8, included: []const u8, absolute: bool) void {
        const t = self(ctx);
        const local = wire.Path.isWithin(t.root, path);
        if ((absolute and local) or (!absolute and local != wire.Path.isWithin(t.root, base))) t.portable = false;
        if (!absolute and wire.Path.isWithin(t.root, base)) {
            var parts = std.mem.splitAny(u8, included, "/\\");
            while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) {
                t.portable = false;
                break;
            };
        }
    }

    fn imported(ctx: *anyopaque) void {
        // A relocated tree with identical bytes may have different hard links.
        // Only the rooted cache checks file identities as well as contents.
        self(ctx).portable = false;
    }

    fn includeNext(ctx: *anyopaque, includer: []const u8) void {
        const t = self(ctx);
        // The lookup can skip the whole search path without observing a candidate.
        // Its starting directory must not move relative to the fixed search path.
        if (wire.Path.isWithin(t.root, includer)) t.portable = false;
    }

    fn missing(ctx: *anyopaque, path: []const u8, err: anyerror) void {
        const t = self(ctx);
        // Windows has no file of a name such as `<kova-builtin>`.
        if (err != error.FileNotFound and err != error.BadPathName) return uncacheable(ctx);
        t.add(path, null);
    }

    fn add(t: *Trace, path: []const u8, source: ?Source) void {
        if (!t.valid) return;
        if (t.inputs.get(path)) |old| {
            if (!std.meta.eql(old, source)) t.valid = false;
            return;
        }
        // Limit indexing memory even for unusually large search paths/closures.
        if (t.inputs.count() >= wire.max_inputs) {
            t.valid = false;
            return;
        }
        const copied = t.temp.dupe(u8, path) catch {
            t.valid = false;
            return;
        };
        t.inputs.put(t.temp, copied, source) catch {
            t.valid = false;
        };
    }

    fn uncacheable(ctx: *anyopaque) void {
        self(ctx).valid = false;
    }
};
