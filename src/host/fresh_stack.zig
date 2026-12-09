//! A fresh stack for a recursion as deep as the program writes it.
//! A call chain, or a walk down the left side of a long `a + b + c + …`, goes on with a
//! fresh stack from time to time, so its depth is bounded by memory, not by the stack of
//! the thread it started on. A walk that a loop can do in the same order is written as
//! one instead (`instances.Specialize.binaryRun`). The whole command runs on one too where
//! it can (`main.cli`), so even its first frames don't depend on `ulimit -s`.

const std = @import("std");
const builtin = @import("builtin");
const thread_owner = @import("../thread_owner.zig");

/// The stack of a fresh thread: address space, touched only as deep as it is used.
const size = 64 << 20;

/// The lowest address a guarded call goes on from on this thread; 0 until the first
/// guard asks. Below it is left for what the deepest guarded call calls, whatever its
/// frames (a Debug `kova`'s are tens of KiB): `reserve` of the thread's stack.
threadlocal var floor: usize = 0;

/// Half the stack, at most 8 MiB: 4 MiB of the 8 MiB a shell gives the main thread.
fn reserve(stack: usize) usize {
    return @min(stack / 2, 8 << 20);
}

/// Whether this thread's guarded calls are near the end of its stack: the caller then
/// goes on with `call`.
pub inline fn low() bool {
    var here: u8 = undefined;
    const at = @intFromPtr(&here);
    const limit = floor;
    return at < if (limit != 0) limit else firstFloor(at);
}

extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attr: *std.c.pthread_attr_t) c_int;
extern "c" fn pthread_attr_getstack(attr: *const std.c.pthread_attr_t, addr: *?*anyopaque, stack: *usize) c_int;

/// The floor of a thread `call` didn't start, from the stack its thread has: for the
/// main thread, the stack limit (`ulimit -s`) as the C library reads it.
noinline fn firstFloor(at: usize) usize {
    floor = at -| (1 << 20);
    if (builtin.link_libc and builtin.os.tag == .linux) {
        var attr: std.c.pthread_attr_t = undefined;
        if (pthread_getattr_np(std.c.pthread_self(), &attr) == 0) {
            defer _ = std.c.pthread_attr_destroy(&attr);
            var addr: ?*anyopaque = null;
            var stack: usize = 0;
            if (pthread_attr_getstack(&attr, &addr, &stack) == 0 and addr != null)
                floor = @intFromPtr(addr) + reserve(stack);
        }
    }
    return floor;
}

/// `f(args)` on a thread of its own, joined at once: nothing else runs meanwhile, so what
/// `f` reaches needs no locking, and it may use the caller's allocators and arenas. Where
/// no thread can start, `error.OutOfMemory` if `f` returns it, else a panic: running on
/// this stack would only spawn again, then overflow.
pub fn call(comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    return onThread(f, args) catch |err| {
        if (comptime returnsOom(@typeInfo(@TypeOf(f)).@"fn".return_type.?)) return error.OutOfMemory;
        std.debug.panic("could not start a thread for a deeply nested expression: {s}", .{@errorName(err)});
    };
}

/// `f(args)` on a fresh stack, or on this one where no thread can start, as under an
/// address-space limit (`ulimit -v`): a whole command, which this stack may well hold.
pub fn callOrHere(comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    return onThread(f, args) catch @call(.auto, f, args);
}

fn onThread(comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) std.Thread.SpawnError!@typeInfo(@TypeOf(f)).@"fn".return_type.? {
    const Result = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    const Run = struct {
        fn run(result: *Result, a: std.meta.ArgsTuple(@TypeOf(f)), caller: thread_owner.Id) void {
            var here: u8 = undefined;
            floor = @intFromPtr(&here) -| (size - reserve(size));
            // The caller waits: this thread runs its work, with its single-user arenas.
            _ = thread_owner.lend(caller);
            result.* = @call(.auto, f, a);
        }
    };
    var result: Result = undefined;
    const thread = try std.Thread.spawn(.{ .stack_size = size }, Run.run, .{ &result, args, thread_owner.current() });
    thread.join();
    return result;
}

fn returnsOom(comptime Result: type) bool {
    const names = switch (@typeInfo(Result)) {
        .error_union => |info| @typeInfo(info.error_set).error_set.error_names orelse return true,
        else => return false,
    };
    for (names) |name| if (std.mem.eql(u8, name, "OutOfMemory")) return true;
    return false;
}
