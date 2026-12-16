//! x86-64 relocation vocabulary and in-memory encoding.
const std = @import("std");
const image = @import("../../image/image.zig");

pub const Kind = enum(u16) {
    rel32,
    abs64,
    // The two words of a general-dynamic TLS index. Unlike initial-exec,
    // this works when a DSO is loaded after the thread was created.
    tls_module64,
    tls_offset64,
    abs32,
    abs32_signed,
    thread_pointer32,
    plt32, // PIC call to a possibly preemptible definition
    got_pc32, // RIP-relative load of an address from the GOT

    pub fn tag(k: Kind) image.Kind {
        return @fromBackingInt(@intCast(@backingInt(k)));
    }
};

/// P is the field address, not the next IP. The producer includes instruction
/// bias in the explicit addend (-4 for a call's last four bytes).
pub fn apply(field: []u8, place: usize, binding: image.Binding, addend: i64, kind: image.Kind) image.Error!void {
    switch (@backingInt(kind)) {
        @backingInt(Kind.rel32) => {
            if (field.len < 4 or binding != .ordinary) return error.Unsupported;
            try write32(i32, field, @as(i128, binding.ordinary) + addend - place);
        },
        @backingInt(Kind.abs64) => {
            if (binding != .ordinary) return error.Unsupported;
            try write64(field, @as(i128, binding.ordinary) + addend);
        },
        @backingInt(Kind.tls_module64) => {
            if (binding != .thread_local or addend != 0) return error.Unsupported;
            try write64(field, binding.thread_local.module);
        },
        @backingInt(Kind.tls_offset64) => {
            if (binding != .thread_local) return error.Unsupported;
            try write64(field, @as(i128, binding.thread_local.offset) + addend);
        },
        else => return error.Unsupported,
    }
}

/// Static-link fields intentionally exclude hosted TLS descriptor words.
pub fn fileWidth(kind: image.Kind) ?usize {
    return switch (@backingInt(kind)) {
        @backingInt(Kind.abs64) => 8,
        @backingInt(Kind.rel32), @backingInt(Kind.abs32), @backingInt(Kind.abs32_signed), @backingInt(Kind.thread_pointer32) => 4,
        else => null,
    };
}

pub const FileBinding = union(enum) { address: usize, thread_offset: i64, weak_zero };

pub fn applyFile(field: []u8, place: usize, value: FileBinding, addend: i64, kind: image.Kind) image.Error!void {
    if (field.len < (fileWidth(kind) orelse return error.Unsupported)) return error.Unsupported;
    switch (@backingInt(kind)) {
        @backingInt(Kind.thread_pointer32) => {
            const offset: i128 = switch (value) {
                .thread_offset => |offset| offset,
                .weak_zero => 0,
                .address => return error.Unsupported,
            };
            try write32(i32, field, offset + addend);
        },
        else => {
            const addr: i128 = switch (value) {
                .address => |addr| addr,
                .weak_zero => 0,
                .thread_offset => return error.Unsupported,
            };
            const sum = addr + addend;
            switch (@backingInt(kind)) {
                @backingInt(Kind.abs32) => try write32(u32, field, sum),
                @backingInt(Kind.abs32_signed) => try writeSignedFile32(field, sum),
                @backingInt(Kind.rel32) => try writeSignedFile32(field, sum - place),
                // ELF word64 writes the 64-bit result, including negative addends.
                @backingInt(Kind.abs64) => std.mem.writeInt(u64, field[0..8], @truncate(@as(u128, @bitCast(sum))), .little),
                else => unreachable,
            }
        },
    }
}

fn writeSignedFile32(field: []u8, sum: i128) image.Error!void {
    // Absolute ELF symbols are stored as unsigned words, including -1.
    const signed = if (sum > std.math.maxInt(i64) and sum <= std.math.maxInt(u64)) sum - (1 << 64) else sum;
    try write32(i32, field, signed);
}

fn write32(comptime T: type, field: []u8, value: i128) image.Error!void {
    std.mem.writeInt(T, field[0..4], std.math.cast(T, value) orelse return error.Unsupported, .little);
}

fn write64(field: []u8, value: i128) image.Error!void {
    if (field.len < 8) return error.Unsupported;
    std.mem.writeInt(u64, field[0..8], std.math.cast(u64, value) orelse return error.Unsupported, .little);
}

