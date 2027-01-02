// What each OS directory supplies to the rest of the runtime, `kova_sys_*`: one name per
// primitive, the same on every OS, implemented by `os/<os>/sys.h` (and, for `os/posix/`'s
// subjects, by the OS file of the same subject). Above it, the runtime is one translation unit
// on every OS; nothing outside `os/` names an OS, includes an OS header or makes a system call.
//
// Two kinds (the thick ones are files, not functions):
// - Thick, Kova-level operations whose shape differs by OS: files, processes, terminals,
//   networking, streams and signals, in `os/posix/` on Linux and macOS.
//   A file there leaves what only one OS has to `os/posix/sys.h`. An OS may lack a subject
//   ("Subjects an OS may lack", below).
// - Thin, one primitive under every OS, declared here.
//
// `core/` names nothing of a system's but what is declared here: the runtime's layout check reads it
// over this file alone, for systems that aren't POSIX.
//
// `core/` puts a thread to sleep for a time or an event by the address waits and `kova_sys_wait`
// alone, beside joining a thread. An OS whose only thread may not block has to suspend the task
// before any of them; the runtime's own locks never bring it to one (`core/futex.h`).
#ifndef KOVA_SYS_H
#define KOVA_SYS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct kova_stop;

// Each is static, in the one translation unit, and may go unused in a build.
#define KOVA_SYS __attribute__((unused)) static

// ── The convention of generated code ────────────────────────────────────────────────────────
// How Kova's own code calls the runtime's entries and is called back by it. It is C's own, so this
// is empty, but on x86-64 Windows, whose `system.h` defines it: there a C compiler refuses to mix
// the two in what it sees. `KOVA_RT` has it. What it can't see is a pointer that generated code
// brings, so the type of each has this in it, wherever it comes from: an entry's parameter, a
// field, a cast. What C calls or is called by has none: the program's C, `std`'s, the system's,
// and the functions of the C library that generated code calls. `KOVA_ABI_APART` says that it isn't C's.
#ifndef KOVA_ABI
#define KOVA_ABI
#else
#define KOVA_ABI_APART 1
#endif

// `KOVA_RT` marks a function that generated code or the in-memory helper binds; `KOVA_EXPORT` alone,
// such a variable, or a function with a convention of its own. The file that includes the runtime
// defines the latter: `object.c` as exported, a C stand-in as private (`static`).
#define KOVA_RT KOVA_EXPORT KOVA_ABI

// ── Failures ────────────────────────────────────────────────────────────────────────────────
// 0, or the OS's own number of the failure, taken before another call can change it. Linux,
// macOS: an `errno`. Windows: a `GetLastError()`. A browser: a number its JavaScript gives.
// Outside `os/` it is compared with 0 and handed on; `kova_os_failure` alone reads it.
typedef int32_t kova_sys_error;
// The failure code of `e`, as `std::IoError.of` reads it: 1 no space, 2 not open, 3 the device,
// 4 another, 5 no such file, 6 permission denied, 7 the file exists, 8 a directory, 9 not a
// directory, 16 a directory not empty. `kova_failure_text` (`core/text.h`) gives a code's words,
// the same on every OS.
KOVA_SYS uint8_t kova_os_failure(kova_sys_error e);

// What the program's C reads of its last call's failure, which the runtime's own calls between
// two of the program's leave as they found it. Linux, macOS: `errno`. Windows: `errno` in `c`,
// `GetLastError()` in `os`.
struct kova_sys_c_error {
    int32_t c;
    uint32_t os;
};
KOVA_SYS struct kova_sys_c_error kova_sys_c_error(void);
KOVA_SYS void kova_sys_c_error_restore(struct kova_sys_c_error e);

// ── Wait on an address ──────────────────────────────────────────────────────────────────────
// Linux: a private futex. macOS: `os_sync_wait_on_address` and `os_sync_wake_by_address_*`.
// Windows: `WaitOnAddress` and `WakeByAddress*`.
//
// Sleeps while the 32-bit word at `word` reads `expected`, until a wake at its address; a wake
// may also come with nothing changed, so the caller reads the word again. A wake reads no
// memory at the address: it may come after the word is freed, and at worst wakes a later wait
// there spuriously.
KOVA_SYS void kova_sys_address_wait(uint32_t *word, uint32_t expected);
// The same, ending too for the time `until` on the monotonic clock (`kova_sys_monotonic`);
// `UINT64_MAX` for no time. The caller reads the clock again as it reads the word: the wait may
// end before `until`, as for any other wake, or after it, by a tick of the system's timer (up to
// 16 ms on Windows) or, on macOS and Windows, by the time the system slept meanwhile.
KOVA_SYS void kova_sys_address_wait_until(uint32_t *word, uint32_t expected, uint64_t until);
// Wakes up to `n` of the threads asleep on `word`. `errno` stays as it was, asleep or none.
static inline void kova_wake_check(void);
KOVA_SYS void kova_sys_address_release(uint32_t *word, int n);
KOVA_SYS void kova_sys_address_wake(uint32_t *word, int n) {
    kova_wake_check();
    kova_sys_address_release(word, n);
}

