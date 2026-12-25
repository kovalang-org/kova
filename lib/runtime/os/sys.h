// What each OS directory supplies to the rest of the runtime, `kova_sys_*`: one name per
// primitive, the same on every OS, implemented by `os/<os>/sys.h` (and, for `os/posix/`'s
// subjects, by the OS file of the same subject). Above it, the runtime is one translation unit
// on every OS; nothing outside `os/` names an OS, includes an OS header or makes a system call.
//
// Two kinds (the thick ones are files, not functions):
// - Thick, Kova-level operations whose shape differs by OS: files, processes, terminals,
//   networking, streams and signals, the `std::os` bodies of `os/posix/` on Linux and macOS.
//   A file there leaves what only one OS has to `os/posix/sys.h`. An OS may lack a subject
//   ("Subjects an OS may lack", below).
// - Thin, one primitive under every OS, declared here.
//
// `core/` still names a few things of POSIX's directly, from `os/posix/system.h`: threads and their
// locks (`pthread_*`), memory (`mmap`, `sysconf` and their like), a few numbers in the simulated world
// (`EPIPE`, `SIGKILL`), and a wakeup and what it waits for as descriptors (`kova_park_fds`,
// `core/wait.h`). An OS that isn't POSIX gives them names here first. The runtime's layout
// check lists every one and refuses another.
//
// `core/` puts a thread to sleep for a time or an event by the address waits, `kova_sys_wait` and
// `kova_sys_sleep` alone, beside joining a thread and the checking heap's `pthread_*` lock. An OS
// whose only thread may not block has to suspend the task before any of them; the runtime's own
// locks never bring it to one (`core/futex.h`).
#ifndef KOVA_SYS_H
#define KOVA_SYS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct kova_stop;

// Each is static, in the one translation unit, and may go unused in a build.
#define KOVA_SYS __attribute__((unused)) static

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
// 16 ms on Windows) or, on macOS, by the time the system slept meanwhile.
KOVA_SYS void kova_sys_address_wait_until(uint32_t *word, uint32_t expected, uint64_t until);
// Wakes up to `n` of the threads asleep on `word`. `errno` stays as it was, asleep or none.
KOVA_SYS void kova_sys_address_wake(uint32_t *word, int n);

// ── Wakeup ──────────────────────────────────────────────────────────────────────────────────
// Linux: an `eventfd`. macOS: a `kqueue` with an `EVFILT_USER` event. Windows: an
// auto-reset event.
//
// A descriptor that `poll` finds readable once posted, until drained; close-on-exec and
// nonblocking. -1, with `errno` set, when the system has none to give.
KOVA_SYS int kova_sys_wakeup_new(void);
// Posts a wakeup; one already pending makes this one a no-op.
KOVA_SYS void kova_sys_wakeup_post(int fd);
// Takes every wakeup posted so far.
KOVA_SYS void kova_sys_wakeup_drain(int fd);
// Gives the wakeup back; nothing may post to it or wait for it any more.
KOVA_SYS void kova_sys_wakeup_close(int fd);
// What one wait waits for, as each OS defines it. `core/wait.h` still fills it in, so on every
// OS it starts with `fd`, a wakeup or another descriptor; `events`, those wanted of it, such as
// `KOVA_SYS_READ`, that it has bytes to read or was posted; and `ready`, those that came. Linux
// and macOS: `poll`'s record and bits.
struct kova_sys_ready;
// Sleeps until one of the `n` in `on` is ready, which it marks there, or about `ms` milliseconds
// have passed: 0 only looks, -1 is no limit. It may return early for no reason, the records
// unmarked, or late, so the caller checks again what it waits for and reads the clock. Linux and
// macOS: `poll`. Windows: `WaitForMultipleObjects`, a high-resolution timer among them for `ms`,
// since its own limit ends up to 16 ms late.
KOVA_SYS void kova_sys_wait(struct kova_sys_ready *on, size_t n, int ms);

