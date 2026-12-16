//! Hosted publication and launch: an image loaded in memory on the machine `kova` runs on.
//! Only this dispatcher asks which machine that is; target selection and file writing
//! don't. Launch takes an unrelocated program; publication occurs in the fresh process.
const std = @import("std");
const host = @import("target.zig");
const target = @import("../native/machine.zig");
const image = @import("../image/image.zig");
const memory = @import("../native/load.zig");
const Allocator = std.mem.Allocator;

/// The machine of an image loaded in `kova`'s process, null where the host has no loader:
/// beside GNU's C library on Linux, beside `libSystem` on macOS.
pub const native_target: ?target.Machine = target.Machine.hostGnu(host.target) orelse if (host.target.os == .macos) target.Machine.system(host.target) else null;
const platform = if (native_target == null) struct {} else if (host.target.os == .macos) @import("platform/darwin.zig") else @import("platform/linux.zig");
pub const Runtime = if (native_target != null) @import("platform/runtime.zig") else struct {};
pub const Publication = if (native_target != null) platform.Publication else struct {};

/// `roots`: functions besides the entry whose addresses are wanted (`load.load`).
pub fn publish(a: Allocator, program: target.Program, resolver: image.Resolver, roots: []const image.Ref, receipt: ?*std.Io.Writer) image.Error!Publication {
    const machine = native_target orelse return error.Unsupported;
    if (!program.target.eql(machine)) return error.Unsupported;
    return memory.load(platform.Mapping, a, program.image, resolver, program.target.relocator(), roots, receipt);
}

pub const quietCrashes = @import("crash_note.zig").quietCrashes;

pub const Test = @import("../image/wire.zig").Test;

/// Whether this host forks a run's in-memory tests from one helper that loaded their code
/// (`platform/test_fork.zig`), and what does it.
pub const forks_tests = native_target != null and @import("platform/test_fork.zig").enabled;
pub const TestServers = if (forks_tests) @import("platform/test_fork.zig").Servers else void;

/// A test's launch errors: a host without a loader has its own set's `Timeout` too, so a
/// caller's handling compiles on every host.
const LaunchTestError = error{ Unsupported, Timeout } || if (native_target != null) @typeInfo(@typeInfo(@TypeOf(platform.launchTest)).@"fn".return_type.?).error_union.error_set else error{};

/// `started`: the test's process, once it has one.
pub fn launchTest(a: Allocator, io: std.Io, program: target.Program, mode: @import("../precompiled.zig").Runtime, checked_heap: bool, test_case: Test, timeout: ?u32, runtime_file: ?std.Io.File, started: *std.posix.pid_t) LaunchTestError!std.process.RunResult {
    const machine = native_target orelse return error.Unsupported;
    if (!program.target.eql(machine)) return error.Unsupported;
    return platform.launchTest(a, io, program.image, mode, checked_heap, test_case, timeout, runtime_file, started);
}

pub fn launchProgram(a: Allocator, io: std.Io, program: target.Program, entry: @import("../image/wire.zig").Program, mode: @import("../precompiled.zig").Runtime, checked_heap: bool) !std.process.Child.Term {
    const machine = native_target orelse return error.Unsupported;
    if (!program.target.eql(machine)) return error.Unsupported;
    return platform.launchProgram(a, io, program.image, entry, mode, checked_heap);
}

const names = @import("../image/symbols.zig");
const test_runtime: [:0]const u8 = @import("cache_options").native_test_runtime ++ "";

fn load(a: Allocator, input: image.Image, resolver: image.Resolver) image.Error!Publication {
    return publish(a, .{ .target = native_target.?, .image = input }, resolver, &.{}, null);
}

fn entryAddress(published: Publication) usize {
    return @intFromPtr(published.mapping.bytes.ptr) + published.entry_offset;
}