#if defined(KOVA_TASKS_SUSPEND) && !defined(KOVA_SYS_THREAD_NEVER_SLEEPS)
// True if a kernel sleeper received the wake instead of a suspended task.
KOVA_SYS bool kova_sys_address_wake_one(uint32_t *word);
#endif

// ── A thread's wakeup, and the wait beside it ───────────────────────────────────────────────
// A thread that waits for the OS (bytes, a child's end, a time) sleeps in `kova_sys_wait`, which
// another thread ends through the sleeper's wakeup. Under a task's park, that and the address wait
// are the only calls in which `core/` blocks a thread.
//
// A wakeup, of which only the OS reads the handles. Zeroed, it is none. No handle wider than
// 32 bits: Windows' have no more that count.
// Linux: an `eventfd`. macOS: a `kqueue` with an `EVFILT_USER` event. Both are descriptors above
// the standard streams' numbers, close-on-exec and nonblocking. Windows: an auto-reset event, and
// the high-resolution timer the thread's waits set. A browser: nothing, as its one wakeup is the
// event loop's scheduler; it stays zeroed.
struct kova_sys_wakeup {
    int32_t os[2];
#ifndef KOVA_SYS_THREAD_NEVER_SLEEPS
    uint32_t posts; // Deferred posts, drained before close (core/futex.h).
#endif
};
// Makes the wakeup `w`, unless it is made already. A failure leaves none. The C error stays as it
// was, here and in the calls below.
KOVA_SYS kova_sys_error kova_sys_wakeup_open(struct kova_sys_wakeup *w);
// Ends the wait under way on `w`, or else the next one, however many posts came before it; what
// the poster wrote before is visible after that wait. From any thread, while the caller keeps `w`
// from being closed. Drop runtime locks before making the sleeper ready
// to run. Linux: a `write`. macOS: a `kevent` that triggers
// the event. Windows: `SetEvent`. A browser: asks the event loop to run the scheduler later, unless
// it has been asked; the waiter is on a queue by then (`kova_wake`, `core/wait.h`), and the
// scheduler resumes it from there.
KOVA_SYS void kova_sys_wakeup_post(const struct kova_sys_wakeup *w);
// Gives the wakeup back, if there is one, and leaves none; nothing may post to it or wait on it
// any more. Where the program's C has closed its handle behind the runtime, a post, or a wait that
// finds out, panics: the wait would never sleep, or never end.
#ifndef KOVA_SYS_THREAD_NEVER_SLEEPS
static void kova_posts_end(struct kova_sys_wakeup *w);
#endif
KOVA_SYS void kova_sys_wakeup_close(struct kova_sys_wakeup *w);
// One thing a wait waits for beside the wakeup, in the OS's own terms. A file of `os/` fills it in;
// `core/` hands on a pointer to it. Linux and macOS: a descriptor and what is wanted of it.
// Windows: the handle of an operation's event or of a process. A browser: none; what an operation
// there completes puts the task on the scheduler's queue.
struct kova_sys_ready;
// The most of them one wait takes: a child's two pipes and its end are three. Windows waits for 64
// handles at once, the wakeup's two among them.
#define KOVA_SYS_READY_MAX 7
// Sleeps until `w` is posted, one of the `n` in `on` is ready, or the monotonic clock
// (`kova_sys_monotonic`) reads `until`; `UINT64_MAX` for no time, and one that has passed only
// looks. It takes the posts that ended it. With `w` NULL, and `n` 0, only the time ends it. It
// says nothing of what ended it and may end early for no reason, so the caller tries its operation
// again, and reads its stop and the clock. It starts and ends no operation. An absolute time, as
// the address wait's: a caller that is held up on its way here, or waits again, sleeps no longer
// for it, and only the system that counts a wait in milliseconds rounds to them.
// Linux and macOS: `poll`, to the next millisecond; for a time alone, the address wait, which
// is finer. Windows: `WaitForMultipleObjects`, the timer among its handles, since its own limit
// ends up to 16 ms late. macOS and Windows: late, as the address wait, by the time the system slept
// meanwhile. A browser: never reached, as its one thread may not block; the task is suspended before.
KOVA_SYS void kova_sys_wait(const struct kova_sys_wakeup *w, const struct kova_sys_ready *on, size_t n, uint64_t until);

