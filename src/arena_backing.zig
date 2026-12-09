//! The allocator behind the compiler's short-lived arenas and tables: the C heap, which
//! keeps the memory one frees for the next. `std.heap.page_allocator` maps fresh pages for
//! each piece of an arena, faults each page in and unmaps it at the arena's end: a native
//! build arena per body did 22,000 of each for 100k lines. A build with runtime safety keeps
//! the page allocator, which never maps an address it unmapped again soon, so a pointer
//! into an arena already freed faults there, where the C heap would hand its memory on.
//! With glibc, the size from which the C heap maps a block on its own rather than keep it
//! in the heap is fixed at start-up (`pinMallocThresholds` in `host/process.zig`).
const std = @import("std");
const builtin = @import("builtin");

pub const allocator = switch (builtin.mode) {
    .debug, .safe => std.heap.page_allocator,
    else => if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator,
};