// ── Clocks ──────────────────────────────────────────────────────────────────────────────────
// Nanoseconds from a fixed start, never less than before: the clock of every deadline of the real
// OS. It ticks finer than a microsecond where the OS allows (a browser's doesn't), and whether it
// counts while the system sleeps is the OS's. Linux and macOS: `clock_gettime`'s clock
// `KOVA_SYS_MONOTONIC`. Linux: `CLOCK_MONOTONIC`, which stops while the system sleeps. macOS:
// `CLOCK_MONOTONIC_RAW` (`mach_continuous_time`), which counts then, as macOS's `CLOCK_MONOTONIC`
// does, but ticks with the processor's counter, where `CLOCK_MONOTONIC` ticks in whole
// microseconds (`CLOCK_UPTIME_RAW` ticks as finely but stops while the system sleeps).
KOVA_SYS uint64_t kova_sys_monotonic(void);
// The calendar's time: whole seconds since 1970-01-01T00:00:00Z, rounded down, into `*seconds`;
// the nanoseconds past them, the result. Linux and macOS: `CLOCK_REALTIME`.
KOVA_SYS uint32_t kova_sys_wall(int64_t *seconds);
// Sleeps for at least `ns` nanoseconds, a signal's interruption or not; time the system itself
// sleeps may not count. Linux and macOS: `nanosleep`.
KOVA_SYS void kova_sys_sleep(uint64_t ns);

// ── Threads ─────────────────────────────────────────────────────────────────────────────────
// The kernel's number of the calling thread, which `kova_sys_affinity_count` takes.
KOVA_SYS pid_t kova_sys_thread_id(void);
// Joins the thread `id` if it has ended: 0, `EBUSY` while it runs, or another error. A thread
// has ended once its key destructors have run too, so the join never waits for one. Linux:
// `pthread_tryjoin_np`. macOS: the kernel no longer knows the thread (`proc_pidinfo`).
KOVA_SYS int kova_sys_thread_try_join(pthread_t id);
// How many CPUs the thread numbered `tid` may run on (0 for the calling thread), or 0 where the
// system can't tell: its affinity, not a share of CPU time a container grants.
KOVA_SYS size_t kova_sys_affinity_count(pid_t tid);
// Names the calling thread, as `ps` and debuggers show it: at most 15 bytes. Linux:
// `PR_SET_NAME`. macOS: `pthread_setname_np`.
KOVA_SYS void kova_sys_thread_name(const char *name);
// Offers the CPU to another thread that is ready; it may do nothing. Linux and macOS:
// `sched_yield`.
KOVA_SYS void kova_sys_yield(void);

// ── Memory ──────────────────────────────────────────────────────────────────────────────────
// The bytes the runtime's heap gave for the block at `p`, at least those asked for: the static
// bundle's heap, whose `malloc` replaces the C library's, or the private heap (`os/posix/heap.h`).
KOVA_SYS size_t kova_sys_usable_size(void *p);
// Gives the pages of `[p, p + n)`, both on a page, back to the system, out of the resident set
// at once: their contents are dead, and the next touch finds zeroes. Linux: `MADV_DONTNEED`,
// which a huge page by request ignores; macOS, whose `madvise` leaves the pages resident
// (`MADV_DONTNEED` and `MADV_FREE` drop nothing, `MADV_FREE_REUSABLE` only the footprint): a
// fresh mapping over them, which a failure leaves as they were.
KOVA_SYS void kova_sys_drop_pages(void *p, size_t n);
// `n` bytes of fresh zeroed memory, committed a page at a time as it is first touched, never
// filled up front; NULL when the system gives none. Freed by `kova_sys_unmap`. Linux: an
// anonymous mapping without a reservation of swap, its pages never huge (a touch commits one
// page, not 2 MiB); under strict overcommit (`vm.overcommit_memory` 2) it still counts whole
// against the commit limit. macOS: an anonymous mapping.
KOVA_SYS void *kova_sys_map_zeroed(size_t n);
// Frees the whole of one such mapping, its `n` bytes at `p`. Linux and macOS: `munmap`.
KOVA_SYS void kova_sys_unmap(void *p, size_t n);