// ── Clocks ──────────────────────────────────────────────────────────────────────────────────
// Nanoseconds from a fixed start, never less than before: the clock of every deadline of the real
// OS. It ticks finer than a microsecond where the OS allows (a browser's doesn't), and whether it
// counts while the system sleeps is the OS's. Linux and macOS: `clock_gettime`'s clock
// `KOVA_SYS_MONOTONIC`. Linux: `CLOCK_MONOTONIC`, which stops while the system sleeps. macOS:
// `CLOCK_MONOTONIC_RAW` (`mach_continuous_time`), which counts then, as macOS's `CLOCK_MONOTONIC`
// does, but ticks with the processor's counter, where `CLOCK_MONOTONIC` ticks in whole
// microseconds (`CLOCK_UPTIME_RAW` ticks as finely but stops while the system sleeps). Windows:
// `QueryPerformanceCounter`, which counts then.
KOVA_SYS uint64_t kova_sys_monotonic(void);

// A write to standard error: bytes written, zero for not ready, negative for failure.
// Try even with a stopped capability; never wait for room past its deadline.
KOVA_SYS int64_t kova_sys_log(const uint8_t *items, size_t count, const struct kova_stop *stop, const char *at);
// The calendar's time: whole seconds since 1970-01-01T00:00:00Z, rounded down, into `*seconds`;
// the nanoseconds past them, the result. Linux and macOS: `CLOCK_REALTIME`.
KOVA_SYS uint32_t kova_sys_wall(int64_t *seconds);

// ── Threads ─────────────────────────────────────────────────────────────────────────────────
// Linux and macOS: `pthread_*`. Windows: `CreateThread`, `stack` a reservation that is committed as
// it is touched. An OS with one thread, as a browser's page: a start always fails, the joins are
// never reached and the CPUs are 1.
//
// How a thread ends, each part given back by whoever made it, in this order:
// 1. What the shared runtime keeps for the thread: its wakeup, and its place among the idle threads
//    or its call's. Before `run` returns, on a thread the runtime started; on another, a library's
//    host's, before the outermost call into the library returns. It needs nothing of the OS's.
// 2. What the OS files set aside for it (`kova_sys_faults_thread`), once `run`, or a C thread's own
//    function, has returned. Linux and macOS: a `pthread` key's destructor, which C's threads run
//    too. Windows: nothing to give back, as it is a part of the thread's own stack.
// 3. The heap's part for the thread, whose blocks other threads may hold and free, whichever heap
//    it is. Linux and macOS: the C library's own work, or a key's destructor of mimalloc's.
//    Windows, where C's threads run no code of ours as they end: the executable's or DLL's
//    thread-detach callback. The loader calls it on each thread that ends while the module is
//    loaded, none that the process's end or the DLL's unloading finds running, and holds its own
//    lock then: the callback waits for no thread and loads nothing.
// 2 and 3 don't use each other, so either may come first. C's own thread-local destructors run
// among them and may call Kova: the heap serves a thread after its part is gone too, but an overflow
// of the stack may then end the process with no panic.
//
// A thread as its join knows it. Keep it in place from start through join.
struct kova_sys_thread {
    uintptr_t os;
#ifdef KOVA_SYS_THREAD_STATE
    KOVA_SYS_THREAD_STATE state;
#endif
};
// Runs `run(arg)`, whose result nobody reads, on a new thread with `stack` bytes of stack and what
// the system guards it with below; 0 for the system's usual size. `*id` is set by the time this
// returns, which may be after `run` has; nobody joins the thread where `id` is NULL, and it goes as
// it ends. On a failure nothing is left of it. (POSIX's own form of `run`: Windows wraps it, in a
// record its wrapper frees, or this does if the start fails.)
// A start serialized with admission or registration is allowed only when the
// new thread does not take the serializing lock on entry.
KOVA_SYS kova_sys_error kova_sys_thread_launch(struct kova_sys_thread *id, size_t stack, void *(*run)(void *), void *arg);
KOVA_SYS kova_sys_error kova_sys_thread_start(struct kova_sys_thread *id, size_t stack, void *(*run)(void *), void *arg) {
    kova_wake_check();
    return kova_sys_thread_launch(id, stack, run, arg);
}
// Waits until the thread has ended wholly, C's thread-local destructors too, and gives it back: what
// it wrote, the caller then reads. Once a thread, and never the calling one. Windows: nor from a
// `DllMain`, which holds the loader's lock that the ending thread needs.
KOVA_SYS kova_sys_error kova_sys_thread_join(const struct kova_sys_thread *id);
// The same if the thread has ended already; false, with nothing done, while it runs, as the calling
// thread does, or where the system can't say. One thread joins or asks at a time. Linux:
// `pthread_tryjoin_np`. Android: the kernel has cleared the joinable thread's id (`pthread_gettid_np`).
// macOS and iOS: a dead send right to the thread (`mach_port_type`). Windows:
// `WaitForSingleObject` for no time.
KOVA_SYS bool kova_sys_thread_try_join(const struct kova_sys_thread *id);
// How many CPUs the calling thread may run on, at least 1: its affinity, not a share of CPU time a
// container grants. It allocates nothing. Linux: `sched_getaffinity`, else the CPUs online, as on
// macOS, which has no affinity. Windows: the thread's own group's.
KOVA_SYS size_t kova_sys_cpus(void);
// Arm64 instruction features in Linux HWCAP bit positions. Systems where
// they are part of the target define KOVA_SYS_ARM_EXTENSIONS_ALWAYS instead of probing.
#if defined(__aarch64__) && !defined(KOVA_SYS_ARM_EXTENSIONS_ALWAYS)
KOVA_SYS unsigned kova_sys_arm_features(void);
#endif
// From now on a fork runs `before` on the thread that forks, then `after` on it and on the child's
// one thread: a lock `before` takes is never left held in the child by a thread it doesn't have.
// Linux and macOS: `pthread_atfork`, in a library too: glibc drops both as it is unloaded, and macOS
// never unloads an image with thread-locals, as the runtime's. Windows, a browser: nothing forks, so
// nothing to do.
KOVA_SYS void kova_sys_at_fork(void (*before)(void), void (*after)(void));
// Names the calling thread, as `ps` and debuggers show it: at most 15 bytes. Linux:
// `PR_SET_NAME`. macOS: `pthread_setname_np`. Windows: `SetThreadDescription`.
KOVA_SYS void kova_sys_thread_name(const char *name);
// Offers the CPU to another thread that is ready; it may do nothing. Linux and macOS:
// `sched_yield`.
KOVA_SYS void kova_sys_yield(void);