test "rel32 and abs64 fields match GNU as/ld and objdump" {
    // as --64; ld -Ttext=0x1000; objdump -d -Mintel:
    // 1000: e8 f3 ff ff ff                  call 0xff8 <before>
    // 1005: 48 b8 88 77 66 55 44 33 22 11   movabs rax,0x1122334455667788
    var bytes = [_]u8{ 0xe8, 0, 0, 0, 0, 0x48, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0 };
    try apply(bytes[1..5], 0x1001, .{ .ordinary = 0xff8 }, -4, Kind.rel32.tag());
    try apply(bytes[7..], 0x1007, .{ .ordinary = 0x1122334455667780 }, 8, Kind.abs64.tag());
    try std.testing.expectEqualSlices(u8, &.{ 0xe8, 0xf3, 0xff, 0xff, 0xff, 0x48, 0xb8, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11 }, &bytes);
    try std.testing.expectError(error.Unsupported, apply(bytes[1..5], 0, .{ .ordinary = 0x80000000 }, 0, Kind.rel32.tag()));
    try std.testing.expectError(error.Unsupported, apply(bytes[7..], 0, .{ .ordinary = 0 }, -1, Kind.abs64.tag()));
}

test "dynamic TLS descriptor words match objdump -s" {
    // as --64 / objdump -r reports DTPMOD64 and DTPOFF64 (target + 3).
    // For a loader-assigned module 0x1234 and TLS section offset 88, check
    // the little-endian words against objdump -s of `.quad 0x1234, 0x5b`.
    const binding: image.Binding = .{ .thread_local = .{ .module = 0x1234, .offset = 88 } };
    var words: [16]u8 = undefined;
    try apply(words[0..8], 0, binding, 0, Kind.tls_module64.tag());
    try apply(words[8..], 0, binding, 3, Kind.tls_offset64.tag());
    try std.testing.expectEqualSlices(u8, &.{ 0x34, 0x12, 0, 0, 0, 0, 0, 0, 0x5b, 0, 0, 0, 0, 0, 0, 0 }, &words);
    try std.testing.expectError(error.Unsupported, apply(words[0..8], 0, binding, 1, Kind.tls_module64.tag()));
    try std.testing.expectError(error.Unsupported, apply(words[8..], 0, .{ .ordinary = 0 }, 0, Kind.tls_offset64.tag()));
}

test "file abs32 and abs32_signed enforce ELF zero and sign extension" {
    const t = std.testing;
    var field: [4]u8 = undefined;
    try applyFile(&field, 0, .{ .address = 0xffff_fffe }, 1, Kind.abs32.tag());
    try t.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, &field);
    try t.expectError(error.Unsupported, applyFile(&field, 0, .{ .address = 0xffff_fffe }, 2, Kind.abs32.tag()));
    try applyFile(&field, 0, .{ .address = 0 }, -4, Kind.abs32_signed.tag());
    try t.expectEqualSlices(u8, &.{ 252, 255, 255, 255 }, &field);
    try t.expectError(error.Unsupported, applyFile(&field, 0, .{ .address = 0x7fff_ffff }, 1, Kind.abs32_signed.tag()));
    try t.expectError(error.Unsupported, applyFile(&field, 0, .{ .address = 0 }, -1, Kind.abs32.tag()));
    if (@bitSizeOf(usize) == 64) {
        try applyFile(&field, 0, .{ .address = std.math.maxInt(usize) }, 0, Kind.abs32_signed.tag());
        try t.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, &field);
    }
    try applyFile(&field, 0x1000, .{ .address = 0xffc }, -4, Kind.rel32.tag());
    try t.expectEqualSlices(u8, &.{ 248, 255, 255, 255 }, &field);
    try t.expectError(error.Unsupported, applyFile(&field, 0, .{ .address = 0x8000_0000 }, 0, Kind.rel32.tag()));
    try t.expectError(error.Unsupported, applyFile(&field, 0x8000_0000, .{ .address = 0 }, -1, Kind.rel32.tag()));
    try t.expectEqualSlices(u8, &.{ 248, 255, 255, 255 }, &field);
}

test "file local-exec TPOFF32 is a signed thread-pointer displacement plus addend" {
    const t = std.testing;
    var field: [4]u8 = undefined;
    try applyFile(&field, 0x401234, .{ .thread_offset = -16 }, 3, Kind.thread_pointer32.tag());
    try t.expectEqualSlices(u8, &.{ 243, 255, 255, 255 }, &field);
    try t.expectError(error.Unsupported, applyFile(&field, 0, .{ .address = 0 }, 0, Kind.thread_pointer32.tag()));
    try t.expectError(error.Unsupported, applyFile(&field, 0, .{ .thread_offset = -0x8000_0000 }, -1, Kind.thread_pointer32.tag()));
}
