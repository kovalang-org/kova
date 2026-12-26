// What a system supplies to the compiler's process (`host.c`). It is `host.h`'s functions but those
// `core/` defines, and the few below, which `core/` itself calls. What each function of `host.h` promises is
// said there; here is what may be missing. Nothing in `core/` names a system, includes a header of one
// or makes a system call.
//
// Rules for `os/<system>/`:
// - A failure is an `errno` of the C library: callers name it (`kovac_host_errno_name`) and compare it
//   (`kovac_host_errno_code`). Only `kovac_host_spawn` preserves Windows protection codes (see `host.h`).
// - A descriptor is an `int32_t`, -1 for none, and 0 to 2 are the standard streams wherever the
//   system has numbers of its own.
// - A child is an `int32_t` too, `host.h`'s `pid`, that `kovac_host_spawn` chooses: the callers only hand it
//   back, and to nothing once a wait has taken it. It may be a handle that the wait closes.
// - Before the runtime starts, a constructor takes the launch state into `kovac_host_launch`, by the
//   command word (`kovac_host_starts_programs`, `kovac_host_helper`). A system where a process inherits nothing that
//   its children must get back has an empty one from the first (`KOVA_HOST_LAUNCH_AT_FIRST`).
//
// A system may lack these subjects. Its list in `host.c` then has the file of `os/absent/` that
// answers for each, and the callers do without:
// - `crash_note.h`: `kovac_host_note_crashes`, `crash_mark`, `crash_note`, `shared_code`. Where a process this
//   one started crashed, told by the system. Only macOS.
// - `guard.h`: `kovac_host_guard`, `guard_main`. The process that ends a dead parent's children, where the
//   system has no tie of its own (`kovac_host_hold`). Only macOS.
// - `include_trace.h`: `kovac_host_trace_*`. The files a C compiler looked for: without them its
//   result isn't reused. Only Linux.
// - `linux.h`: `kovac_host_subreaper`, `adopted`, `core_limit_filter`, `memory_file`, `close_range`, `usage`,
//   `pin_malloc`: calls only Linux has, or answers only it needs.
#ifndef KOVA_HOST_SYS_H
#define KOVA_HOST_SYS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// ---- the runtime this executable is linked with ----

// The runtime owns the active fiber guard and the fault handler. Its private
// table in runtime/object.c belongs to this executable or library.
struct stack_hooks {
    int (*fiber_low)(uintptr_t);
    bool (*register_worker)(uintptr_t top, size_t reach);
    // Run before a panic's first line. A compiler may be built with an older runtime, whose
    // table ends before this (`panic_hook`).
    void (**panic_first)(void);
};

// That table, which the runtime puts in a section of its own, and the section's end. In a library,
// which binds only the table's start, the end may be null.
static const struct stack_hooks *kovac_host_hooks(void);
static const char *kovac_host_hooks_end(void);

// ---- stacks ----

struct stack_bounds {
    uintptr_t bottom, top;
};

// Sets `native_stack` to the bounds of the running thread's stack; false where the system can't tell.
// `kovac_host_fresh_stack` is the system's too: it runs `run_on_stack` on a new thread, with a
// `stack_call` that says how much of the stack's low end the system keeps, and waits for it.
static bool stack_bounds(void);

// ---- the compiler's own crash ----

// Has every fault and `abort()` call `crash_tell`, then end the process as it would have without.
// The runtime's own handler sees a bad access before that: a stack overflow is a panic.
static void kovac_host_catch_crashes(void);
// Waits about 10 ms; safe in a signal handler.
static void kovac_host_crash_pause(void);

#endif