// ── Memory ──────────────────────────────────────────────────────────────────────────────────
// The bytes the runtime's heap gave for the block at `p`, at least those asked for: the static
// bundle's heap, whose `malloc` replaces the C library's, or the private heap (`os/posix/heap.h`).
KOVA_SYS size_t kova_sys_usable_size(void *p);
// A block of that heap of `n` bytes at a multiple of `alignment`, a power of 2 of at least 16; NULL
// when out of memory. `free` frees it, and `realloc` may move it to a lesser alignment. Linux and
// macOS: `posix_memalign`. Windows: mimalloc's own. A browser: its heap's.
KOVA_SYS void *kova_sys_alloc_aligned(size_t n, size_t alignment);
// The bytes of a page, by which the calls below count: a power of 2, at least 4 KiB, the same as
// long as the process runs; from a fault's handler too. Linux and macOS: `sysconf`, as arm64 has
// pages of 16 or 64 KiB. Windows: 4 KiB; a mapping starts on 64 KiB. A browser: 64 KiB.
KOVA_SYS size_t kova_sys_page(void);
// The pages of `[p, p + n)`, both on a page, in memory that can be written, hold nothing any more:
// the system may take them back, out of the resident set at once. The memory stays the caller's and
// can be written; what it reads before that is unspecified, zeroes or the old bytes, so there is no
// failure to report. Linux: `MADV_DONTNEED`, which a huge page by request ignores; macOS, whose
// `madvise` leaves the pages resident (`MADV_DONTNEED` and `MADV_FREE` drop nothing,
// `MADV_FREE_REUSABLE` only the footprint): a fresh mapping over them, which a failure leaves as
// they were. Windows: `DiscardVirtualMemory`, which keeps them committed: decommitted, they might not
// be had again. A browser: nothing, as its memory only grows.
KOVA_SYS void kova_sys_drop_pages(void *p, size_t n);
// `n` bytes of fresh zeroed memory on pages of their own, committed a page at a time as it is first
// touched, never filled up front; NULL when the system gives none. It starts at a multiple of
// `alignment`, a power of 2; for more than a page's, `n` is whole pages. Freed by `kova_sys_unmap`.
// Linux: an anonymous mapping without a reservation of swap, its pages never huge (a touch commits
// one page, not 2 MiB); under strict overcommit (`vm.overcommit_memory` 2) it still counts whole
// against the commit limit. macOS: an anonymous mapping. Both cut a larger alignment out of a larger
// mapping. Windows, which can't free a part of one: `VirtualAlloc`, or `VirtualAlloc2` given an
// alignment above 64 KiB, reserved and committed at once, so it counts whole against the commit limit.
// A browser: a block of its heap, filled with zeroes.
KOVA_SYS void *kova_sys_map(size_t n, size_t alignment);
// `KOVA_SYS_CAN_DENY`, a constant each system's own `system.h` defines: 1 where memory can be denied,
// as on Linux, macOS and Windows; 0 in a browser, where `core/` never calls this:
//
// Ends all access to one whole mapping, its `n` bytes at `p`, until it is unmapped: a read or write
// faults (`kova_sys_faults_start`) at the address it was of. The bytes are lost, and their pages the
// system's again. False when the system refuses: all of it can be read and written as before. Linux:
// `mprotect`, then `MADV_DONTNEED`. macOS: `mprotect`, then a fresh mapping over it. Windows:
// `VirtualFree` with `MEM_DECOMMIT`, which keeps the addresses. A browser: false.
KOVA_SYS bool kova_sys_deny(void *p, size_t n);
// Frees one whole mapping, denied or not, its `n` bytes at `p`. Linux and macOS: `munmap`. Windows:
// `VirtualFree` with `MEM_RELEASE`, which takes whole mappings alone. A browser: its heap's `free`.
KOVA_SYS void kova_sys_unmap(void *p, size_t n);

