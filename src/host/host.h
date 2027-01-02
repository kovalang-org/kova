// What the compiler's process does with the operating system that Kova code can't say: the
// launch state taken before the runtime starts, signal dispositions, descriptors, exec and
// spawn, and the parent-death tie. Each call is one system step; what to do with it is decided
// in `host/*.kova`.
//
// `host/core/` and the system's own files under `host/os/` define them (`host.c`). What a system may
// lack, and what the functions below then answer, is in `os/sys.h`.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// The launch state, taken by a constructor before the runtime starts (`host/os/`): -1 where
// this process took none (not a command that starts programs), else 0, or an error, 1 for
// `LaunchState` and 2 for `LaunchFd`.
int32_t kovac_host_launch_status(void);
// Bit i: signal i of `kovac_host_set_launch_signal`'s three was ignored as the process started.
uint8_t kovac_host_launch_mask(void);
// Creation mask captured before the runtime starts, or -1 where not captured.
int32_t kovac_host_creation_mask(void);
// The inherited descriptors that stay open across exec, ascending.
size_t kovac_host_launch_fd_count(void);
int32_t kovac_host_launch_fd(size_t i);
// The loaded compiler build ID reservation (96 bytes).
void kovac_host_compiler_slot(uint8_t *out);
// This executable, as a helper runs it, into `out`; its length, `out_len` or more where it didn't fit.
size_t kovac_host_self(uint8_t *out, size_t out_len);
// Whether the open file backs this process's executable image.
bool kovac_host_is_self(int32_t fd);

// Puts back the open-file soft limit this process started with, which the runtime raises on
// macOS: what it starts inherits it.
void kovac_host_restore_open_files(void);

// The three signals the launch state keeps: 0 SIGPIPE, 1 SIGIO, 2 SIGCHLD.
void kovac_host_set_launch_signal(int32_t which, bool ignored);

// Whether `fd` is open and no program this process starts inherits it unasked.
bool kovac_host_closes_on_exec(int32_t fd);
void kovac_host_close(int32_t fd);
// close_range(first, last), `last` -1 for every one after: 0, 1 where the system has none or
// refuses it, 2 another failure.
int32_t kovac_host_close_range(int32_t first, int32_t last);
// This process's open descriptors, from its descriptor directory, without the directory's own:
// how many there are, the first `out_len` of them in `out`; -1 where the directory can't be read.
int64_t kovac_host_open_fds(int32_t *out, size_t out_len);

// Executes `words[0]` with the rest as its arguments and this process's environment: the
// words NUL-separated, `count` of them. Returns errno.
int32_t kovac_host_exec(const uint8_t *words, size_t words_len, size_t count);
// errno's name without its E ("NOENT"), into `out`; its length.
size_t kovac_host_errno_name(int32_t err, uint8_t *out, size_t out_len);
// errno's value: 0 ENOENT, 1 EACCES, 2 ENOTDIR, 3 EAGAIN.
int32_t kovac_host_errno_code(int32_t which);
// A server must reap its children on a broken pipe. Bytes written, 0 to
// retry after checking cancellation, -1 when the client has gone away.
int32_t kovac_host_lsp_write(const uint8_t *text, size_t len);
// Writes `text` to standard error with `write` alone.
void kovac_host_write_stderr(const uint8_t *text, size_t text_len);
_Noreturn void kovac_host_exit(int32_t status);
// Ends this process with that program's exit code, where one ended and the system's exit codes hold more than `main`
// returns; else it returns.
void kovac_host_end_as_program(void);