// ── Entropy ─────────────────────────────────────────────────────────────────────────────────
// The system's secure generator's bytes, all `n` at `p`.
// Linux: `getrandom`. macOS: `getentropy`. Windows: `ProcessPrng`. A browser: `crypto.getRandomValues`.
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
// the parts. Linux, macOS: `writev`. Windows: `WriteFile`. A browser: `console.error`.
struct kova_sys_part {
    const void *p;
    size_t n;
};
KOVA_SYS bool kova_sys_stderr(struct kova_sys_part *parts, size_t n, uint64_t *until);
// Makes `text` what the file `path` holds, as far as it can, from a fault handler too: the file a
// test's panic leaves its message in. Nothing where there are no files.
KOVA_SYS void kova_sys_note(const char *path, const char *text);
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
// limit raised from its default of 256 to `min(rlim_max, OPEN_MAX)`. Windows: sockets, a UTF-8
// console and no error dialogs. A browser: nothing.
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
// handler, on the last 64 KiB of the stack, which each thread sets aside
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
// stack overflows, until it ends. False where the system has none to give: an overflow there ends
// the process with no panic.
KOVA_SYS bool kova_sys_faults_thread(void);
// Whether the byte at `p` can be read, asked of the system, so a fault's handler may ask of
// memory that isn't mapped or readable; true where the system won't say.
KOVA_SYS bool kova_sys_readable(uintptr_t p);

// ── Subjects an OS may lack ─────────────────────────────────────────────────────────────────
// What `core/` asks of the terminal, signals and the disk. Every OS defines each: one that has the
// subject, in the subject's own file; one that lacks it, with the answer that ends each comment here.
// The disk's calls that take the runtime's strings, and the environment's, are in `core/files.h`, by
// the same rule.
struct kova_world;

// The terminal: puts back the mode a `tty::Terminal` changed. Every exit that skips drops calls it, a
// panic before it prints, so its message reads as the terminal showed it before; from a fault's
// handler too, so with no lock or allocation. No terminal: does nothing.
KOVA_SYS void kova_tty_put_back(void);

// Signals. A stop that `std::Stop.on` made has happened, or is dropped: it holds no signal any more.
// Does nothing for any other stop, or NULL. No signals: does nothing.
KOVA_SYS void kova_signals_let_go(struct kova_stop *s);
// The signal `number` came to `proc`, a process of the simulated world `w` (`struct kova_sim_proc`; NULL
// for the world's own): requests every stop of it that lists the signal, and gives how many.
// No signals: 0.
KOVA_SYS int kova_signals_request_sim(struct kova_world *w, const void *proc, uint8_t number);
// Whether a simulated process that has no stop for the signal `number` ignores it, as one of the OS
// does by default; any other ends it. No signals: false.
KOVA_SYS bool kova_signal_ignored_by_default(uint8_t number);

// The disk. Closes `file`, a file, pipe or socket; a failure is ignored, as a drop can't report one.
// No disk: does nothing.
KOVA_SYS void kova_real_close(int32_t file);
// The process `proc` of the simulated world `world` has ended: each `fs::Lock` it holds is let go of.
// No disk: does nothing.
KOVA_SYS void kova_fslock_proc_ends(const void *world, const void *proc);
// Frees what the table of locks keeps only for reuse, before the checking heap counts what is
// held. No disk: does nothing.
KOVA_SYS void kova_fslocks_release_idle(void);

// ── Development traces (`core/trace.h`) ────────────────────────────────────────────────────
// `KOVA_SYS_PC_START`, `KOVA_SYS_PC_STOP`: the names a linker gives the bounds of the section
// `kova_pc`, an image's table of its functions, as weak symbols (Linux: ELF's `__start_kova_pc`
// and `__stop_kova_pc`); `KOVA_SYS_PC_LABEL(start)` and `(end)` follow each in its
// declaration, an asm label where the linker's name is none C spells (macOS: Apple's linker's
// `section$start$__TEXT$__kova_pc`), else nothing. Undefined where the runtime uses none.

// ── For the epoll backend (`KOVA_INTERNAL_IO_EPOLL`, Linux's alone) ──────────────────────────
// Defined by `os/linux/` before their one caller: `kova_sys_kernel_tty(fd, dev)`, whether a
// character device is a terminal of the kernel's own, which readiness can wait for, and
// `kova_sys_shadow_stack_off()`, whether the kernel keeps no shadow stack (x86-64's CET, arm64's
// Guarded Control Stack) that the fiber switch (`arch/*/fiber.h`) couldn't keep in step.

#endif