// ── Entropy ─────────────────────────────────────────────────────────────────────────────────
// The system's secure generator's bytes, all `n` at `p`.
// Linux: `getrandom`. macOS and iOS: `CCRandomGenerateBytes`. Windows: `ProcessPrng`. A browser: `crypto.getRandomValues`.
KOVA_SYS kova_sys_error kova_sys_entropy(uint8_t *p, size_t n);
// The name of that call, which a panic gives.
KOVA_SYS const char *kova_sys_entropy_call(void);

// ── The locale ──────────────────────────────────────────────────────────────────────────────
// What C's `printf` writes between a number's whole part and its fraction, on this thread: `.`
// unless the program's C chose another locale. Linux and macOS: `nl_langinfo`. Windows:
// `localeconv`. A browser: `.`.
KOVA_SYS const char *kova_sys_decimal_point(void);

// ── The end of the program, and its last words ──────────────────────────────────────────────
// Writes the parts to standard error, in order, with no lock, allocation or `io`, from a fault
// handler too: as one write where the OS can. False once standard error fails or stays full for
// a second in all: the caller then writes no more. `*until` is 0 at a message's first call and
// the OS's own after: that second is the message's, however many calls it takes. It may change
// the parts. Linux, macOS: `writev` or a per-call nonblocking write. Windows: `WriteFile`,
// which nothing can end. A panic's watchdog ends the process after one second of printing.
// Without it (out of memory, under the loader lock, or not a panic) the write can wait
// indefinitely. A browser: `console.error`.
struct kova_sys_part {
    const void *p;
    size_t n;
};
KOVA_SYS bool kova_sys_stderr(struct kova_sys_part *parts, size_t n, uint64_t *until);
// Makes `text` what the file `path` holds, as far as it can, from a fault handler too: the file a
// test's panic leaves its message in. Nothing where there are no files.
KOVA_SYS void kova_sys_note(const char *path, struct kova_sys_part text);
// Ends the process by `SIGABRT`, as a panic does, the same on every OS: no stdio stream is
// flushed and no `atexit` work runs, so output C buffered is dropped, and no stdio lock is
// taken by a thread that may hold one or have faulted. Linux: `abort()`, which glibc and musl
// end so. macOS: Apple's `abort()` flushes every stream first, so its last steps alone:
// `SIGABRT`'s default disposition, every other signal blocked, `SIGABRT` sent to the thread.
__attribute__((noreturn)) KOVA_SYS void kova_sys_abort(void);

// ── Start-up ────────────────────────────────────────────────────────────────────────────────
// What a program or a test does first on this OS, once; a library's host never does. Linux and
// macOS: a write to a closed pipe is an error, not the end of the program, and how a child ended
// can be read, whoever started this process with those signals ignored; macOS also: the open-file
// limit raised from its default of 256 to `min(rlim_max, OPEN_MAX)`. Windows: no error dialogs.
// A browser: nothing.
//
// `testing`, a test process: no core file, even through a piped core handler, no dialog, and no
// debugger attaching unprivileged; how it ends and the panic's note stay. Best effort.
//
// The most bytes the main thread's stack, the caller's, can grow to; 0 if the system won't say.
// `kova_sys_stack` gives them too, but on Linux at the price of three more system calls.
KOVA_SYS size_t kova_sys_start(bool testing);

