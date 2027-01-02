// Ordered runtime headers shared by object.c and the C stand-in probes: one translation unit,
// each path from this directory. `core/` is the runtime on every system; `os/` is what differs
// by OS, `os/sys.h` the interface each OS directory implements, `os/posix/` the systems that
// share POSIX; `arch/` what differs by processor. This file alone picks an OS's files and a
// processor's, by the compiler's predefined macros: `os/linux/` for Linux, `os/android/` for Bionic, `os/darwin/` for
// macOS and iOS, `os/windows/` for Windows, `os/browser/` for WebAssembly.
//
// Each system has one include list, in two halves around `core/`'s: what declares the system, which
// is all `core/` needs of it, and what implements it, which may use the whole of `core/`. So a new
// system adds its list, and changes neither another's nor `core/`'s. Where it lacks a subject
// (`os/sys.h`), its list has the file of `os/absent/` in place of its own.

// GCC before 14 has no `__has_feature`: there each feature the runtime asks about, a sanitizer or
// stack instrumentation, reads as off. A GCC sanitizer keeps the epoll backend off by GCC's own
// macros (`os/linux/io_backend.h`), so under one such GCC only the thread backend misses it.
#ifndef __has_feature
#define __has_feature(x) 0
#endif

// First, as the byte search's intrinsics headers declare heap functions, whose names a heap of the
// runtime's own takes (`os/posix/heap.h`).
#if defined(__x86_64__)
#include "arch/x86_64/find_byte.h"
#include "arch/x86_64/compare.h"
#include "arch/x86_64/fill.h"
#include "arch/x86_64/cpu.h"
#elif defined(__aarch64__)
#include "arch/arm64/find_byte.h"
#include "arch/arm64/compare.h"
#include "arch/arm64/fill.h"
#include "arch/arm64/cpu.h"
#elif defined(__wasm__)
#include "arch/wasm/find_byte.h"
#include "arch/wasm/compare.h"
#include "arch/wasm/fill.h"
#elif !defined(KOVA_INTERFACE_ONLY)
#error "the runtime has no arch/ files for this processor"
#endif

#include "arch/thread.h"

// ── What declares the system ────────────────────────────────────────────────────────────────
// Its last is the heap of the runtime's own blocks, where it isn't the C library's. Under a
// sanitizer the runtime's blocks are the C library's, which the sanitizer replaces:
// AddressSanitizer sees Kova's heap blocks only there, and ThreadSanitizer the heap's
// synchronization.
#if defined(__linux__)
#include "os/posix/system.h"
#if defined(__ANDROID__)
#include "os/android/system.h"
#else
#include "os/linux/io_backend.h"
#endif
#include "os/linux/system.h"
#include "os/sys.h"
#include "os/posix/sys.h"
#include "os/posix/failure.h"
#include "os/posix/waits.h"
#ifdef KOVA_LINK_PRIVATE_HEAP
#include "os/linux/heap.h"
#include "os/posix/heap.h"
#endif
#elif defined(__APPLE__)
#include "os/posix/system.h"
#include "os/darwin/system.h"
#include "os/darwin/io_backend.h"
#include "os/sys.h"
#include "os/posix/sys.h"
#include "os/posix/failure.h"
#include "os/posix/waits.h"
#if defined(KOVA_LINK_PRIVATE_HEAP) || (!__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer))
#include "os/posix/heap.h"
#endif
#elif defined(__wasm__) && !defined(KOVA_INTERFACE_ONLY)
#include "os/browser/system.h"
#include "os/sys.h"
// Without a C library, its heap is here, before `core/`'s own takes the names.
#ifndef __EMSCRIPTEN__
#include "os/browser/heap.h"
#endif
#elif defined(_WIN32) && !defined(KOVA_INTERFACE_ONLY)
#include "os/windows/system.h"
#include "os/windows/io_backend.h"
#include "os/sys.h"
#include "os/windows/failure.h"
#include "os/windows/waits.h"
#include "os/windows/heap.h"
#elif defined(KOVA_INTERFACE_ONLY)
// No system: `core/` read against the interface alone (the runtime's layout check).
#include "os/sys.h"
#else
#error "the runtime has no os/ files for this system"
#endif

// Only the Linux and macOS private heaps report fresh zero blocks.
#if defined(KOVA_SYS_OWN_HEAP) && ((defined(__linux__) && !defined(__ANDROID__)) || \
    (defined(__APPLE__) && !defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__)))
