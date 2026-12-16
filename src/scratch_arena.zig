//! A bump arena with one user: a command's arena (`main.zig`) and the compiler's scratch
//! that dies at a pass or body boundary. Its uses take no lock and no atomic operation.
//! The user is a thread's work (`thread_owner.zig`): a fresh-stack handoff is the same
//! user, and tasks that run at once share it through `thread_owner.Shared`. A build with
//! runtime safety panics at a use from any other thread.
//! An allocation of `big` bytes or more is a block of its own from the backing allocator,
//! which grows it in place or moves it (the C library's `realloc`, which moves a large
//! block by remapping its pages): a list that grows here, unless it grows in place at the
//! end of the chunks, is copied at most once, as it leaves them, and leaves no dead buffer.
//! A block really is freed or moved, so a free, resize or move of one this arena doesn't
//! hold (freed already, by a reset or a move, or another arena's) panics in every build mode.
const std = @import("std");
const owner = @import("thread_owner.zig");
const A = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Scratch = @This();

backing: A = @import("arena_backing.zig").allocator,
head: ?*Chunk = null,
used: usize = 0,
/// The blocks of `big` allocations, the last first.
blocks: ?*Block = null,
/// The user, from its first use.
user: if (owner.checked) ?owner.Id else void = if (owner.checked) null else {},

/// An allocation of this many bytes or more is a block. One in the chunks reaches it only by
/// growing in place at their end, and a block is shorter only once shrunk, where it stays.
pub const big = 64 * 1024;

/// The head of a block, at its start; the allocation is at `offset` from it.
const Block = struct {
    prev: ?*Block,
    next: ?*Block,
    /// The block's bytes and alignment, as the backing allocator gave them.
    size: usize,
    alignment: Alignment,
    /// The arena that holds the block; null from just before it is freed or moved, so a
    /// later use of its old place finds no arena there.
    arena: ?*const Scratch,

    fn bytes(b: *Block) []u8 {
        return @as([*]u8, @ptrCast(b))[0..b.size];
    }

    /// The block's alignment: `realloc` keeps 16 bytes.
    fn alignOf(alignment: Alignment) Alignment {
        return alignment.max(.@"16");
    }

    fn offset(alignment: Alignment) usize {
        return alignOf(alignment).forward(@sizeOf(Block));
    }

    fn of(mem: []u8, alignment: Alignment) *Block {
        return @ptrFromInt(@intFromPtr(mem.ptr) - offset(alignment));
    }
};

const Chunk = struct {
    next: ?*Chunk,
    size: usize,

    fn bytes(c: *Chunk) []u8 {
        return @as([*]u8, @ptrCast(c))[0..c.size];
    }
};

