// What each OS directory supplies to the rest of the runtime, `kova_sys_*`: one name per
// primitive, the same on every OS, implemented by `os/<os>/sys.h` (and, for `os/posix/`'s
// subjects, by the OS file of the same subject). Above it, the runtime is one translation unit
// on every OS; nothing outside `os/` names an OS, includes an OS header or makes a system call.
//
// Two kinds (the thick ones are files, not functions):
// - Thick, Kova-level operations whose shape differs by OS: files, processes, terminals,
//   networking, streams and signals, the `std::os` bodies of `os/posix/` on Linux and macOS.
//   A file there leaves what only one OS has to the functions below.
// - Thin, one primitive under every OS, declared here.
//
// `core/` still names a few POSIX calls directly, from `os/posix/system.h`: threads
// (`pthread_*`), memory (`mmap`, `munmap`, `mprotect`, `madvise`, `posix_memalign`, `sysconf`),
// and the checking heap's `realpath`. They are the thin interface's threads and memory on every
// POSIX system; an OS without them gives them names here first. The simulated world still uses a
// few of POSIX's numbers (`EPIPE`, `EFBIG`, `SIGPIPE`, `SIGKILL`). `core/` also still holds a wakeup
// and what it waits for as descriptors (`kova_park_fds`, `core/wait.h`).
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

// ── Process exit as a waitable event ────────────────────────────────────────────────────────
// Linux: a `pidfd`. macOS: a `kqueue` with `EVFILT_PROC` and `NOTE_EXIT`. Windows: the
// process's handle.
//
// A descriptor that `poll` finds readable once the child `pid` has ended, close-on-exec, or
// -1 where the system gives none: the caller then polls `waitpid`.
KOVA_SYS int kova_sys_process_event(pid_t pid);
// Sends the signal `number` to the child `pid`, whose event `event` is: through the event where
// the system can, so a process that took the pid since is never reached, else to `pid`, which
// stays the child's until the runtime reaps it. 0, or -1 with `errno` set.
KOVA_SYS int kova_sys_process_signal(int event, pid_t pid, int number);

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

// ── Files ───────────────────────────────────────────────────────────────────────────────────
// `KOVA_SYS_STAT_MTIME`: the `struct stat` field of the modification time, a `struct timespec`
// (Linux: `st_mtim`; macOS: `st_mtimespec`).
// `KOVA_SYS_STAT(path, st)`, `KOVA_SYS_REALPATH(path)`, `KOVA_SYS_CHMOD(path, mode)` and
// `KOVA_SYS_SET_MTIME(path, times)`: stat, realpath with a new buffer, chmod and utimensat
// from the working directory, following links. A slash requires a directory even through a
// link. Linux: the calls. macOS: ask the kernel for the full path, check stat's result,
// and check a slashed path before changing metadata or resolving its full path.
// `KOVA_SYS_RENAME_NOREPLACE(from_dir, from, to_dir, to)`: the native atomic exclusive
// rename between open directories, with no fallback on filesystems that refuse it.
// `KOVA_SYS_OPEN(path, flags, mode)`: `open`, with Linux's answer on every OS. With `O_CREAT`, a
// path whose last name, after any links at its end the open follows (none with `O_EXCL`), is
// followed by a slash is `EISDIR` once the directory above that name can be searched, and no
// file is made, where macOS gives `ENOTDIR` for a file of that name and `ENOENT` for none, and
// before macOS 26 follows a link to nothing and makes the file it names. Linux: the call, as
// `openat(AT_FDCWD, …)`.
// `KOVA_SYS_MKDIR(path, mode)`, `KOVA_SYS_SYMLINK(target, path)`, `KOVA_SYS_UNLINK(path)` and
// `KOVA_SYS_RENAME(from, to)`: the C library's call, with Linux's answer on every OS. Linux: the
// call. macOS's differs where a slash follows a path's last name, which then names a directory
// and, as Linux reads it, is never followed when a link has it, where macOS follows the link:
// its `mkdir` makes the directory a dangling link leads to, its `rmdir` removes the empty one a
// link leads to, its `rename` moves it or replaces it, and a file there is `ENOTDIR` to
// `mkdir` and `symlink`. So on macOS, with the slash, `mkdir` and `rename` drop the slashes
// (macOS's calls never follow a last link without them), `unlink` is `rmdir` without them,
// `rename` of a source that is no directory is `ENOTDIR`, and `symlink` where anything has the
// name `EEXIST`. And `unlink` of a last name `..`, whose directory holds the one before it, is
// `ENOTEMPTY` (macOS's `rmdir`: `EINVAL`), and `symlink` of an empty target `ENOENT` (macOS
// stores it). The two refusals that read the disk, `symlink`'s and `rename`'s, read it just
// before the call, and only for a name the slash follows: a change meanwhile gives the answer of
// a moment before, and no link at a last name is followed either way.

// ── Signals (thick, in `os/posix/` on Linux and macOS) ──────────────────────────────────────
// `kova_os_signal_number(variant)`: the OS's number of each `std::Signal` variant, which differ
// by OS (`SIGUSR1` is 10 on Linux, 30 on macOS); `kova_os_signal_last()`: the highest number a
// `std::Stop.on` can list.
// `KOVA_SYS_SIGNALS_IGNORED`: the numbers of the signals the OS ignores by default, a list
// separated by commas, which a simulated process ignores too where no stop holds them. Linux
// (signal(7)): `SIGCHLD`, `SIGCONT`, `SIGURG` and `SIGWINCH`. macOS (signal(3)): those, `SIGIO`,
// which ends a process on Linux, and `SIGINFO`, which Linux lacks.