// ── The running stack ───────────────────────────────────────────────────────────────────────
// The calling thread's stack: the lowest address it can grow to and its bytes from there up,
// above every frame of it, all of which are mapped down to its frames; both 0 if the system
// won't say. After `kova_sys_start`, where there is one. Not for a fault's handler. Linux: the main
// thread's by its limit, another's by `pthread_getattr_np`. macOS: `pthread_get_stackaddr_np` and
// `pthread_get_stacksize_np`. Windows: `GetCurrentThreadStackLimits`. A browser: the running task's
// own, in linear memory.
struct kova_stack {
    uintptr_t lo;
    size_t size;
};
KOVA_SYS struct kova_stack kova_sys_stack(void);

// ── Faults and stack overflow ───────────────────────────────────────────────────────────────
// Linux and macOS: SIGSEGV and SIGBUS, on an alternate stack each thread has. Windows: a vectored
// handler, on the last part of the stack, which each thread sets aside
// (`SetThreadStackGuarantee`). A browser: none; a bad access or an overflow is a trap that only
// JavaScript sees, and address 0 can be read.
//
// Where a fault interrupted the thread: the address it couldn't reach, and the instruction, stack
// and frame pointers. `link`: the link register, which holds a function's return address until its
// frame record does (arm64's `x30`); 0 where the processor has none. `os`: the OS's whole record
// of the thread, for a trace walker of the OS's own (Windows' `CONTEXT`, which unwinding by its
// tables takes; Linux and macOS: the `ucontext_t`); `core/` never looks in it. All of it lasts as
// long as the handler runs.
struct kova_sys_fault {
    uintptr_t address, ip, sp, fp, link;
    const void *os;
};
// A program's start-up, on its main thread: from now on each fault of a thread is `handler`'s, which
// decides by the address. It ends the process, or returns, and the fault then goes to whoever
// handled it before, as if there were no `handler`. An OS with no faults never calls it. A library
// never calls this: its host's handlers are its own.
KOVA_SYS void kova_sys_faults_start(void (*handler)(const struct kova_sys_fault *));
// As another thread first runs the program's code: room for the handler to run when that thread's
// stack overflows, until it ends, whoever started it ("Threads", above). False where the system has
// none to give: an overflow there ends the process with no panic. Nor does a library call this.
KOVA_SYS bool kova_sys_faults_thread(void);
// Whether the byte at `p` can be read, asked of the system, so a fault's handler may ask of
// memory that isn't mapped or readable; false where the system won't say.
KOVA_SYS bool kova_sys_readable(uintptr_t p);

// ── Subjects an OS may lack ─────────────────────────────────────────────────────────────────
// What `core/` asks of files, processes, the network, the terminal and signals: the real ones alone, as
// a simulated world has all of them on every OS, in `core/`. Every OS defines each name: one that has
// the subject, in the subject's own file; one that lacks it, by listing the file of `os/absent/` in that
// one's place (`prelude.h`), with the answer the name's comment gives for that. Most are `kova_real_*`,
// declared with the shared part of their subject: `core/files.h` (the disk's names and the environment),
// `core/streams.h` (open files), `core/locks.h`, `core/terminal.h`, `core/net.h`, `core/process.h` and
// `core/signals.h`. The rest are here. A body of `std::os`'s that has no simulated half, as an open or a
// listing of the real disk, or printing, is the OS's whole: without its subject, 4, another failure, or no
// variable of that name.
//
// The files, each a subject that can be absent apart, but that an OS with a disk or processes has streams,
// to read, write and close what they open:
// - `files.h`: the disk and its locks, the environment, the working directory and a test's files.
// - `streams.h`: open files, pipes and standard input, by their numbers.
// - `print.h`: standard output and standard error.
// - `tty.h`, `net.h`, `process.h`, `signal.h`.
struct kova_world;

// The terminal: puts back the mode a `tty::Terminal` changed. Every exit that skips drops calls it, a
// panic before it prints, so its message reads as the terminal showed it before; from a fault's
// handler too, so with no lock or allocation. No terminal: does nothing.
KOVA_SYS void kova_tty_put_back(void);

// How the system numbers signals (`core/signals.h`), one of two, which each system's own `system.h`
// defines: `KOVA_SYS_BSD_SIGNALS`, BSD's numbers (macOS and iOS), or `KOVA_SYS_LINUX_SIGNALS`, Linux's.
// A simulated world uses them even on systems without signal subscriptions.

// How the system reads a path, for `std::path`: `KOVA_SYS_WINDOWS_PATHS`, which each system's own `system.h` defines
// as 1 (Windows) or 0 (`/` alone separates, and is the root), one without a disk too.

// The streams. Closes `file`, a file or a pipe; a failure is ignored, as a drop can't report one.
// No streams: does nothing.
KOVA_SYS void kova_real_close(int32_t file);