pub fn allocator(s: *Scratch) A {
    return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

pub fn deinit(s: *Scratch) void {
    s.reset(0);
}

/// Invalidate all allocations. Keep at most one chunk within the byte limit.
/// Free oversized chunks outright: malloc's in-place shrink need not return memory.
pub fn reset(s: *Scratch, limit: usize) void {
    while (s.blocks) |b| {
        s.blocks = b.next;
        b.arena = null;
        s.backing.rawFree(b.bytes(), b.alignment, @returnAddress());
    }
    s.used = 0;
    var keep: ?*Chunk = null;
    var total: usize = 0;
    var next = s.head;
    while (next) |c| {
        next = c.next;
        total +|= c.size;
        if (c.size <= limit and (keep == null or c.size > keep.?.size)) {
            if (keep) |old| s.backing.rawFree(old.bytes(), .of(Chunk), @returnAddress());
            keep = c;
        } else {
            s.backing.rawFree(c.bytes(), .of(Chunk), @returnAddress());
        }
    }
    s.head = keep;
    if (keep) |c| c.next = null;
    const warm = @min(total, limit);
    if (warm > (if (keep) |c| c.size else 0) and warm > @sizeOf(Chunk)) {
        const ptr = s.backing.rawAlloc(warm, .of(Chunk), @returnAddress()) orelse return;
        if (keep) |c| s.backing.rawFree(c.bytes(), .of(Chunk), @returnAddress());
        const c: *Chunk = @ptrCast(@alignCast(ptr));
        c.* = .{ .next = null, .size = warm };
        s.head = c;
    }
}

/// Stops a use from a thread that doesn't run the user's work.
inline fn check(s: *Scratch) void {
    if (!owner.checked) return;
    const id = owner.current();
    const user = s.user orelse {
        s.user = id;
        return;
    };
    if (user != id) std.debug.panic("a single-user arena used from thread {d}, not its user {d}: share it through thread_owner.Shared", .{ id, user });
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
    const s: *Scratch = @ptrCast(@alignCast(ctx));
    s.check();
    if (s.head) |c| {
        // `start` exceeds `c.size` by less than the alignment, so the sum doesn't overflow.
        const start = aligned(c, @sizeOf(Chunk) + s.used, alignment);
        if (len < big and start + len <= c.size) {
            s.used = start + len - @sizeOf(Chunk);
            return c.bytes().ptr + start;
        }
    }
    return if (len >= big) s.allocBlock(len, alignment, ret) else s.grow(len, alignment, ret);
}

noinline fn grow(s: *Scratch, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
    const previous = if (s.head) |c| c.size else 0;
    const overhead = std.math.add(usize, @sizeOf(Chunk), alignment.toByteUnits() - 1) catch return null;
    const need = std.math.add(usize, len, overhead) catch return null;
    const size = @max(4096, need, previous +| (previous / 2));
    const ptr = s.backing.rawAlloc(size, .of(Chunk), ret) orelse return null;
    const c: *Chunk = @ptrCast(@alignCast(ptr));
    c.* = .{ .size = size, .next = s.head };
    s.head = c;
    const start = aligned(c, @sizeOf(Chunk), alignment);
    s.used = start + len - @sizeOf(Chunk);
    return ptr + start;
}

fn aligned(c: *Chunk, offset: usize, alignment: Alignment) usize {
    const base = @intFromPtr(c);
    return alignment.forward(base +% offset) -% base;
}

fn resize(ctx: *anyopaque, mem: []u8, alignment: Alignment, len: usize, ret: usize) bool {
    const s: *Scratch = @ptrCast(@alignCast(ctx));
    s.check();
    if (s.atCursor(mem)) |c| return s.moveCursor(c, mem, len);
    if (len <= mem.len) return true;
    return mem.len >= big and !s.inChunks(mem) and s.resizeBlock(mem, alignment, len, ret);
}

fn remap(ctx: *anyopaque, mem: []u8, alignment: Alignment, len: usize, ret: usize) ?[*]u8 {
    const s: *Scratch = @ptrCast(@alignCast(ctx));
    s.check();
    if (s.atCursor(mem)) |c| return if (s.moveCursor(c, mem, len)) mem.ptr else null;
    if (len <= mem.len) return mem.ptr;
    return if (mem.len >= big and !s.inChunks(mem)) s.remapBlock(mem, alignment, len, ret) else null;
}

fn free(ctx: *anyopaque, mem: []u8, alignment: Alignment, ret: usize) void {
    const s: *Scratch = @ptrCast(@alignCast(ctx));
    s.check();
    if (s.atCursor(mem)) |c| {
        _ = s.moveCursor(c, mem, 0);
    } else if (mem.len >= big and !s.inChunks(mem)) s.freeBlock(mem, alignment, ret);
}

/// The head chunk, if `mem` is its last allocation: the only one that can reclaim space or grow.
fn atCursor(s: *Scratch, mem: []u8) ?*Chunk {
    const c = s.head orelse return null;
    return if (@intFromPtr(mem.ptr + mem.len) == @intFromPtr(c) + @sizeOf(Chunk) + s.used) c else null;
}

/// Alignment padding is kept until reset, even on a last-allocation free.
fn moveCursor(s: *Scratch, c: *Chunk, mem: []u8, len: usize) bool {
    if (len > mem.len and len - mem.len > c.size - @sizeOf(Chunk) - s.used) return false;
    s.used = s.used - mem.len + len;
    return true;
}

/// Whether `mem`, of `big` bytes or more, grew in place in a chunk, rather than being a
/// block: a walk of a few dozen chunks, and only for so large an allocation.
fn inChunks(s: *Scratch, mem: []u8) bool {
    const at = @intFromPtr(mem.ptr);
    var next = s.head;
    while (next) |c| : (next = c.next) {
        if (at >= @intFromPtr(c) and at < @intFromPtr(c) + c.size) return true;
    }
    return false;
}

noinline fn allocBlock(s: *Scratch, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
    const offset = Block.offset(alignment);
    const size = std.math.add(usize, offset, len) catch return null;
    const ptr = s.backing.rawAlloc(size, Block.alignOf(alignment), ret) orelse return null;
    const b: *Block = @ptrCast(@alignCast(ptr));
    b.* = .{ .prev = null, .next = s.blocks, .size = size, .alignment = Block.alignOf(alignment), .arena = s };
    if (b.next) |n| n.prev = b;
    s.blocks = b;
    return ptr + offset;
}

/// A block shrinks without the backing allocator (`resize`): one shrunk below `big` is no
/// longer known for a block, and the next growth moves it.
fn resizeBlock(s: *Scratch, mem: []u8, alignment: Alignment, len: usize, ret: usize) bool {
    const b = s.held(mem, alignment);
    const size = std.math.add(usize, Block.offset(alignment), len) catch return false;
    if (!s.backing.rawResize(b.bytes(), Block.alignOf(alignment), size, ret)) return false;
    b.size = size;
    return true;
}

fn remapBlock(s: *Scratch, mem: []u8, alignment: Alignment, len: usize, ret: usize) ?[*]u8 {
    const offset = Block.offset(alignment);
    const size = std.math.add(usize, offset, len) catch return null;
    const old = s.held(mem, alignment);
    old.arena = null;
    const ptr = s.backing.rawRemap(old.bytes(), Block.alignOf(alignment), size, ret) orelse {
        old.arena = s;
        return null;
    };
    const b: *Block = @ptrCast(@alignCast(ptr));
    b.size = size;
    b.arena = s;
    if (b.prev) |p| p.next = b else s.blocks = b;
    if (b.next) |n| n.prev = b;
    return ptr + offset;
}

fn freeBlock(s: *Scratch, mem: []u8, alignment: Alignment, ret: usize) void {
    const b = s.held(mem, alignment);
    b.arena = null;
    if (b.prev) |p| p.next = b.next else s.blocks = b.next;
    if (b.next) |n| n.prev = b.prev;
    s.backing.rawFree(b.bytes(), b.alignment, ret);
}

/// The block of `mem`, which must be one `s` holds: freeing, resizing or moving any other
/// would corrupt memory, so every build mode checks. Memory unmapped since faults instead.
fn held(s: *const Scratch, mem: []u8, alignment: Alignment) *Block {
    const b = Block.of(mem, alignment);
    if (b.arena != s) notHeld(mem);
    return b;
}

noinline fn notHeld(mem: []u8) noreturn {
    @branchHint(.cold);
    std.debug.panic("{d} bytes at 0x{x} freed, resized or moved through an arena that doesn't hold them: freed already (by a reset, a free, or a move as a list grew) or another allocator's", .{ mem.len, @intFromPtr(mem.ptr) });
}

/// Empty a reusable ArrayList without letting an outlier pin its backing.
pub fn clearRows(list: anytype, a: A, limit: usize) void {
    if (list.capacity > limit / @sizeOf(@TypeOf(list.items[0]))) {
        list.deinit(a);
        list.* = .empty;
    } else list.clearRetainingCapacity();
}

/// Page-backed rows can return the tail to the OS without losing a warm
/// prefix. Clearing the entire mapping would regrow it after each outlier.
pub fn trimPageRows(list: anytype) void {
    const a = std.heap.page_allocator;
    const limit = 256 * 1024 / @sizeOf(@TypeOf(list.items[0]));
    if (list.capacity > limit) {
        list.shrinkAndFreePrecise(a, @min(list.items.len, limit)) catch {
            list.deinit(a);
            list.* = .empty;
        };
    }
    list.clearRetainingCapacity();
}

test "scratch aligns odd offsets and oversized allocations without moving live bytes" {
    var s: Scratch = .{ .backing = std.testing.allocator };
    defer s.deinit();
    const a = s.allocator();
    const first = try a.alloc(u8, 3);
    @memset(first, 7);
    inline for (.{ 8, 128, 64 * 1024 }) |alignment| {
        const bytes = try a.alignedAlloc(u8, .fromByteUnits(alignment), 63);
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(bytes.ptr) % alignment);
        @memset(bytes, 11);
    }
    const large = try a.alignedAlloc(u8, .fromByteUnits(4096), 128 * 1024 + 1);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(large.ptr) % 4096);
    @memset(large, 9);
    try std.testing.expect(a.rawAlloc(std.math.maxInt(usize), .of(u8), @returnAddress()) == null);
    try std.testing.expectEqualSlices(u8, &.{ 7, 7, 7 }, first);
    try std.testing.expectEqual(@as(u8, 9), large[large.len - 1]);
    // An allocation in an earlier chunk cannot grow or move the active cursor.
    try std.testing.expect(!a.resize(first, 4));
    const used = s.used;
    a.free(first);
    try std.testing.expectEqual(used, s.used);
}