// ── Entropy ─────────────────────────────────────────────────────────────────────────────────
// The system's secure generator's bytes, all `n` at `p`. `KOVA_SYS_ENTROPY_CALL`: the call it
// makes, which a panic names. Linux: `getrandom`. macOS: `getentropy`. Windows: `ProcessPrng`.
// A browser: `crypto.getRandomValues`.
KOVA_SYS kova_sys_error kova_sys_entropy(uint8_t *p, size_t n);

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

// ── For os/posix/'s subjects ────────────────────────────────────────────────────────────────
// `KOVA_SYS_MAP_STACK`: the `mmap` flags, beside anonymous and private, of a thread's
// alternate signal stack. 0 where the system has none.
// `KOVA_SYS_ALT_STACK`: the bytes of that stack, room for a fault handler's frames (64 KiB on
// Linux; 128 KiB, its `SIGSTKSZ`, on macOS).
// The part of `kova_sys_start` that is this OS's alone, and its result.
KOVA_SYS size_t kova_sys_start_os(bool testing);
// Sets the registers of `fault` from its `os`, the context a `SA_SIGINFO` handler is given.
KOVA_SYS void kova_sys_fault_registers(struct kova_sys_fault *fault);
//
// `environ`, the C library's environment, is POSIX's on every OS; where a shared library can't
// name it (macOS: `*_NSGetEnviron()`), the OS defines it as a macro.
//
// This program's own file: its path, absolute, with every link resolved, NUL-terminated on the
// C heap (`free`), or NULL with `errno` set. Linux: the target of `/proc/self/exe`. macOS:
// `proc_pidpath`.
KOVA_SYS char *kova_sys_executable(void);
// A directory in which each open descriptor's number names its file: `open` there opens the
// file anew, with an offset and access mode of its own, and `linkat` with `AT_SYMLINK_FOLLOW`
// gives it a name in a directory, even a file that has none. Linux: `/proc/self/fd`, which a
// container may lack, so a caller has a way without it. NULL where the system has none
// (macOS's `/dev/fd` opens a copy of the descriptor, as `dup` does).
KOVA_SYS const char *kova_sys_fd_dir(void);
// The controlling terminal, opened read-write, close-on-exec and not taken as a controlling
// terminal, as a descriptor `poll` waits on: -1 with `errno` set where there is none, or where
// none `poll` takes can be had. Linux: `/dev/tty`. macOS: the terminal's own device, which
// `/dev/tty` names (`poll` finds `/dev/tty` itself invalid there), else a copy of a standard
// stream open read-write on it.
KOVA_SYS int kova_sys_tty_open(void);
// A pipe, both ends close-on-exec: 0, or -1 with `errno` set.
KOVA_SYS int kova_sys_pipe(int ends[2]);
// `posix_spawn_file_actions_addchdir`: the child starts in the directory `path`. 0, or an
// `errno`. Linux: the `_np` name, glibc's and musl's. macOS: the plain name from macOS 26, the
// `_np` one before it.
KOVA_SYS int kova_sys_spawn_chdir(posix_spawn_file_actions_t *actions, const char *path);
// A file with no name in any directory, close-on-exec, that `kova_sys_anon_file_seal` can make
// read-only for good, or -1.
KOVA_SYS int kova_sys_anon_file(void);
KOVA_SYS void kova_sys_anon_file_seal(int fd);
// A connection the listener `fd` has, nonblocking and close-on-exec; -1 with `errno` as
// `accept`'s.
KOVA_SYS int kova_sys_accept(int fd);
// After `fsync`'s work: what the drive holds in its cache written too, where `fsync` leaves it
// there (macOS: `F_FULLFSYNC`). True if done; false where `fsync` alone is the way.
KOVA_SYS bool kova_sys_drive_flush(int fd);
// The HTTP disconnect watcher: `kova_stop_cancel(gone, KOVA_CANCELLED, NULL)` once the peer of
// the socket `fd` ends its side or the connection fails, once; unwatched before the socket or
// the stop goes. Each panics, naming `at`, where the system refuses.
KOVA_SYS void kova_sys_hangup_watch(int fd, void *gone, const char *at);
KOVA_SYS void kova_sys_hangup_unwatch(int fd, const char *at);
// Whether a read of a pipe can end at the stop even when another reader takes the bytes that
// made the pipe readable (Linux: at a deadline; macOS: at any stop). Then `kova_sys_pipe_read`
// reads it, never waiting past the stop, and gives `read`'s result: bytes, 0 at the end, or -1
// with `errno` set, `EAGAIN` or `EINTR` for none yet, after which the caller waits again through
// the stop; or -1 with `*stopped` the stop's reason if it came first.
KOVA_SYS bool kova_sys_pipe_stoppable(const struct kova_stop *stop);
KOVA_SYS ssize_t kova_sys_pipe_read(int fd, void *into, size_t count, const struct kova_stop *stop, uint8_t *stopped);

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