// This process's id.
int32_t kovac_host_pid(void);
// Holds a lifeline to `parent`: 0, 1 where the tie can't be made, 2 where `parent` is gone.
// `guard` is macOS's guard pipe, closed after unless `keep_open`.
int32_t kovac_host_hold(int32_t parent, int32_t guard, bool keep_open);
// macOS: the write end of this process's guard pipe, its guard started by the first call; -1
// where it can't start. -1 elsewhere, where no guard is needed.
int32_t kovac_host_guard(void);
// The guard's whole life (macOS); elsewhere it exits with 125.
_Noreturn void kovac_host_guard_main(int32_t parent, int32_t pipe);
// Linux: a filter that fails setting RLIMIT_CORE, before qemu-user is executed.
void kovac_host_core_limit_filter(void);
// The process environment: its entry count, entry `i` into `out` (its length).
size_t kovac_host_environ_count(void);
size_t kovac_host_environ_entry(size_t i, uint8_t *out, size_t out_len);

// Serial batch check only: saves the current directory and enters `path`. Returns the saved
// descriptor, or -errno. An overlapping or nested scope fails with EBUSY.
int32_t kovac_host_batch_enter(const uint8_t *path, size_t path_len);
// Restores the saved directory and consumes its descriptor. On error the batch must stop.
int32_t kovac_host_batch_restore(int32_t saved);

// Spawns `words[0]`, found on the PATH where it has no `/`, with the words as its argv (NUL-
// separated, `count`), `env` its environment (`env_count` entries; -1: this process's), in
// `cwd` (empty: this one's). `stdio[i]` for standard stream i: -1 inherit, -3 the null
// device, else that descriptor. `keep` descriptors stay open in it at their numbers. It starts
// with the signal mask this process started with. `exe_path`, if nonempty, overrides the selected
// executable but not argv[0].
// `group` starts a new process group on POSIX. With a trace instead, stop before exec and return the launcher errno in `exec_error`.
// The child's pid in `pid`; returns errno, except that Windows protection errors 225 and 4551
// retain their numbers (outside the range of UCRT errno).
int32_t kovac_host_spawn(const uint8_t *words, size_t words_len, size_t count, const uint8_t *env, size_t env_len,
                         int64_t env_count, const uint8_t *cwd, size_t cwd_len, const int32_t *stdio, size_t stdio_len,
                         const int32_t *keep, size_t keep_len, const uint8_t *exe_path, size_t exe_len,
                         void *trace, bool group, int32_t *pid, int32_t *exec_error);
// Waits for child `pid` (-1: any) and reaps it: its status in `status` (the system's word); errno.
int32_t kovac_host_wait(int32_t pid, int32_t *status);
// `kovac_host_wait` for a child `kovac_host_track` gave `slot`: it leaves the slot once it has ended
// and before it is reaped, so the slot never holds a pid that may be another process's.
// `program`: keep the exit code for `kovac_host_end_as_program` where `main` cannot return it whole.
int32_t kovac_host_wait_tracked(int32_t pid, int32_t slot, bool program, int32_t *status);
// fork(2), with children waitable from here on whatever SIGCHLD's disposition was.
int32_t kovac_host_fork(void);
// Waits for child `pid` to exit without reaping it; errno.
int32_t kovac_host_wait_exited(int32_t pid);
// Checks for exit without waiting or reaping, if an exit descriptor is unavailable.
bool kovac_host_exited(int32_t pid);
// A compiler leader that has exited but is still waitable. A signal ends its group too.
bool kovac_host_killed(int32_t pid);
void kovac_host_end_compiler(int32_t pid, bool interrupted);
// A wait status read: 0 exited (`*value` the code), 1 signalled (`*value` the signal), 2 other.
int32_t kovac_host_status_kind(int32_t status, int32_t *value);
// Sends child `pid`, not reaped yet, SIGKILL; SIGTERM.
void kovac_host_kill(int32_t pid);
void kovac_host_ask_to_end(int32_t pid);
// One byte on a guard's pipe: a normal stop, as opposed to the parent's death.
void kovac_host_stop_guard(int32_t fd);
// A close-on-exec pipe: its read end in fds[0]; errno.
int32_t kovac_host_pipe(int32_t *fds, size_t fds_len);
// read(2): bytes read, 0 at end of file, -errno.
int64_t kovac_host_read(int32_t fd, uint8_t *out, size_t out_len);
// Waits up to `timeout_ms` (-1: no limit) for one of `fds` to be readable or closed, or for
// `exit_watch`'s child to exit (-1: none): bit i of the result for fds[i], bit 31 for the exit;
// 0 at the timeout; -errno.
int64_t kovac_host_ready(const int32_t *fds, size_t fds_len, int32_t exit_watch, int32_t timeout_ms);
// A descriptor that becomes ready as child `pid` exits, without reaping it: a pidfd on Linux, a
// kqueue on macOS; -1 where it has exited already, -2 where none could be made.
int32_t kovac_host_exit_watch(int32_t pid);
// Linux: this process adopts its descendants' orphans; false where it can't.
bool kovac_host_subreaper(void);
// Monotonic clock.
uint64_t kovac_host_now_ns(void);
// User and system time (seconds, microseconds each) for self or waited-for children.
bool kovac_host_usage(bool children, int64_t *times, size_t times_len);
uint64_t kovac_host_cpu_ns(void);
// Three totals (cores, quota, busy microseconds), then system-specific
// state to check the next sample. Start with zeros; discard on failure.
size_t kovac_host_load_size(void);
bool kovac_host_load(uint64_t *out, size_t len);