#define kova_heap_fresh_zero(p) kova__mi_fresh_zero(p)
#endif

// ── The runtime on every system ─────────────────────────────────────────────────────────────
// Native fibers must not keep TLS addresses across calls. The static Linux
// runtime can inline the lookup; other builds leave the TLS model to C.
#if !defined(KOVA_TASKS_SUSPEND) || defined(KOVA_SYS_THREAD_NEVER_SLEEPS)
#define KOVA_LOCAL_ACCESS(name) \
    static inline __attribute__((unused)) __typeof__(&(name)) name##_here(void) { return &(name); }
#elif defined(KOVA_BUNDLED_HEAP) && defined(KOVA_LOCAL_EXEC) && !defined(KOVA_INTERFACE_ONLY)
// The assembler names the variable directly, so C must emit it.
#define KOVA_LOCAL_USED __attribute__((used))
#define KOVA_LOCAL_ACCESS(name)                                                           \
    static inline __attribute__((unused)) __typeof__(&(name)) name##_here(void) {        \
        __typeof__(&(name)) p;                                                           \
        KOVA_LOCAL_EXEC(p, name);                                                        \
        return p;                                                                        \
    }
#else
#define KOVA_LOCAL_ACCESS(name) KOVA_FRESH_LOCAL(name, name)
#endif
#ifndef KOVA_LOCAL_USED
#define KOVA_LOCAL_USED
#endif
#define KOVA_LOCAL(type, name) \
    static _Thread_local type name KOVA_LOCAL_USED; \
    KOVA_LOCAL_ACCESS(name)

#include "core/diagnostic.h"
// `object.c`'s heaps, which take the C heap's names once the system's headers have declared
// them, before any runtime file allocates.
#ifdef KOVA_RUNTIME_HEAPS
#include "core/heap_growth.h"
#include "core/checked_heap.h"
#endif
#include "core/find.h"
#include "core/compare.h"
#include "core/move.h"
#include "core/fill.h"
#if defined(__x86_64__)
#include "arch/x86_64/teddy.h"
#include "arch/x86_64/utf8.h"
#elif defined(__aarch64__)
#include "arch/arm64/teddy.h"
#include "arch/arm64/utf8.h"
#elif defined(__wasm__)
#include "arch/wasm/teddy.h"
#endif
#include "core/teddy.h"
#if defined(__x86_64__)
#include "arch/x86_64/fault.h"
#elif defined(__aarch64__)
#include "arch/arm64/fault.h"
#elif defined(__wasm__)
#include "arch/wasm/fault.h"
#include "arch/wasm/cpu.h"
#endif
#include "core/core.h"
#include "core/bytes.h"
#include "core/text.h"
#include "core/files.h"
#include "core/sim.h"
#include "core/unicode_tables.h"
#include "core/graphemes.h"
#include "core/fmt.h"
#include "core/floats.h"
#include "core/simd.h"
#include "core/futex.h"
#include "core/stop.h"
#include "core/wait.h"
#ifdef KOVA_TRACE
#include "core/error_trace.h"
#endif
#include "core/group.h"
#include "core/turns.h"
#include "core/chan.h"
#include "core/mutex.h"
#include "core/clock.h"
#include "core/signals.h"
#include "core/locks.h"
#include "core/sim_process.h"
#include "core/streams.h"
#include "core/log.h"
#include "core/terminal.h"
#include "core/net.h"
#include "core/process.h"

