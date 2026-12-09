//! SysV x86-64 frame entry and exit: argument registers, stack alignment, and
//! the probes that keep a large frame from skipping a guard page.
const std = @import("std");
const enc = @import("encode.zig");
pub const args: []const enc.Reg = &.{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
pub const stack_alignment = 16;
const page = 4096;

pub fn enter(e: *enc.Encoder, frame_len: i32) !void {
    // The call pushed a return address. push rbp gives a 16-byte-aligned SP;
    // keeping frame_len a multiple of 16 aligns every subsequent call.
    try e.bytes(&.{ 0x55, 0x48, 0x89, 0xe5 });
    try reserveAndProbe(e, frame_len);
}

pub fn enterRealigned(e: *enc.Encoder, frame_len: i32, alignment: u64, caller_frame: i32) !void {
    // Keep the original frame address for stack arguments and restoration.
    // Put a frame-pointer link and return PC at the aligned base as well,
    // outside the homes, so frame-pointer backtraces can cross this frame.
    // C entries realign even at 16: some C callers only guarantee a word.
    const mask = -@as(i32, @intCast(alignment));
    try e.bytes(&.{0x55}); // push rbp
    try e.mov(.rax, .rsp);
    if (alignment <= page) {
        try e.reserveFrame(16);
        try e.probeStack();
        try e.aluImm(.bit_and, .rsp, mask);
        try e.probeStack();
    } else {
        // The variable alignment gap can itself span guard pages. Touch each
        // page on the way to the aligned base, without moving below it.
        try e.lea(.r11, .rsp, -16);
        try e.aluImm(.bit_and, .r11, mask);
        const loop = e.code.items.len;
        try e.lea(.r10, .rsp, -page);
        try e.alu(.cmp, .r10, .r11);
        const tail = try e.jcc(.below);
        try e.mov(.rsp, .r10);
        try e.probeStack();
        const back = try e.relative(&.{0xe9});
        try enc.Encoder.patchRelative(e.code.items, back, loop);
        try e.patch(tail);
        try e.mov(.rsp, .r11);
        try e.probeStack();
    }
    try e.mov(.rbp, .rsp);
    try e.memory(true, .r10, .rax, 0);
    try e.frame(false, .r10, 0);
    try e.memory(true, .r10, .rax, 8);
    try e.frame(false, .r10, 8);
    try reserveAndProbe(e, frame_len);
    try e.frame(false, .rax, caller_frame);
}

pub fn leaveRealigned(e: *enc.Encoder, caller_frame: i32) !void {
    try e.frame(true, .rsp, caller_frame);
    try e.bytes(&.{ 0x5d, 0xc3 }); // pop rbp; ret
}

fn reserveAndProbe(e: *enc.Encoder, frame_len: i32) !void {
    // Linux x86-64 has 4 KiB base pages. The return address and saved rbp
    // already touch the current page. Do not cross a guard page in one step.
    if (frame_len < page) return e.reserveFrame(frame_len);
    const full_pages = frame_len & ~@as(i32, page - 1);
    if (full_pages == page) {
        try e.reserveFrame(page);
        try e.probeStack();
    } else {
        try e.lea(.r11, .rsp, -full_pages);
        const loop = e.code.items.len;
        try e.reserveFrame(page);
        try e.probeStack();
        try e.alu(.cmp, .rsp, .r11);
        const back = try e.jcc(.not_equal);
        try enc.Encoder.patchRelative(e.code.items, back, loop);
    }
    const tail = frame_len - full_pages;
    if (tail != 0) {
        try e.reserveFrame(tail);
        try e.probeStack();
    }
}

pub fn leave(e: *enc.Encoder) !void {
    try e.bytes(&.{ 0xc9, 0xc3 }); // leave; ret
}

test "multiple stack pages and a tail are probed (objdump -d -Mintel)" {
    const testing = @import("std").testing;
    var e: enc.Encoder = .{ .a = testing.allocator };
    defer e.code.deinit(e.a);
    try enter(&e, 8192 + 16);
    try testing.expectEqualSlices(u8, &.{
        0x55, 0x48, 0x89, 0xe5, // frame pointer
        0x4c, 0x8d, 0x9c, 0x24, 0, 0xe0, 0xff, 0xff, // lea r11,[rsp-8192]
        0x48, 0x81, 0xec, 0, 0x10, 0, 0, // sub rsp,4096
        0xf6, 0x04, 0x24, 0, // test byte ptr [rsp],0
        0x4c, 0x39, 0xdc, // cmp rsp,r11
        0x0f, 0x85, 0xec, 0xff, 0xff, 0xff, // jne to sub
        0x48, 0x81, 0xec, 0x10, 0, 0, 0, // sub rsp,16
        0xf6, 0x04, 0x24, 0, // test byte ptr [rsp],0
    }, e.code.items);
}

test "an exact page multiple probes the final page (objdump -D -b binary -m i386:x86-64 -Mintel)" {
    const testing = @import("std").testing;
    var e: enc.Encoder = .{ .a = testing.allocator };
    defer e.code.deinit(e.a);
    try enter(&e, 8192);
    try testing.expectEqualSlices(u8, &.{
        0x55, 0x48, 0x89, 0xe5, // frame pointer
        0x4c, 0x8d, 0x9c, 0x24, 0, 0xe0, 0xff, 0xff, // lea r11,[rsp-8192]
        0x48, 0x81, 0xec, 0, 0x10, 0, 0, // sub rsp,4096
        0xf6, 0x04, 0x24, 0, // test byte ptr [rsp],0 (before the exit test)
        0x4c, 0x39, 0xdc, // cmp rsp,r11
        0x0f, 0x85, 0xec, 0xff, 0xff, 0xff, // jne to sub
    }, e.code.items);
}