// The signal scope: INT, QUIT, TERM and HUP, where not ignored, caught and forwarded to the
// children tracked; `scope_end` restores them and gives the first caught (0 for none). Of scopes
// within each other, the outermost does so.
void kovac_host_scope_begin(void);
int32_t kovac_host_scope_end(void);
// Tracks child `pid`; its slot, -1 where all are taken.
int32_t kovac_host_track(int32_t pid);
// Whether a caught signal is pending.
bool kovac_host_interrupted(void);
// Forgets the caught signal, ignoring the caught signals until the scope ends.
void kovac_host_forget(void);
// raise(sig), as its disposition is.
void kovac_host_raise(int32_t sig);
// From here on, a crash of this process, a panic, a fault or an `abort()`, first writes `line`,
// which ends in a newline, to standard error; it still ends as it would have.
void kovac_host_tell_crashes(const uint8_t *line, size_t line_len);

// Where a process this one started crashed (`os/darwin/crash_note.h`), on macOS; nothing elsewhere.
// Takes the crash messages of this process and of every one it starts from here on, so that no
// crash report is written; false where the system refuses.
bool kovac_host_note_crashes(void);
// The number of the next note.
uint64_t kovac_host_crash_mark(void);
// The first note on process `pid` numbered `from` or later, into `out`: its length, 0 for none.
// `from` moves past it. Its first line, of fields between tabs, is the signal, the exception
// and its two codes, the process's name and `pid`; then one for each frame: `at`, `lr` or `from`,
// the address and, where it is mapped, its region's address, the file offset there and the file.
size_t kovac_host_crash_note(uint64_t *from, int32_t pid, uint8_t *out, size_t out_len);
// The library and symbol of an address in the system's shared cache; its length, 0 for none.
size_t kovac_host_shared_code(uint64_t at, uint8_t *out, size_t out_len);

// The hosted helper's files. Linux: sealed memory files, the image's seals all four, the
// report's all but the write seal and one byte long; macOS: unlinked files, the report 16 bytes.
// What is mapped of the report: the setup byte, and at 8, on macOS, the address the image was loaded at.
#define KOVA_HOST_REPORT_SIZE 16
// Whether `fd` is a valid report.
bool kovac_host_report_valid(int32_t fd);
// Maps the report shared and writable, then closes `fd`; false where it can't be mapped.
bool kovac_host_report_map(int32_t fd);
// Writes the report's setup byte.
void kovac_host_report_set(uint8_t byte);
// The loaded image's base address, used to name a crash on macOS.
void kovac_host_report_loaded(uint64_t base);
void kovac_host_report_close(void);
// The image file's size; -1 where it isn't one (unsealed on Linux, not a regular file on macOS).
int64_t kovac_host_image_size(int32_t fd);
// Lend a stable file range to the reader only for this call.
typedef void (*kovac_store_reader)(void *, const uint8_t *, size_t);
void kovac_host_borrow(int32_t fd, size_t start, size_t end, kovac_store_reader read, void *state);
// pread(2) of `out_len` bytes at `offset`: bytes read, -errno.
int64_t kovac_host_read_at(int32_t fd, uint8_t *out, size_t out_len, uint64_t offset);
// Linux: the children of this process's main thread, as a subreaper adopts orphans there, but
// `leader`: how many, the first `out_len` in `out`; -1 where they can't be read. 0 elsewhere.
int64_t kovac_host_adopted(int32_t leader, int32_t *out, size_t out_len);

