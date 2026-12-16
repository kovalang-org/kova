//! Whose work a thread runs, for the single-user arenas (`scratch_arena.zig`). A thread
//! `fresh_stack` starts runs its caller's work, which waits for it; a `Shared` allocator
//! runs each use as its creator's, under a lock. Anything else on another thread is a
//! concurrent use, which a build with runtime safety stops at the arena.
const std = @import("std");
const A = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Io = std.Io;

pub const checked = std.debug.runtime_safety;
pub const Id = std.Thread.Id;

/// The thread whose work this one runs for now; null for its own.
threadlocal var runs_for: ?Id = null;

pub fn current() Id {
    return runs_for orelse std.Thread.getCurrentId();
}

/// Makes this thread run `id`'s work until `restore` of what it returns.
pub fn lend(id: Id) ?Id {
    const was = runs_for;
    runs_for = id;
    return was;
}

pub fn restore(was: ?Id) void {
    runs_for = was;
}

/// `child`, a single-user allocator, for tasks that run at once while its user waits for
/// them: each use takes a lock and runs as the user's.
pub const Shared = struct {
    child: A,
    io: Io,
    mutex: Io.Mutex = .init,
    owner: if (checked) Id else void,

    pub fn init(child: A, io: Io) Shared {
        return .{ .child = child, .io = io, .owner = if (checked) current() else {} };
    }

    pub fn allocator(s: *Shared) A {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn enter(s: *Shared) ?Id {
        s.mutex.lockUncancelable(s.io);
        return if (checked) lend(s.owner) else null;
    }

    fn leave(s: *Shared, was: ?Id) void {
        if (checked) restore(was);
        s.mutex.unlock(s.io);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret: usize) ?[*]u8 {
        const s: *Shared = @ptrCast(@alignCast(ctx));
        const was = s.enter();
        defer s.leave(was);
        return s.child.rawAlloc(len, alignment, ret);
    }

    fn resize(ctx: *anyopaque, mem: []u8, alignment: Alignment, len: usize, ret: usize) bool {
        const s: *Shared = @ptrCast(@alignCast(ctx));
        const was = s.enter();
        defer s.leave(was);
        return s.child.rawResize(mem, alignment, len, ret);
    }

    fn remap(ctx: *anyopaque, mem: []u8, alignment: Alignment, len: usize, ret: usize) ?[*]u8 {
        const s: *Shared = @ptrCast(@alignCast(ctx));
        const was = s.enter();
        defer s.leave(was);
        return s.child.rawRemap(mem, alignment, len, ret);
    }

    fn free(ctx: *anyopaque, mem: []u8, alignment: Alignment, ret: usize) void {
        const s: *Shared = @ptrCast(@alignCast(ctx));
        const was = s.enter();
        defer s.leave(was);
        s.child.rawFree(mem, alignment, ret);
    }
};