test "bind a data relocation across fragments and publish constants non-writable and non-executable" {
    const machine = native_target orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const data: image.Name = .init("unit test", "data");
    // Load the address in the slot (symbol 1), then the byte there; the slot holds `data` + 1.
    const slot: image.Fixup = .{ .section = 1, .offset = 0, .symbol = 2, .kind = machine.pointerFixup(), .addend = 1 };
    const read: []const u8, const fixups: []const image.Fixup = switch (machine.target.arch) {
        // mov rax, [rip + slot]; movzx eax, byte [rax]; ret
        .x86_64 => .{ &.{ 0x48, 0x8b, 0x05, 0, 0, 0, 0, 0x0f, 0xb6, 0x00, 0xc3 }, &.{
            .{ .section = 0, .offset = 3, .symbol = 1, .kind = @import("../native/x86_64/relocate.zig").Kind.rel32.tag(), .addend = -4 },
            slot,
        } },
        // adrp x0, slot; ldr x0, [x0, :lo12:slot]; ldrb w0, [x0]; ret
        .arm64 => .{ std.mem.sliceAsBytes(&[_]u32{ 0x90000000, 0xf9400000, 0x39400000, 0xd65f03c0 }), &.{
            .{ .section = 0, .offset = 0, .symbol = 1, .kind = @import("../native/arm64/relocate.zig").Kind.adr_prel_pg_hi21.tag() },
            .{ .section = 0, .offset = 4, .symbol = 1, .kind = @import("../native/arm64/relocate.zig").Kind.ldst64_abs_lo12_nc.tag() },
            slot,
        } },
    };
    const entry = image.Ref{ .fragment = 0, .symbol = 0 };
    const defs: image.Fragment = .{
        .sections = &.{
            .{ .permissions = .read_only, .alignment = std.mem.Alignment.fromByteUnits(platform.Mapping.pageSize() * 2), .bytes = &.{ 0xc3, 42 } },
            .{ .permissions = .writable, .alignment = .@"8", .zero_fill = 16 },
        },
        .symbols = &.{.{ .linkage = .{ .exported = .{ .name = data, .range = .{ .section = 0, .size = 2 } } } }},
    };
    const src: image.Fragment = .{
        .sections = &.{ .{ .permissions = .code, .bytes = read }, .{ .permissions = .read_only, .alignment = .@"8", .zero_fill = 8 } },
        .symbols = &.{
            .{ .linkage = .{ .local = .{ .section = 0, .size = read.len } } },
            .{ .linkage = .{ .local = .{ .section = 1, .size = 8 } } },
            .{ .linkage = .{ .imported = data } },
        },
        .fixups = fixups,
    };
    // Identical spellings in different scopes are not competing definitions.
    const other: image.Fragment = .{
        .sections = &.{.{ .permissions = .read_only, .bytes = &.{ 0xc3, 99 } }},
        .symbols = &.{.{ .linkage = .{ .global = .{
            .name = .init("other test", data.spelling),
            .range = .{ .section = 0, .size = 2 },
        } } }},
    };
    const loaded = try load(a, .{ .entry = entry, .fragments = &.{ src, other, defs } }, .{});
    defer loaded.close();
    try std.testing.expectError(error.Unsupported, load(a, .{ .entry = entry, .fragments = &.{ src, defs, defs } }, .{}));
    const read_byte: *const fn () callconv(.c) u8 = @ptrFromInt(entryAddress(loaded));
    try std.testing.expectEqual(@as(u8, 42), read_byte());
    const rw = loaded.regions.get(.writable);
    const zero = loaded.mapping.bytes[rw.offset..][0..16];
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0)), zero);
    zero[0] = 7;

    const base = @intFromPtr(loaded.mapping.bytes.ptr);
    // Confirm what the kernel actually published, independently of whether
    // data reads and writes above happened to work. On macOS code is a `MAP_JIT`
    // region, writable only to a thread in write mode.
    try std.testing.expectEqualStrings("r--", &try protection(a, base + loaded.regions.get(.read_only).offset));
    try std.testing.expectEqualStrings(if (host.target.os == .macos) "rwx" else "r-x", &try protection(a, base + loaded.regions.get(.code).offset));
    try std.testing.expectEqualStrings("rw-", &try protection(a, base + rw.offset));
}