// glibc's malloc thresholds pinned: 512 KiB mapped on its own, a heap's top given back past 1 MiB
// free; nothing elsewhere.
void kovac_host_pin_malloc(void);
// The soft limit `which` of this process: 0 STACK, 1 AS, 2 DATA, 3 CPU, 4 FSIZE, 5 NOFILE,
// 6 NPROC; errno into `err`.
uint64_t kovac_host_soft_limit(int32_t which, int32_t *err);
// RLIMIT_FSIZE: its soft and hard limits into `soft` and `hard`; set to `soft` and `hard`. errno.
int32_t kovac_host_file_size_get(uint64_t *soft, uint64_t *hard);
int32_t kovac_host_file_size_set(uint64_t soft, uint64_t hard);
// SIGXFSZ ignored, or at its default; whether it was ignored before.
bool kovac_host_ignore_xfsz(bool ignored);

bool kovac_host_clone_range(int32_t dest, int32_t source, uint64_t start, uint64_t size);
// POSIX: permission bits of the output, -errno if its directory isn't writable or on error.
int32_t kovac_host_output_mode(int32_t file, int32_t dir);
// Linux: a close-on-exec memory file: its descriptor, -errno (-ENOSYS elsewhere).
int32_t kovac_host_memory_file(const char *name);
// pwrite(2) of all of `data` at `offset`: errno.
int32_t kovac_host_write_at(int32_t fd, const uint8_t *data, size_t data_len, uint64_t offset);
// Whether this process may execute `path` (access X_OK).
bool kovac_host_executable(const uint8_t *path, size_t path_len);

// The host's target: bit 0 for arm64 (else x86-64), the bits above it 0 for Linux, 1 for macOS, 2 for Windows.
int32_t kovac_host_machine(void);
// open(2) of `path` to read, close-on-exec: its descriptor, -errno.
int32_t kovac_host_open_read(const uint8_t *path, size_t path_len);