// The disk. Copies the folder at `path`, a package's `testdata`, into the simulated world `w` before its test
// starts: 0, also where nothing is there, or the failure. A package that has none gives no `path`, NULL or
// empty. No disk: 4 for a `path`, as the test would find no files where its package has some.
KOVA_SYS uint8_t kova_testdata_load(struct kova_world *w, const char *path, const char *at);

// ── Development traces (`core/trace.h`) ────────────────────────────────────────────────────
// `KOVA_SYS_PC_START`, `KOVA_SYS_PC_STOP`: the names a linker gives the bounds of the section
// `kova_pc`, an image's table of its functions, as weak symbols (Linux: ELF's `__start_kova_pc`
// and `__stop_kova_pc`); `KOVA_SYS_PC_LABEL(start)` and `(end)` follow each in its
// declaration, an asm label where the linker's name is none C spells (macOS: Apple's linker's
// `section$start$__TEXT$__kova_pc`), else nothing. Undefined where the runtime uses none.
//
// `KOVA_SYS_UNWINDS`: defined where C keeps no chain of frame pointers, as on x86-64 Windows: a trace then
// walks the stack by the calls below, and `system.h` defines `struct kova_sys_walk`, which a trace copies.
#ifdef KOVA_SYS_UNWINDS
struct kova_sys_walk;
// Starts at the caller of the function that calls this or, in a fault's handler, of the function that the
// fault interrupted.
KOVA_SYS void kova_sys_walk_start(struct kova_sys_walk *w, const struct kova_sys_fault *fault);
// The address in the next function outwards that its call returns to, or 0 after the last. `*frame`: that function's
// frame pointer where it is Kova's, above all it keeps in its frame.
KOVA_SYS uintptr_t kova_sys_walk_next(struct kova_sys_walk *w, uintptr_t *frame);
#endif

// ── Tasks that suspend (`KOVA_TASKS_SUSPEND`) ────────────────────────────────────────────────
// Defined where a real `io`'s task that waits has its stack suspended, and its thread runs another
// task meanwhile; elsewhere each task has a thread. An OS's `io_backend.h` decides, ahead of this
// file. What does it is a transport, which supplies the names below and `struct kova_io_worker`, a
// thread's scheduler, of which `core/` holds a pointer alone. Linux: fibers over `epoll`
// (`os/linux/io_epoll.h`, `io_native.h`), on up to four threads. A browser: its one thread.
//
// - A task runs on one thread from its start to its end.
// - To enqueue, wake or post only schedules, never running a task or a scheduler: the caller may
//   hold a lock of the runtime's, as a channel's, a group's or the stops'.
// - No such lock is held while a task is suspended. So where one thread runs every task, `cpu`
//   blocks' too, each lock is free as it is taken, and neither the address waits nor `kova_sys_wait`
//   are reached; an address wake still is, and finds nobody.
// - A wake posts only into an empty inbox, and not where `kova_wake_is_local`. So a scheduler that
//   sleeps, or goes back to its event loop, does so with its inbox and its queue of tasks empty, or
//   has asked for its next turn itself: nobody else will.
// - The C error stays as it was, but for what a C call it runs does to it.
//
// `core/wait.h` has what a transport works with: `kova_io_group`, set on a thread whose waits
// suspend; `struct kova_wait_wake`, a worker's inbox of woken waits; and `kova_park_source`, the
// park. A wait's `struct kova_waiter` is on its task's stack, `{.owner = &inbox, .active = true}`. One
// taken from the inbox (`kova_wake_unlink`, under the inbox's lock) ends if it is `notified` or its
// stop has a reason; else its stop has a new time to wait for (`kova_stop_until`). As a wait ends,
// `kova_wait_retire`, before its task runs again. `struct kova_io_locals` (`core/mutex.h`) is what a
// switch saves beside the stack, and `kova_io_guard` (`core/core.h`) the running stack's limits; as a
// stack is freed, `kova_stack_asked` is zeroed, or another at its address would take its limits.
#ifdef KOVA_TASKS_SUSPEND
struct kova_task;
struct kova_group;
struct kova_waiter;
struct kova_wait_wake;
struct kova_word_lock;

