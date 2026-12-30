// What the files of `os/posix/` leave to the one OS, Linux or macOS: `kova_sys_*` as in `os/sys.h`,
// but in POSIX's own terms (descriptors, `pid_t`, `errno`), so nothing outside `os/` uses it. An OS
// that isn't POSIX has none of this.
#ifndef KOVA_POSIX_SYS_H
#define KOVA_POSIX_SYS_H

// ── Start-up, faults, descriptors, and the program itself ───────────────────────────────────
// `KOVA_SYS_MAP_STACK`: the `mmap` flags, beside anonymous and private, of a thread's
// alternate signal stack. 0 where the system has none.
// `KOVA_SYS_ALT_STACK`: the bytes of that stack, room for a fault handler's frames (64 KiB on
// Linux; 128 KiB, its `SIGSTKSZ`, on macOS).
// The part of `kova_sys_start` that is this OS's alone, and its result.
KOVA_SYS size_t kova_sys_start_os(bool testing);
// Sets the registers of `fault` from its `os`, the context a `SA_SIGINFO` handler is given.
KOVA_SYS void kova_sys_fault_registers(struct kova_sys_fault *fault);
//
// A wakeup's first word is its descriptor, a new one of which this gives, close-on-exec and
// nonblocking, or -1 with `errno` set.
KOVA_SYS int kova_sys_wakeup_new(void);
// `poll` finds it readable once it is posted, until this takes every post so far. May set `errno`.
KOVA_SYS void kova_sys_wakeup_take(const struct kova_sys_wakeup *w);
// The panic of a post or a take that the system refuses: C in the program has closed the wakeup's
// descriptor, or, on macOS, whose `fork` leaves a `kqueue` behind, the program goes on in a child. No
// post could end a wait on it any more, and `poll` never sleeps on it (`os/posix/io_syscalls.h`).
__attribute__((noreturn)) KOVA_SYS void kova_wakeup_gone(void);
// `fd`, or its copy above the standard streams' numbers where it has one of them (`os/posix/io_syscalls.h`).
static inline __attribute__((unused)) int kova_fd_above_stdio(int fd);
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
#ifdef KOVA_SYS_FORK_EXEC
// Where spawn lacks a working directory action or loses exec errors: start the child directly.
// `from` as in kova_process_spawn. Returns 0 or an errno.
KOVA_SYS int kova_sys_spawn(pid_t *pid, const char *path, char **argv, char **env, const char *cwd, bool own_group, const int from[3]);
#else
// `posix_spawn_file_actions_addchdir`: the child starts in the directory `path`. 0, or an
// `errno`. Linux: the `_np` name, glibc's and musl's. macOS: the plain name from macOS 26, the
// `_np` one before it.
KOVA_SYS int kova_sys_spawn_chdir(posix_spawn_file_actions_t *actions, const char *path);
#endif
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

// ── Threads ─────────────────────────────────────────────────────────────────────────────────
// How many CPUs the calling thread's affinity lets it run on, or 0 where the system can't tell or
// has none: the CPUs online then count (`kova_sys_cpus`).
KOVA_SYS size_t kova_sys_affinity_count(void);

// ── Process exit as a waitable event ────────────────────────────────────────────────────────
// Linux: a `pidfd`. macOS: a `kqueue` with `EVFILT_PROC` and `NOTE_EXIT`.
//
// A descriptor that `poll` finds readable once the child `pid` has ended, close-on-exec, or
// -1 where the system gives none: the caller then polls `waitpid`.
KOVA_SYS int kova_sys_process_event(pid_t pid);
// Sends the signal `number` to the child `pid`, whose event `event` is: through the event where
// the system can, so a process that took the pid since is never reached, else to `pid`, which
// stays the child's until the runtime reaps it. 0, or -1 with `errno` set.
KOVA_SYS int kova_sys_process_signal(int event, pid_t pid, int number);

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

#endif