// ── What implements the system ──────────────────────────────────────────────────────────────
#if defined(__linux__)
#ifdef KOVA_RUNTIME_HEAPS
#include "os/posix/checked_heap.h"
#endif
#if defined(__ANDROID__)
#include "os/android/sys.h"
#include "os/android/roots.h"
#else
#include "os/linux/native.h"
#endif
#include "os/linux/sys.h"
#include "os/posix/memory.h"
#include "os/posix/faults.h"
#include "os/posix/threads.h"
#include "os/posix/locale.h"
#include "os/linux/shadow_stack.h"
#if defined(__x86_64__)
#include "arch/x86_64/fiber.h"
#elif defined(__aarch64__)
#include "arch/arm64/fiber.h"
#endif
#include "os/linux/disk_now.h"
#include "os/posix/io_syscalls.h"
#include "os/posix/files.h"
#include "os/linux/entropy.h"
#include "os/linux/io_epoll.h"
#ifdef KOVA_CPU_FIBERS
#include "os/linux/cpu_fibers.h"
#endif
#include "os/linux/io_native.h"
#include "os/disk.h"
#include "os/posix/signal.h"
#include "os/posix/fslock.h"
#include "os/linux/streams.h"
#include "os/posix/streams.h"
#include "os/posix/last_words.h"
#include "os/posix/print.h"
#include "os/posix/tty.h"
#include "os/posix/net.h"
#include "os/linux/net.h"
#ifdef KOVA_SYS_FORK_EXEC
#include "os/linux/process.h"
#endif
#include "os/posix/process.h"
#include "os/posix/testdata.h"
// iOS device and simulator: share the macOS implementation except for processes, signal
// subscriptions and the controlling terminal. Use only public iOS APIs.
#elif defined(__APPLE__) && defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__)
#ifdef KOVA_RUNTIME_HEAPS
#include "os/posix/checked_heap.h"
#endif
#include "os/darwin/sys.h"
#include "os/posix/memory.h"
#include "os/posix/faults.h"
#include "os/posix/threads.h"
#include "os/posix/locale.h"
#include "os/posix/io_syscalls.h"
#include "os/posix/files.h"
#include "os/darwin/entropy.h"
#include "os/disk.h"
#include "os/absent/signal.h"
#include "os/posix/fslock.h"
#include "os/darwin/streams.h"
#include "os/posix/streams.h"
#include "os/posix/last_words.h"
#include "os/posix/print.h"
#include "os/absent/tty.h"
#include "os/darwin/roots.h"
#include "os/posix/net.h"
#include "os/darwin/net.h"
#include "os/absent/process.h"
#include "os/posix/testdata.h"
#elif defined(__APPLE__)
#ifdef KOVA_RUNTIME_HEAPS
#include "os/posix/checked_heap.h"
#endif
#include "os/darwin/sys.h"
#include "os/posix/memory.h"
#include "os/posix/faults.h"
#include "os/posix/threads.h"
#include "os/posix/locale.h"
#include "os/posix/io_syscalls.h"
#include "os/posix/files.h"
#include "os/darwin/entropy.h"
#include "os/disk.h"
#include "os/posix/signal.h"
#include "os/posix/fslock.h"
#include "os/darwin/streams.h"
#include "os/posix/streams.h"
#include "os/posix/last_words.h"
#include "os/posix/print.h"
#include "os/darwin/tty.h"
#include "os/posix/tty.h"
#include "os/posix/net.h"
#include "os/darwin/net.h"
#include "os/darwin/process.h"
#include "os/posix/process.h"
#include "os/posix/testdata.h"
#elif defined(__wasm__) && !defined(KOVA_INTERFACE_ONLY)
#include "os/browser/sys.h"
#include "os/browser/tasks.h"
#include "os/browser/print.h"
#include "os/absent/files.h"
#include "os/absent/streams.h"
#include "os/absent/tty.h"
#include "os/absent/net.h"
#include "os/absent/process.h"
#include "os/absent/signal.h"
#ifdef __EMSCRIPTEN__
#include "os/browser/emscripten.h"
#else
#include "os/browser/libc.h"
#endif
#elif defined(_WIN32) && !defined(KOVA_INTERFACE_ONLY)
#include "os/windows/text.h"
#include "os/windows/memory.h"
#include "os/windows/threads.h"
#include "os/windows/sys.h"
#include "os/windows/faults.h"
#include "os/windows/unwind.h"
#include "os/windows/console.h"
#include "os/windows/last_words.h"
#include "os/windows/print.h"
#include "os/windows/claims.h"
#include "os/windows/console_input.h"
#include "os/windows/paths.h"
#include "os/windows/access.h"
#include "os/windows/handles.h"
#include "os/windows/files.h"
#include "os/disk.h"
#include "os/windows/streams.h"
#include "os/windows/tty.h"
#include "os/windows/start.h"
#include "os/windows/process.h"
#include "os/windows/fslock.h"
#include "os/windows/testdata.h"
#include "os/windows/signal.h"
#include "os/windows/net.h"
#include "os/windows/roots.h"
#ifndef KOVA_LIBRARY
#include "os/windows/entry.h"
#endif
#endif
