// Ordered runtime headers shared by object.c and the C stand-in probes: one translation unit,
// each path from this directory. `core/` is the runtime on every system; `os/` is what differs
// by OS, `os/sys.h` the interface each OS directory implements, `os/posix/` the systems that
// share POSIX; `arch/` what differs by processor. This file alone picks an OS's files and a
// processor's, by the compiler's predefined macros: `os/linux/` for Linux, `os/darwin/` for
// macOS.
#if !defined(__linux__) && !defined(__APPLE__)
#error "the runtime has no os/ files for this system"
#endif
// GCC before 14 has no `__has_feature`: there each feature the runtime asks about, a sanitizer or
// stack instrumentation, reads as off. A GCC sanitizer keeps the epoll backend off by GCC's own
// macros (`os/linux/io_backend.h`), so under one such GCC only the thread backend misses it.
#ifndef __has_feature
#define __has_feature(x) 0
#endif
#include "os/posix/system.h"
#if defined(__linux__)
#include "os/linux/system.h"
#elif defined(__APPLE__)
#include "os/darwin/system.h"
#endif
#include "os/sys.h"
#include "os/posix/failure.h"
#include "os/posix/last_words.h"
#include "core/diagnostic.h"
// The byte search's intrinsics headers declare heap functions too.
#if defined(__x86_64__)
#include "arch/x86_64/find_byte.h"
#include "arch/x86_64/compare.h"
#include "arch/x86_64/fill.h"
#elif defined(__aarch64__)
#include "arch/arm64/find_byte.h"
#include "arch/arm64/compare.h"
#include "arch/arm64/fill.h"
#else
#error "the runtime has no arch/ files for this processor"
#endif
// The heap of the runtime's own blocks, where it isn't the C library's. Under a sanitizer the
// runtime's blocks are the C library's, which the sanitizer replaces: AddressSanitizer sees
// Kova's heap blocks only there, and ThreadSanitizer the heap's synchronization.
#if defined(KOVA_LINK_PRIVATE_HEAP) || (defined(__APPLE__) && !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer))
#if defined(__linux__)
#include "os/linux/heap.h"
#endif
#include "os/posix/heap.h"
#endif
// `object.c`'s heaps, which take the C heap's names once the system's headers have declared
// them, before any runtime file allocates.
#ifdef KOVA_RUNTIME_HEAPS
#include "core/heap_growth.h"
#include "core/checked_heap.h"
#endif
#if defined(__linux__)
#include "os/linux/sys.h"
#include "os/linux/io_backend.h"
#elif defined(__APPLE__)
#include "os/darwin/sys.h"
#include "os/darwin/io_backend.h"
#endif
#include "os/posix/waits.h"
#include "core/find.h"
#include "core/compare.h"
#include "core/move.h"
#include "core/fill.h"
#if defined(__x86_64__)
#include "arch/x86_64/teddy.h"
#elif defined(__aarch64__)
#include "arch/arm64/teddy.h"
#endif
#include "core/teddy.h"
#if defined(__x86_64__)
#include "arch/x86_64/fault.h"
#elif defined(__aarch64__)
#include "arch/arm64/fault.h"
#endif
#include "os/posix/faults.h"
#include "core/core.h"
// The shadow stack, which the fiber switch can't keep in step (the epoll backend's, Linux's alone).
#if defined(__linux__)
#include "os/linux/shadow_stack.h"
#endif
#if defined(__x86_64__)
#include "arch/x86_64/fiber.h"
#elif defined(__aarch64__)
#include "arch/arm64/fiber.h"
#endif
#include "core/bytes.h"
#include "core/text.h"
#include "os/posix/io_syscalls.h"
#include "os/posix/files.h"
#if defined(__linux__)
#include "os/linux/entropy.h"
#elif defined(__APPLE__)
#include "os/darwin/entropy.h"
#endif
#include "core/sim.h"
#include "core/unicode_tables.h"
#include "core/graphemes.h"
#include "core/fmt.h"
#include "core/floats.h"
#include "core/simd.h"
#if defined(__x86_64__)
#include "arch/x86_64/cpu.h"
#elif defined(__aarch64__)
#include "arch/arm64/cpu.h"
#endif
#include "core/futex.h"
#include "core/stop.h"
#include "core/wait.h"
#ifdef KOVA_TRACE
#include "core/error_trace.h"
#endif
#include "core/group.h"
#include "core/turns.h"
#if defined(__linux__)
#include "os/linux/io_epoll.h"
#include "os/linux/io_native.h"
#endif
#include "os/posix/disk.h"
#include "os/posix/signal.h"
#include "core/chan.h"
#include "core/mutex.h"
#include "core/clock.h"
#include "os/posix/fslock.h"
#include "core/sim_process.h"
#if defined(__linux__)
#include "os/linux/streams.h"
#elif defined(__APPLE__)
#include "os/darwin/streams.h"
#endif
#include "os/posix/streams.h"
#include "os/posix/tty.h"
#include "os/posix/net.h"
#if defined(__linux__)
#include "os/linux/net.h"
#elif defined(__APPLE__)
#include "os/darwin/net.h"
#endif
#include "os/posix/process.h"