test "scratch resizes and remaps only the last allocation in place when growing" {
    var s: Scratch = .{ .backing = std.testing.allocator };
    defer s.deinit();
    const a = s.allocator();
    const first = try a.alloc(u8, 19);
    const last = try a.alignedAlloc(u8, .fromByteUnits(128), 7);
    @memset(last, 42);
    try std.testing.expect(!a.resize(first, 20));
    try std.testing.expect(a.resize(first, 8));
    const used = s.used;
    a.free(first.ptr[0..8]);
    try std.testing.expectEqual(used, s.used);
    try std.testing.expect(a.remap(last, 8192) == null);
    try std.testing.expectEqual(used, s.used);
    const grown = a.remap(last, 13).?;
    try std.testing.expectEqual(last.ptr, grown.ptr);
    try std.testing.expectEqualSlices(u8, &@as([7]u8, @splat(42)), grown[0..7]);
    try std.testing.expect(a.resize(grown, 4));
    a.free(grown.ptr[0..4]);
    const again = try a.alignedAlloc(u8, .fromByteUnits(128), 13);
    try std.testing.expectEqual(grown.ptr, again.ptr);
}

test "a list grows past big into a block of its own, which reset and free return" {
    var backing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var s: Scratch = .{ .backing = backing.allocator() };
    defer s.deinit();
    const a = s.allocator();
    var list: std.ArrayList(u32) = .empty;
    var other: std.ArrayList(u8) = .empty;
    for (0..big) |i| {
        try list.append(a, @intCast(i));
        // Interleaved allocations keep the list off the cursor.
        if (i % 1024 == 0) try other.append(a, 1);
    }
    for (list.items, 0..) |x, i| try std.testing.expectEqual(@as(u32, @intCast(i)), x);
    try std.testing.expect(s.blocks != null);
    const kept = try a.alloc(u8, 16);
    _ = try a.alloc(u8, 16);
    try std.testing.expect(!a.resize(kept, 17));
    // An over-aligned block keeps its alignment as it grows.
    const wide = try a.alignedAlloc(u8, .fromByteUnits(4096), big);
    @memset(wide, 5);
    if (a.remap(wide, 4 * big)) |wider| {
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(wider.ptr) % 4096);
        try std.testing.expectEqual(@as(u8, 5), wider[big - 1]);
    }
    const before = backing.deallocations;
    list.deinit(a);
    try std.testing.expectEqual(before + 1, backing.deallocations);
    s.reset(0);
    try std.testing.expect(s.blocks == null);
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