// As a block opens group `g`, on the opener's stack and any thread, before any task of it: sets
// `g->io_worker` where its tasks are the transport's; one left NULL gives each a thread. `real_io`: on
// a real `io`; else `g` is in a simulated world (`g->world`), which keeps its own turns, or on a `cpu`.
// On the single thread (`KOVA_SYS_THREAD_NEVER_SLEEPS`), the CPU pool queues its tasks through
// `kova_io_enqueue` too. No lock of the runtime's is held.
KOVA_SYS void kova_io_open(struct kova_group *g, bool real_io, const char *at);
// Queues `t`, of a group with an `io_worker`, to run by `kova_task_run` on a stack of its own, after
// those of its group queued before it on the same worker. `t->queued`, NULL here, is the queue's link,
// and NULL again as `t` leaves it. On a thread of the transport's, which may hold the group's lock.
KOVA_SYS void kova_io_enqueue(struct kova_task *t, const char *at);
// A task of `g` that is queued and hasn't started, taken off the queue for the join of `g` to run on
// its own stack, the running one; NULL for the join to park. So a block that divides its work needs
// no stack for each join, where a transport runs `cpu` tasks. NULL too where that stack has too
// little room left for a task, or the thread's turn is up. For a group with an `io_worker`, its lock
// held. `kova_io_task_site` then comes on the opener's stack, and a wait of the task's suspends that
// stack, the join with it. The epoll backend: always NULL.
KOVA_SYS struct kova_task *kova_io_help(struct kova_group *g);
// The end of any group, a thread's or a simulated world's too, on its opener's thread with no lock
// held: gives back what was set up for `g`, if anything. Its tasks have ended, but the stack of one
// that ended on another thread may not be left yet.
KOVA_SYS void kova_io_end(struct kova_group *g);

// Suspends the running task, which holds `lock` and found under it that it has to wait, until a
// notification through `*subscription`, or until `stop` (NULL for none) stops or its time comes; it
// may return early, as its callers look again. `lock` is let go meanwhile, and held again on return. By
// `kova_park_source`.
KOVA_SYS void kova_io_park_notified(struct kova_word_lock *lock, struct kova_waiter **subscription, const struct kova_stop *stop, const char *at);
// Suspends it until the monotonic clock reads `until` (`UINT64_MAX`: no time), or `stop` stops or its
// time comes. Never less: this is a sleep, whose caller doesn't look again, so a timer that ends early
// is set again. No lock is held.
KOVA_SYS void kova_io_park_until(const struct kova_stop *stop, uint64_t until, const char *at);
// Where one thread runs every task, also `cpu`'s (`KOVA_SYS_THREAD_NEVER_SLEEPS`): lets the others go on
// if the running one has had its turn. It comes as a task locks, joins, or asks whether it has stopped,
// which one may ask again and again until another has done something. No lock of the runtime's is held.
#ifdef KOVA_SYS_THREAD_NEVER_SLEEPS
KOVA_SYS void kova_io_switch(void);
#endif
#ifndef KOVA_CPU_FIBERS
// Whether this thread is the one that empties the inbox `wake`, and is sure to before it next sleeps
// or goes back to the event loop: a wake then needs no post. False is never wrong. On any thread,
// under `wake`'s lock and the waker's.
KOVA_SYS bool kova_wake_is_local(const struct kova_wait_wake *wake);

// Takes over `kova_thread_go(kova_cpu_worker, t, t->at)`, the start of a thread for the `cpu` task
// `t`, to make it soon and off the running task's stack; false to have it made at once. On any
// thread, which may hold the group's lock.
KOVA_SYS bool kova_io_defer_cpu_start(struct kova_task *t);
#endif
// Runs `run(args)`, C that may block, to its end on another thread, the running task suspended
// meanwhile and `kova_io_c_current` (`core/mutex.h`) naming the locks it holds. False, with nothing
// run, where the caller is to run it itself, as on a thread whose waits don't suspend. No lock of the
// runtime's is held. A browser: false.
KOVA_SYS bool kova_io_c_call(void (*run)(void *), void *args, const char *at);

#ifdef KOVA_TRACE
// For a note on a task that holds its thread too long; either may do nothing, and comes on any
// thread. The first, as a task starts, on the stack it runs on: its name and `spawn` line, a record
// the compiler emits, possibly in read-only data.
struct kova_io_site {
    const char *fn, *at;
};
KOVA_SYS void kova_io_task_site(const struct kova_io_site *site);
// Before and after a thread sleeps for a lock of the runtime's.
KOVA_SYS void kova_io_hold_word_wait(void);
#endif
#endif

// ── For the fiber switch (`arch/*/fiber.h`) and Linux's streams ──────────────────────────────
// Defined by `os/linux/` before their one caller: `kova_sys_kernel_tty(fd, dev)`, whether a
// character device is a terminal of the kernel's own, which readiness can wait for, and
// `kova_sys_shadow_stack_off()`, whether the kernel keeps no shadow stack (x86-64's CET, arm64's
// Guarded Control Stack) that the fiber switch couldn't keep in step.

#endif