/// The protection of the page at `address`, as `/proc/self/maps` writes it: `r-x`.
fn protection(a: Allocator, address: usize) ![3]u8 {
    if (host.target.os == .macos) {
        const c = std.c;
        var at: c.mach_vm_address_t = address;
        var size: c.mach_vm_size_t = 0;
        var info: c.vm_region_basic_info_64 = undefined;
        var count = c.VM.REGION.BASIC_INFO_COUNT;
        var object: c.mach_port_t = 0;
        if (c.mach_vm_region(c.mach_task_self(), &at, &size, c.VM.REGION.BASIC_INFO_64, @ptrCast(&info), &count, &object) != 0 or at > address)
            return error.MappingNotFound;
        const p = info.protection;
        return .{ if (p.READ) 'r' else '-', if (p.WRITE) 'w' else '-', if (p.EXEC) 'x' else '-' };
    }
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().openFile(io, "/proc/self/maps", .{});
    defer file.close(io);
    var reader = file.readerStreaming(io, &.{});
    const maps = try reader.interface.allocRemaining(a, .unlimited);
    defer a.free(maps);
    var lines = std.mem.tokenizeScalar(u8, maps, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        var bounds = std.mem.splitScalar(u8, fields.next().?, '-');
        const low = try std.fmt.parseInt(usize, bounds.next().?, 16);
        const high = try std.fmt.parseInt(usize, bounds.next().?, 16);
        if (low <= address and address < high) return fields.next().?[0..3].*;
    }
    return error.MappingNotFound;
}

test "reject a fixup that crosses its section boundary" {
    const machine = native_target orelse return error.SkipZigTest;
    // Both R sections share a page, but the 8-byte patch only has 7 bytes
    // left in its own section and cannot overwrite the next section's byte.
    try std.testing.expectError(error.Unsupported, load(std.testing.allocator, .{
        .entry = .{ .fragment = 0, .symbol = 0 },
        .fragments = &.{.{
            .sections = &.{
                .{ .permissions = .code, .bytes = &.{0xc3} }, // never run
                .{ .permissions = .read_only, .zero_fill = 8 },
                .{ .permissions = .read_only, .bytes = &.{42} },
            },
            .symbols = &.{.{ .linkage = .{ .local = .{ .section = 0, .size = 1 } } }},
            .fixups = &.{.{ .section = 1, .offset = 1, .symbol = 0, .kind = machine.pointerFixup() }},
        }},
    }, .{}));
}

test "the hosted resolver binds runtime functions, the hash seed, and no other data or thread-local storage" {
    if (native_target == null) return error.SkipZigTest;
    var rt = try Runtime.openPath(test_runtime, .dev);
    defer rt.close();
    const resolver = rt.resolver();
    for ([_][:0]const u8{ "kova_caller", "kova_panic" }) |symbol|
        try std.testing.expectError(error.Unsupported, resolver.lookup(resolver.context, names.runtime(symbol), .thread_local));
    try std.testing.expectError(error.Unsupported, resolver.lookup(resolver.context, names.runtime("kova_caller"), .ordinary));
    for ([_][:0]const u8{
        "kova_panic",                    "kova_alloc",              "kova_index_fail",    "kova_copy_run_fail",
        "kova_native_record_test_error", "kova_native_test_status", "kova_endian_length", "kova_slice_sum_fail",
        "kova_load_fail",                "kova_store_fail",         "kova_padded_fail",   "kova_partial_fail",
        "kova_lanes_below_fail",         "kova_shift_fail",         "kova_sum_fail",      "kova_slice_fail",
        "kova_native_slice_fail",        "kova_pc_register",        "memcpy",             "kova_start",
    }) |symbol| {
        const binding = try resolver.lookup(resolver.context, names.runtime(symbol), .ordinary);
        try std.testing.expect(binding == .ordinary and binding.ordinary != 0);
    }
    // The C library's code and the runtime's are known now; their data is still no function.
    for ([_][:0]const u8{ "kova_testing", "kova_caller", "environ" }) |symbol|
        try std.testing.expectError(error.Unsupported, resolver.lookup(resolver.context, names.runtime(symbol), .ordinary));
    // The one word of data code reads, which marks the image as one that hashes.
    try std.testing.expect(!rt.uses_hash);
    const seed = try resolver.lookup(resolver.context, names.runtime("kova_hash_seed"), .ordinary);
    try std.testing.expectEqual(@intFromPtr(std.c.dlsym(rt.handle, "kova_hash_seed").?), seed.ordinary);
    try std.testing.expect(rt.uses_hash);
    // A table with no room starts over with the next object's segments, all of them.
    @memset(&rt.code, .{ 0, 0 });
    rt.code_len = rt.code.len - 1;
    for ([_][:0]const u8{ "memcpy", "kova_panic", "kova_start" }) |symbol|
        _ = try resolver.lookup(resolver.context, names.runtime(symbol), .ordinary);
    try std.testing.expect(rt.code_len < rt.code.len - 1);
    try std.testing.expectError(error.Unsupported, resolver.lookup(resolver.context, names.runtime("kova_testing"), .ordinary));
}