test "the chunks' last allocation grows past big in place and is never taken for a block" {
    var backing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var s: Scratch = .{ .backing = backing.allocator() };
    defer s.deinit();
    const a = s.allocator();
    while (s.head == null or s.head.?.size < 4 * big) _ = try a.alloc(u8, big - 1);
    s.reset(4 * big);
    const grown = try a.alloc(u8, 16);
    try std.testing.expect(a.resize(grown, 2 * big));
    // No longer the last allocation, it stays in its chunk until reset.
    _ = try a.alloc(u8, 16);
    const frees = backing.deallocations;
    try std.testing.expect(!a.resize(grown.ptr[0 .. 2 * big], 3 * big));
    try std.testing.expect(a.remap(grown.ptr[0 .. 2 * big], 3 * big) == null);
    a.free(grown.ptr[0 .. 2 * big]);
    try std.testing.expectEqual(frees, backing.deallocations);
    try std.testing.expect(s.blocks == null);
}

/// A backing allocator whose `remap` always moves, over memory that stays mapped, so a
/// stale block's header still reads.
const Moving = struct {
    fixed: std.heap.FixedBufferAllocator,

    fn allocator(m: *Moving) A {
        return .{ .ptr = m, .vtable = &.{ .alloc = take, .resize = A.noResize, .remap = move, .free = A.noFree } };
    }

    fn take(ctx: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
        const m: *Moving = @ptrCast(@alignCast(ctx));
        return m.fixed.allocator().rawAlloc(len, alignment, ret);
    }

    fn move(ctx: *anyopaque, mem: []u8, alignment: Alignment, len: usize, ret: usize) ?[*]u8 {
        const ptr = take(ctx, len, alignment, ret) orelse return null;
        @memcpy(ptr[0..@min(len, mem.len)], mem[0..@min(len, mem.len)]);
        return ptr;
    }
};