// Directory operations not exposed by the standard directory capability. Descriptors
// are close-on-exec; opening a child or removing an entry does not follow a symlink.
// `name` in the open directory `parent`, or the path `name` where that is -1: its descriptor, -errno.
int32_t kovac_host_open_dir(int32_t parent, const char *name);
int32_t kovac_host_mkdir_at(int32_t dir, const char *name, uint32_t mode);
// Takes the lock of the open directory `dir`: a descriptor that holds it until it closes, -EAGAIN where another holds
// it, or -errno.
int32_t kovac_host_dir_lock(int32_t dir);
// Whether the open file is the one `path` names, through links.
bool kovac_host_same_file(int32_t fd, const char *path);
bool kovac_host_is_dir_at(int32_t fd, const char *name);
// Moves the entry over `target`, or gives the file that second name, which must be free: errno, ETXTBSY where Windows
// lets nobody replace it while it runs or is open.
int32_t kovac_host_transfer_at(int32_t from, const char *name, int32_t to, const char *target, bool link);
// Swap two entries in one directory: 0, errno or -1 if exchange is unavailable.
int32_t kovac_host_exchange_at(int32_t dir, const char *name, const char *target);
// Removes a file or link, or an empty directory (`dir`): errno.
int32_t kovac_host_unlink_at(int32_t fd, const char *name, bool dir);
// Removes what the directory holds, as far as it can.
void kovac_host_clear_dir(int32_t fd);
// Create an exclusive staged file with all permission bits of an existing source.
int32_t kovac_host_open_rewrite(int32_t dir, const char *source, const char *staged);
// Writes the file through to the disk: errno.
int32_t kovac_host_sync_file(int32_t fd);
int32_t kovac_host_settle_file(int32_t fd);
// Open only a regular product, without following its last path component.
int32_t kovac_host_open_product(int32_t dir, const char *name, uint32_t *mode);
// Create an exclusive product stage under an already opened directory.
int32_t kovac_host_create_product(int32_t dir, const char *name, uint32_t mode);
int32_t kovac_host_set_file_mode(int32_t fd, uint32_t mode);
// The boot this is, in `id`'s 37 bytes: a UUID's 36 characters and a NUL. In `times`, the wall clock and the
// time since the boot, in nanoseconds. False where the system can't tell.
bool kovac_host_boot(uint8_t *id, size_t len, int64_t *times, size_t count);
// A regular file or directory owned by root, neither group- nor world- nor caller-writable.
bool kovac_host_root_owned(const char *path);
// stat(2) of `path` through links, or fstat(2) of `fd` where it is 0 or more, into `out`'s seven
// fields: the kind (0 block device, 1 character device, 2 directory, 3 pipe, 4 link, 5 file,
// 6 socket, 7 whiteout, 10 other), the inode, the size, the modification time's seconds and
// nanoseconds, then the status change time's; an eighth, where there is room, is the device. With `fd` -2
// it refuses a link, and a file system that isn't local (ENOTSUP). errno.
int32_t kovac_host_stat(const uint8_t *path, size_t path_len, int32_t fd, int64_t *out, size_t out_len);

// What a C compiler and the tools it runs looked for and opened. False: none of the rest is called.
bool kovac_host_trace_supported(void);
// In the tool about to run: stops until its observer has it; errno.
int32_t kovac_host_trace_stop(void *trace);
// An observer on a thread of its own: of process `pid`, or with 0 of the one `kovac_host_spawn` then starts
// with it. A driver can use a filter for just the calls that name a file. Links also check the
// executable at each exec stop.
enum { KOVAC_TRACE_ALL, KOVAC_TRACE_FILTER, KOVAC_TRACE_LINK, KOVAC_TRACE_LLD, KOVAC_TRACE_DIRECT };
void *kovac_host_trace_start(int32_t pid, int32_t mode);
// Waits for the tool's end: how many events there are, 0 where some may be missing,
// SIZE_MAX to retry a link without the observer.
size_t kovac_host_trace_join(void *trace);
// Event `at`: its path's length, the path in `path`, and its numbers in `words` (`include_trace.kova`).
size_t kovac_host_trace_event(const void *trace, size_t at, uint8_t *path, size_t room, int64_t *words, size_t count);
void kovac_host_trace_free(void *trace);

// The running fiber or pthread. Unknown bounds count as low.
bool kovac_host_stack_low(void);

// Pass the named export beside its borrows in a #c(blocks) wrapper. Returns zero
// after the callback finishes, or an errno if it could not start. Never retry here.
typedef void (*kovac_host_resume)(void *state, const void *options, void *result);
int32_t kovac_host_fresh_stack(kovac_host_resume resume, void *state, const void *options, void *result);

// Written type resolution borrows four mutable stores alongside its source and call.
typedef void (*kovac_written_resume)(void *, const void *, void *, void *, void *, void *);
int32_t kovac_host_fresh_written(kovac_written_resume resume, void *reader, const void *source,
                                 void *names, void *store, void *diags, void *call);

// A body check borrows both the source and its syntax arena read-only.
typedef void (*kovac_walk_resume)(void *, const void *, const void *, void *, void *);
int32_t kovac_host_fresh_walk(kovac_walk_resume resume, void *state, const void *source,
                              const void *arena, void *input, void *call);