/// Runs `misuse` on an arena in a child process, which must panic for a block the arena
/// doesn't hold.
fn expectNotHeld(comptime misuse: fn (*Scratch, *Scratch) void) !void {
    const Child = struct {
        fn run() void {
            const memory = std.heap.page_allocator.alloc(u8, 1 << 20) catch return;
            var backing: Moving = .{ .fixed = .init(memory) };
            var s: Scratch = .{ .backing = backing.allocator() };
            var other: Scratch = .{ .backing = backing.allocator() };
            misuse(&s, &other);
        }
    };
    var out: [4096]u8 = undefined;
    const written = try @import("host/process.zig").abortOutput(Child.run, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, written, "through an arena that doesn't hold them") != null);
}

test "a block freed after a reset panics" {
    try expectNotHeld(struct {
        fn misuse(s: *Scratch, _: *Scratch) void {
            const a = s.allocator();
            const block = a.alloc(u8, big) catch return;
            s.reset(0);
            a.free(block);
        }
    }.misuse);
}

test "a block resized through another arena panics" {
    try expectNotHeld(struct {
        fn misuse(s: *Scratch, other: *Scratch) void {
            const block = other.allocator().alloc(u8, big) catch return;
            _ = s.allocator().resize(block, 2 * big);
        }
    }.misuse);
}

test "a list's block kept across its move panics" {
    try expectNotHeld(struct {
        fn misuse(s: *Scratch, _: *Scratch) void {
            const a = s.allocator();
            var list: std.ArrayList(u8) = .empty;
            list.resize(a, big) catch return;
            const kept = list.allocatedSlice();
            list.resize(a, 4 * big) catch return;
            if (list.items.ptr == kept.ptr) return;
            _ = a.remap(kept, 2 * big);
        }
    }.misuse);
}

test "scratch reset drops oversized backing and keeps a bounded warm chunk" {
    const limit = 8 * 1024;
    var backing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var s: Scratch = .{ .backing = backing.allocator() };
    defer s.deinit();
    const a = s.allocator();

    // Even when the first chunk alone exceeds the limit it must be freed.
    _ = try a.alloc(u8, 32 * 1024);
    s.reset(limit);
    try std.testing.expectEqual(@as(usize, 1), backing.deallocations);
    try std.testing.expectEqual(@as(usize, limit), backing.allocated_bytes - backing.freed_bytes);
    const addr = @intFromPtr((try a.alloc(u8, 16)).ptr);
    s.reset(limit);
    try std.testing.expectEqual(@as(usize, 2), backing.allocations);
    try std.testing.expectEqual(addr, @intFromPtr((try a.alloc(u8, 16)).ptr));

    // If allocating a larger warm chunk fails, the smaller eligible one survives.
    s.reset(0);
    const small = @intFromPtr((try a.alloc(u8, 16)).ptr);
    _ = try a.alloc(u8, 32 * 1024);
    backing.fail_index = backing.alloc_index;
    s.reset(limit);
    try std.testing.expect(backing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 4096), backing.allocated_bytes - backing.freed_bytes);
    try std.testing.expectEqual(small, @intFromPtr((try a.alloc(u8, 16)).ptr));
    s.reset(0);
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
    try std.testing.expect(s.head == null);
}

test "page row reset keeps a bounded warm prefix" {
    const a = std.heap.page_allocator;
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(a);
    try rows.resize(a, 512 * 1024);
    trimPageRows(&rows);
    try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    try std.testing.expectEqual(@as(usize, 256 * 1024), rows.capacity);
}

test "tasks at once allocate from a single-user arena through Shared" {
    const io = std.testing.io;
    var arena: @This() = .{ .backing = std.testing.allocator };
    defer arena.deinit();
    _ = try arena.allocator().alloc(u8, 1);
    var shared: owner.Shared = .init(arena.allocator(), io);
    const Task = struct {
        fn run(a: A, out: *[]u32) void {
            for (0..256) |i| {
                const xs = a.alloc(u32, i + 1) catch return;
                @memset(xs, @intCast(i));
                out.* = xs;
            }
        }
    };
    var outs: [4][]u32 = @splat(&.{});
    var group: std.Io.Group = .init;
    for (&outs) |*out| try group.concurrent(io, Task.run, .{ shared.allocator(), out });
    try group.await(io);
    for (outs) |xs| {
        try std.testing.expectEqual(256, xs.len);
        for (xs) |x| try std.testing.expectEqual(255, x);
    }
}
