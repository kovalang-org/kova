// `std::process` operations: `std::os`'s
// `process_start`, `process_output`, `child_*`, `process_pipe` and `process_find`. On the
// real OS a child is `posix_spawn`'s, its program looked up by `std` in the `PATH` of the
// child's own environment, since `posix_spawnp` reads this program's. A child wait parks on
// its `pidfd` if available, alongside the stop, timer and any capture pipes. A child `std` lets go of while
// it runs, dropped or detached, goes to the reaper, a thread that takes its end, so no drop
// waits and no zombie is left. A simulated world's children are `sim_process.h`'s: each
// function here takes the world, or a child's, and gives a simulated one's there.
#include <sys/wait.h>

// glibc and musl declare this only under `_GNU_SOURCE`.
int mkostemp(char *name, int flags);

// This program's own file in every simulated world, `testing::SIMULATED_EXECUTABLE`.
#define KOVA_SIM_EXECUTABLE "/work/program"

// `os::process_pid(world)`: a simulated world's, `KOVA_SIM_PID`, or a child's.
KOVA_RT uint32_t kova_os_process_pid(void *world, const char *at) {
    if (world == NULL) return (uint32_t)getpid();
    return kova_sim_proc_now(kova_sim_here(world, at))->pid;
}

// `os::process_executable(world, mut out)`: `kova_sys_executable`'s path on the real OS.
KOVA_RT uint8_t kova_os_process_executable(void *world, kova_string *out, const char *at) {
    if (world == NULL) {
        char *path = kova_sys_executable();
        if (path == NULL && errno == ENOMEM) kova_panic("out of memory", at);
        if (path == NULL) return kova_os_failure(errno);
        const size_t len = strlen(path);
        kova_drop_string(out);
        *out = (kova_string){(const uint8_t *)path, len, len + 1};
        return 0;
    }
    kova_sim_here(world, at);
    kova_drop_string(out);
    *out = kova_clone_string(KOVA_STRING(KOVA_SIM_EXECUTABLE, sizeof KOVA_SIM_EXECUTABLE - 1), at);
    return 0;
}

// Whether `s` holds a NUL, which C would read as its end.
static bool kova_has_nul(kova_string s) {
    return s.len > 0 && memchr(s.ptr, 0, s.len) != NULL;
}

// 0 where the program, its arguments, its working directory where it has one, and each
// change to its environment can reach C as they are, else 4, another failure: a NUL, or a
// name that is empty or holds `=`.
static uint8_t kova_process_valid(kova_string program, const kova_string *args, size_t arg_count, const kova_string *steps, const kova_string *values, size_t step_count, kova_string cwd) {
    if (kova_has_nul(program) || (cwd.ptr != NULL && kova_has_nul(cwd))) return 4;
    for (size_t i = 0; i < arg_count; i++) {
        if (kova_has_nul(args[i])) return 4;
    }
    for (size_t i = 0; i < step_count; i++) {
        if (steps[i].ptr[0] == '*') continue;
        const kova_string name = {steps[i].ptr + 1, steps[i].len - 1, 0};
        if (name.len == 0 || memchr(name.ptr, '=', name.len) != NULL || kova_has_nul(name) || kova_has_nul(values[i])) return 4;
    }
    return 0;
}

// An environment as `execve` takes it: `NAME=value` strings on the heap, `NULL` after them.
struct kova_env {
    char **vars;
    size_t count;
};

// The variables of `e` but those named `name`.
static void kova_env_remove(struct kova_env *e, kova_string name) {
    size_t kept = 0;
    for (size_t i = 0; i < e->count; i++) {
        char *v = e->vars[i];
        if (strncmp(v, (const char *)name.ptr, name.len) == 0 && v[name.len] == '=') {
            free(v);
        } else e->vars[kept++] = v;
    }
    e->count = kept;
}

// This program's environment, the changes, valid (`kova_process_valid`), applied in order.
static struct kova_env kova_env_of(const kova_string *steps, const kova_string *values, size_t step_count, const char *at) {
    size_t n = 0;
    while (environ[n] != NULL) n++;
    struct kova_env e = {kova_alloc((n + step_count + 1) * sizeof(char *), at), 0};
    for (size_t i = 0; i < n; i++) {
        e.vars[e.count++] = kova_c_path(KOVA_STRING(environ[i], strlen(environ[i])), at);
    }
    for (size_t i = 0; i < step_count; i++) {
        const kova_string name = {steps[i].ptr + 1, steps[i].len - 1, 0};
        if (steps[i].ptr[0] == '*') {
            for (size_t k = 0; k < e.count; k++) free(e.vars[k]);
            e.count = 0;
            continue;
        }
        kova_env_remove(&e, name);
        if (steps[i].ptr[0] != '+') continue;
        char *v = kova_alloc(name.len + values[i].len + 2, at);
        memcpy(v, name.ptr, name.len);
        v[name.len] = '=';
        if (values[i].len > 0) memcpy(v + name.len + 1, values[i].ptr, values[i].len);
        v[name.len + 1 + values[i].len] = 0;
        e.vars[e.count++] = v;
    }
    e.vars[e.count] = NULL;
    return e;
}

static void kova_env_free(struct kova_env e) {
    for (size_t i = 0; i < e.count; i++) free(e.vars[i]);
    free(e.vars);
}

// Whether a file this program may run, a regular one, is at `path`.
static bool kova_runnable(const char *path) {
    struct stat st;
    return KOVA_SYS_STAT(path, &st) == 0 && S_ISREG(st.st_mode) && kova_disk_access(path, X_OK) == 0;
}

// The program `name`, which holds no `/`, as the environment `e` finds it: the first
// absolute entry of its `PATH` with a file this program may run of that name, a new C string;
// NULL where none has it, or there is no `PATH`. An entry that isn't absolute, `.` or an empty
// one, is skipped, as Go's `ErrDot`: it would run whatever the working directory holds.
static char *kova_process_lookup(kova_string name, struct kova_env e, const char *at) {
    const char *path = NULL;
    for (size_t i = 0; i < e.count; i++) {
        if (strncmp(e.vars[i], "PATH=", 5) == 0) path = e.vars[i] + 5;
    }
    if (path == NULL) return NULL;
    for (const char *entry = path;;) {
        const char *end = strchr(entry, ':');
        const size_t len = end == NULL ? strlen(entry) : (size_t)(end - entry);
        if (len > 0 && entry[0] == '/') {
            char *full = kova_alloc(len + name.len + 2, at);
            memcpy(full, entry, len);
            full[len] = '/';
            if (name.len > 0) memcpy(full + len + 1, name.ptr, name.len);
            full[len + 1 + name.len] = 0;
            if (kova_runnable(full)) return full;
            free(full);
        }
        if (end == NULL) return NULL;
        entry = end + 1;
    }
}

// A file that holds the `n` bytes at `p`, read-only, at its start, with no name: a sealed
// `kova_sys_anon_file`, else, or where the system refuses one, a temporary file removed once
// open, under `$TMPDIR` as `os::mkdtemp`'s, and opened again read-only by its name first. Its
// descriptor, or -1 with `errno` set.
static int kova_process_bytes(const uint8_t *p, size_t n) {
    int fd = kova_sys_anon_file();
    int read_only = -1;
    const bool sealed = fd >= 0;
    if (!sealed) {
        kova_string dir;
        if (!kova_env(KOVA_STRING("TMPDIR", 6), &dir) || dir.len == 0 || dir.ptr[0] != '/') dir = KOVA_STRING("/tmp", 4);
        struct kova_bytes name = {0};
        kova_put(&name, dir.ptr, dir.len);
        kova_puts(&name, "/kova-stdin.XXXXXX");
        kova_putc(&name, 0);
        fd = mkostemp(name.f_items, O_CLOEXEC);
        if (fd >= 0) {
            read_only = open(name.f_items, O_RDONLY | O_CLOEXEC);
            unlink(name.f_items);
        }
        kova_bytes_free(name);
        if (fd < 0) return -1;
    }
    for (size_t done = 0; done < n;) {
        const ssize_t w = write(fd, p + done, n - done);
        if (w < 0 && errno == EINTR) continue;
        if (w < 0) {
            const int e = errno;
            close(fd);
            if (read_only >= 0) close(read_only);
            errno = e;
            return -1;
        }
        done += (size_t)w;
    }
    if (sealed) kova_sys_anon_file_seal(fd);
    // Read-only, opened again by its name or else through `kova_sys_fd_dir`, at offset 0; where
    // neither can be reached, the same file, at its start, which a seal keeps from being written.
    const char *fds = kova_sys_fd_dir();
    if (read_only < 0 && fds != NULL) {
        char self[64];
        snprintf(self, sizeof self, "%s/%d", fds, fd);
        read_only = open(self, O_RDONLY | O_CLOEXEC);
    }
    if (read_only >= 0) {
        close(fd);
        return read_only;
    }
    lseek(fd, 0, SEEK_SET);
    return fd;
}

// A pipe, both ends closed in a child's `exec`, numbered past the standard streams: 0, or -1
// with `errno` set.
static int kova_process_pipe(int ends[2]) {
    if (kova_sys_pipe(ends) != 0) return -1;
    ends[0] = kova_fd_above_stdio(ends[0]);
    ends[1] = kova_fd_above_stdio(ends[1]);
    if (ends[0] >= 0 && ends[1] >= 0) return 0;
    const int e = errno;
    for (int i = 0; i < 2; i++) {
        if (ends[i] >= 0) close(ends[i]);
        ends[i] = -1;
    }
    errno = e;
    return -1;
}

// Reads what each pipe of `fds` holds now into `got`, the one of the same place, without
// waiting: a pipe at its end, or failing, is closed, and its place set to -1.
static void kova_process_drain(int fds[2], struct kova_bytes got[2], bool done) {
    for (int i = 0; i < 2; i++) {
        size_t left = SIZE_MAX;
#ifdef KOVA_INTERNAL_IO_EPOLL
        if (fds[i] >= 0 && kova_io_native_active()) {
            // Check exit/stop and give other work a turn even with a busy
            // writer. After exit, bound the last drain to the bytes queued
            // now: a descendant may still be writing past the child's exit.
            left = 65536;
            if (done) {
                int queued, r;
                do r = ioctl(fds[i], FIONREAD, &queued);
                while (r < 0 && errno == EINTR);
                left = r == 0 ? (size_t)queued : SIZE_MAX;
            }
        }
#else
        (void)done;
#endif
        while (fds[i] >= 0 && left != 0) {
            kova_bytes_reserve(&got[i], 65536);
            const size_t room = kova_bytes_tail_room(&got[i]);
            const ssize_t n = read(fds[i], (uint8_t *)got[i].f_items + got[i].f_count, room < left ? room : left);
            if (n > 0) {
                got[i].f_count += (size_t)n;
                left -= (size_t)n;
                continue;
            }
            if (n < 0 && errno == EINTR) continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
            close(fds[i]);
            fds[i] = -1;
        }
    }
}

// Collect only the owned child. With a pidfd, avoid looking up its numeric
// PID again after another waiter has taken the exit. Without pidfd wait
// support, ownership of the unreaped child keeps its PID from being reused.
static pid_t kova_process_wait(pid_t pid, int pidfd, int *status) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (pidfd >= 0) {
        siginfo_t info = {0};
        int r;
        // Linux P_PIDFD (5.4+), even with older libc headers.
        do r = waitid((idtype_t)3, (id_t)pidfd, &info, WEXITED | WNOHANG);
        while (r < 0 && errno == EINTR);
        if (r == 0) {
            if (info.si_pid == 0) return 0;
            // Translate CLD_EXITED/KILLED/DUMPED into Linux waitpid status.
            if (status != NULL) *status = info.si_code == CLD_EXITED ? info.si_status << 8
                : info.si_status | (info.si_code == CLD_DUMPED ? 0x80 : 0);
            return info.si_pid;
        }
        if (errno != EINVAL && errno != ENOSYS && errno != EPERM && errno != EACCES) return -1;
    }
#else
    (void)pidfd;
#endif
    pid_t w;
    do w = waitpid(pid, status, WNOHANG);
    while (w < 0 && errno == EINTR);
    return w;
}

// The reaper: a thread of its own, started by the first child it is given, that takes the
// end of each child `std` has let go of, so none is left a zombie: one dropped while it
// ran, after its `SIGKILL`, and one detached, whenever it ends. Nothing waits for it: a
// child stuck in the kernel holds only its place here. It sleeps on each child's `pidfd`
// (with none, Linux before 5.3, it asks every 10 ms), and asks for its own children only,
// by pid, never for any child, which a host of a library may take itself.
struct kova_reaped {
    pid_t pid;
    int pidfd;
};

KOVA_STATE struct {
    // A leaf: nothing else is locked while it is held.
    pthread_mutex_t lock;
    bool started;
    // Its wake fd, read, then write end: the same wakeup (`kova_sys_wakeup_new`).
    int wake[2];
    struct kova_reaped *items;
    size_t count;
    size_t capacity;
} kova_reaper = {PTHREAD_MUTEX_INITIALIZER, false, {-1, -1}, NULL, 0, 0};

static void *kova_reaper_main(void *arg) {
    (void)arg;
    // Every signal blocked: one sent to the process is a thread of the program's to take.
    sigset_t all;
    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, NULL);
    struct pollfd *p = NULL;
    size_t room = 0;
    for (;;) {
        pthread_mutex_lock(&kova_reaper.lock);
        for (size_t i = 0; i < kova_reaper.count;) {
            struct kova_reaped *c = &kova_reaper.items[i];
            const pid_t w = kova_process_wait(c->pid, c->pidfd, NULL);
            // Ended, or its end taken where this program can't read it: let go.
            if (w == c->pid || w < 0) {
                if (c->pidfd >= 0) close(c->pidfd);
                *c = kova_reaper.items[--kova_reaper.count];
                continue;
            }
            i++;
        }
        const size_t n = kova_reaper.count;
        if (n + 1 > room) {
            room = 2 * (n + 1);
#ifdef KOVA_CHECKED_HEAP
            p = kova_resize(p, room, sizeof *p, kova_heap_reaper_site);
#else
            p = kova_resize(p, room, sizeof *p, "the reaper of std::process");
#endif
        }
        p[0] = (struct pollfd){kova_reaper.wake[0], POLLIN, 0};
        int ms = -1;
        for (size_t i = 0; i < n; i++) {
            // A negative fd, a child with no `pidfd`, `poll` passes over.
            p[i + 1] = (struct pollfd){kova_reaper.items[i].pidfd, POLLIN, 0};
            if (kova_reaper.items[i].pidfd < 0) ms = 10;
        }
        pthread_mutex_unlock(&kova_reaper.lock);
        // Only this thread closes a `pidfd` it holds, so each polled is open.
        poll(p, (nfds_t)n + 1, ms);
        kova_sys_wakeup_drain(kova_reaper.wake[0]);
    }
    return NULL;
}

// Gives the reaper the child `pid`, sent its end or detached, and its `pidfd`, -1 for none,
// which the reaper closes.
static void kova_reaper_take(pid_t pid, int pidfd, const char *at) {
    pthread_mutex_lock(&kova_reaper.lock);
    if (!kova_reaper.started) {
        kova_reaper.wake[0] = kova_reaper.wake[1] = kova_fd_above_stdio(kova_sys_wakeup_new());
        if (kova_reaper.wake[0] < 0) kova_panic("the system can't make a file descriptor for the reaper of std::process", at);
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        pthread_t id;
        const int e = kova_program_thread_create(&id, &attr, kova_reaper_main, NULL);
        pthread_attr_destroy(&attr);
        if (e != 0) kova_panic("the system can't start the thread of the reaper of std::process", at);
        kova_reaper.started = true;
    }
    if (kova_reaper.count == kova_reaper.capacity) {
        kova_reaper.capacity = kova_reaper.capacity == 0 ? 8 : 2 * kova_reaper.capacity;
#ifdef KOVA_CHECKED_HEAP
        kova_reaper.items = kova_resize(kova_reaper.items, kova_reaper.capacity, sizeof *kova_reaper.items, kova_heap_reaper_site);
#else
        kova_reaper.items = kova_resize(kova_reaper.items, kova_reaper.capacity, sizeof *kova_reaper.items, at);
#endif
    }
    kova_reaper.items[kova_reaper.count++] = (struct kova_reaped){pid, pidfd};
    pthread_mutex_unlock(&kova_reaper.lock);
    kova_sys_wakeup_post(kova_reaper.wake[1]);
}

// A child `std::process` started: a `process::Child`'s, and `run`'s while it runs.
struct kova_child {
    pid_t pid;
    // Its `pidfd`, -1 where the system has none.
    int pidfd;
    bool own_group;
    // Running, as far as this program knows; ended, its end taken by a wait into `status`;
    // or gone: detached, given to the reaper, or its end taken where this program can't read
    // it, as by a host of a library that ignores `SIGCHLD`, so its pid may be another's.
    enum { KOVA_CHILD_RUNNING, KOVA_CHILD_ENDED, KOVA_CHILD_GONE } state;
    int status;
    // `run`'s: the read ends of the pipes its standard output and error go to, -1 for none.
    int pipes[2];
};

// Starts `path` as `posix_spawn` does, with `argv` and the environment `e`, its standard
// streams from `from`: each a file descriptor this program holds, -1 for the null device, and
// for its standard error -2, the place its standard output goes, in order (`2>&1`). Its pid
// into `*pid`, and 0, or the failure as `kova_os_failure` numbers it.
static uint8_t kova_process_spawn(pid_t *pid, const char *path, char **argv, struct kova_env e, const char *cwd, bool own_group, const int from[3]) {
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    // A standard stream of this program given as another of the child's is copied past them
    // first, so no `dup2` overwrites one a later one reads: this program's stdout given as
    // the child's stderr and its stderr as the child's stdout reach both.
    int moved[3] = {-1, -1, -1};
    uint8_t failed = 0;
    for (int i = 0; i < 3 && failed == 0; i++) {
        int fd = from[i];
        if (fd >= 0 && fd < 3 && fd != i) {
            moved[i] = fcntl(fd, F_DUPFD_CLOEXEC, 3);
            if (moved[i] < 0) failed = kova_os_failure(errno);
            fd = moved[i];
        }
        if (fd == -1) posix_spawn_file_actions_addopen(&actions, i, "/dev/null", i == 0 ? O_RDONLY : O_WRONLY, 0);
        else if (fd == -2) posix_spawn_file_actions_adddup2(&actions, 1, 2);
        else if (fd != i) posix_spawn_file_actions_adddup2(&actions, fd, i);
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
        // Where the child gets only the descriptors it is given: this one, as it is. One this
        // program has closed stays closed in the child, as without the flag: inheriting it
        // would fail the start (`EBADF`).
        else if (fcntl(i, F_GETFD) >= 0) posix_spawn_file_actions_addinherit_np(&actions, i);
#endif
    }
    if (cwd != NULL) kova_sys_spawn_chdir(&actions, cwd);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    // No signal blocked, whatever this thread blocks. `SIGPIPE` needs nothing: `exec` gives the
    // child its default, as start-up catches it, or keeps it ignored where it was ignored when
    // this program started (`kova_on_pipe`). A library leaves it as its host has it.
    sigset_t none;
    sigemptyset(&none);
    posix_spawnattr_setsigmask(&attr, &none);
    short flags = POSIX_SPAWN_SETSIGMASK;
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    // Where the system can close every other descriptor in the child (macOS): one this program
    // opened without close-on-exec, or before setting it, as another thread starts a child,
    // stays out of it.
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    if (own_group) {
        posix_spawnattr_setpgroup(&attr, 0);
        flags |= POSIX_SPAWN_SETPGROUP;
    }
    posix_spawnattr_setflags(&attr, flags);
    if (failed == 0) {
        const int e2 = posix_spawn(pid, path, &actions, &attr, argv, e.vars);
        if (e2 != 0) failed = kova_os_failure(e2);
    }
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    for (int i = 0; i < 3; i++) {
        if (moved[i] >= 0) close(moved[i]);
    }
    return failed;
}

struct kova_launch {
    kova_string program, cwd;
    const kova_string *args, *steps, *values;
    size_t arg_count, step_count;
    const uint8_t *bytes;
    size_t byte_count;
    uint8_t stdin_kind;
    int stdin_fd, stdout_fd, stderr_fd;
    bool own_group;
    const char *at;
    struct kova_child *child;
    uint8_t failure;
};

static void kova_process_launch(void *data) {
    struct kova_launch *p = data;
    const char *at = p->at;
    const kova_string program = p->program;
    const bool is_path = program.len > 0 && memchr(program.ptr, '/', program.len) != NULL;
    struct kova_env e = kova_env_of(p->steps, p->values, p->step_count, at);
    char *path = is_path ? kova_c_path(program, at) : kova_process_lookup(program, e, at);
    if (path == NULL) {
        kova_env_free(e);
        p->failure = KOVA_UNKNOWN_PROGRAM;
        return;
    }
    // A slash requires a directory. Make that component explicit so even a system that
    // loses the slash through a link checks it, in the child's working directory.
    if (is_path && program.ptr[program.len - 1] == '/') {
        path = kova_resize(path, program.len + 2, 1, at);
        memcpy(path + program.len, ".", 2);
    }
    const size_t arg_count = p->arg_count;
    char **argv = kova_alloc((arg_count + 2) * sizeof(char *), at);
    argv[0] = kova_c_path(program, at);
    for (size_t i = 0; i < arg_count; i++) argv[i + 1] = kova_c_path(p->args[i], at);
    argv[arg_count + 1] = NULL;
    char *dir = p->cwd.ptr == NULL ? NULL : kova_c_path(p->cwd, at);
    int from[3] = {p->stdin_kind == 0 ? -1 : p->stdin_fd, p->stdout_fd, p->stderr_fd};
    // The pipes kept, read then write end each, and the file of the bytes.
    int pipes[2][2] = {{-1, -1}, {-1, -1}};
    int input = -1;
    pid_t pid = 0;
    for (int i = 0; i < 2 && p->failure == 0; i++) {
        if (from[i + 1] != -3) continue;
        if (kova_process_pipe(pipes[i]) != 0) {
            p->failure = kova_os_failure(errno);
            break;
        }
        // The read end is ours alone. Establish safe nonblocking reads
        // before spawning; the separate child write end stays blocking.
        int r;
        do r = fcntl(pipes[i][0], F_SETFL, O_NONBLOCK);
        while (r < 0 && errno == EINTR);
        if (r < 0) p->failure = kova_os_failure(errno);
        from[i + 1] = pipes[i][1];
    }
    if (p->failure == 0 && p->stdin_kind == 1) {
        // If stdin was closed, the bytes file must still get a dup2 action
        // to install it as fd 0 without CLOEXEC in the child.
        input = kova_fd_above_stdio(kova_process_bytes(p->bytes, p->byte_count));
        if (input < 0) p->failure = kova_os_failure(errno);
        from[0] = input;
    }
    if (p->failure == 0) p->failure = kova_process_spawn(&pid, path, argv, e, dir, p->own_group, from);
    for (size_t i = 0; i <= arg_count; i++) free(argv[i]);
    free(argv);
    free(dir);
    free(path);
    kova_env_free(e);
    if (input >= 0) close(input);
    for (int i = 0; i < 2; i++) {
        if (pipes[i][1] >= 0) close(pipes[i][1]);
        if (p->failure != 0 && pipes[i][0] >= 0) close(pipes[i][0]);
    }
    if (p->failure != 0) return;
    struct kova_child *c = kova_alloc(sizeof *c, at);
    *c = (struct kova_child){pid, -1, p->own_group, KOVA_CHILD_RUNNING, 0, {pipes[0][0], pipes[1][0]}};
    // Closed in a child's `exec`, as every process event is.
    c->pidfd = kova_fd_above_stdio(kova_sys_process_event(pid));
    p->child = c;
}

// `os::process_start`: the child's record, or NULL with `*failure` set.
// stdout and stderr: a descriptor, -1 for null, -3 for capture, or -2 for
// stderr to follow stdout. The supplied descriptors stay owned by `std`.
KOVA_RT void *kova_native_os_process_start_ref(void *world, const kova_string *name, const struct kova_native_strings *arg_list, const struct kova_native_strings *step_list, const struct kova_native_strings *value_list, bool has_cwd, const kova_string *dir, bool own_group, uint8_t stdin_kind, int32_t stdin_fd, const struct kova_native_bytes *input, int32_t stdout_fd, int32_t stderr_fd, uint8_t *failure, const char *at) {
    const kova_string program = *name, cwd = has_cwd ? *dir : (kova_string){0};
    const kova_string *args = arg_list->items, *steps = step_list->items, *values = value_list->items;
    const size_t arg_count = arg_list->count, step_count = step_list->count;
    const uint8_t *bytes = input->items;
    const size_t byte_count = input->count;
    *failure = kova_process_valid(program, args, arg_count, steps, values, step_count, cwd);
    if (*failure != 0) return NULL;
    if (world != NULL) {
        struct kova_world *w = kova_sim_change(world, at);
        if (w == NULL) {
            *failure = KOVA_CANCELLED;
            return NULL;
        }
        return kova_sim_child_start(w, program, args, arg_count, steps, step_count, values, cwd, stdin_kind, stdin_fd, bytes, byte_count, stdout_fd, stderr_fd, failure, at);
    }
    struct kova_launch job = {.program = program, .cwd = cwd, .args = args, .steps = steps, .values = values,
                              .arg_count = arg_count, .step_count = step_count, .bytes = bytes, .byte_count = byte_count,
                              .stdin_kind = stdin_kind, .stdin_fd = stdin_fd, .stdout_fd = stdout_fd, .stderr_fd = stderr_fd,
                              .own_group = own_group, .at = at};
#ifdef KOVA_INTERNAL_IO_EPOLL
    // `std` checks stop before launch. Keep the inputs live through spawn
    // and deliver its result even if stop arrives during the native job.
    if (kova_io_native_active()) kova_io_borrow_call(kova_process_launch, &job, at);
    else
#endif
    kova_process_launch(&job);
    *failure = job.failure;
    return job.child;
}

// How the child `c` ended, its `status`, as `os::process_output` and `os::child_wait` give
// it: an exit code, or the number of the signal, else 0.
static void kova_child_exit(const struct kova_child *c, uint32_t *code, uint8_t *signal_number) {
    *code = WIFEXITED(c->status) ? (uint32_t)WEXITSTATUS(c->status) : 0;
    *signal_number = WIFSIGNALED(c->status) ? (uint8_t)WTERMSIG(c->status) : 0;
}

// Whether `c` has ended, its end taken into its `status`, without waiting; a failure that
// tells its end was taken elsewhere into `*lost`, and `c` gone.
static bool kova_child_ended(struct kova_child *c, uint8_t *lost) {
    const pid_t w = kova_process_wait(c->pid, c->pidfd, &c->status);
    if (w == c->pid) {
        c->state = KOVA_CHILD_ENDED;
        return true;
    }
    if (w < 0) {
        *lost = kova_os_failure(errno);
        c->state = KOVA_CHILD_GONE;
    }
    return false;
}

static struct kova_waiter *kova_child_waiter(const char *at) {
    return kova_io_native_active() ? NULL : kova_waiter_mine(at);
}

// One readiness hint for the whole operation. Every fd is held by this
// child record until the park retires. Without a pidfd, try WNOHANG every
// 10 ms even if the pipes stay idle or are already closed.
static void kova_child_park(struct kova_waiter *me, const struct kova_stop *stop,
                            const struct kova_child *c, bool capture, const char *at) {
    int fds[3], n = 0;
    if (capture) {
        for (int i = 0; i < 2; i++)
            if (c->pipes[i] >= 0) fds[n++] = c->pipes[i];
    }
    uint64_t until = kova_stop_until(stop);
    if (c->pidfd >= 0) fds[n++] = c->pidfd;
    else {
        const uint64_t soon = kova_sys_monotonic() + 10000000u;
        if (soon < until) until = soon;
    }
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (me == NULL) {
        kova_io_park_fds(fds, (size_t)n, EPOLLIN, NULL, stop, until, false, at);
        return;
    }
#else
    (void)at;
#endif
    struct kova_sys_ready p[3];
    for (int i = 0; i < n; i++) p[i] = (struct kova_sys_ready){fds[i], KOVA_SYS_READ, 0};
    kova_park_fds(me, until, p, n);
}

// `os::process_output`: drain both capture pipes while waiting for the
// child. After exit take what is queued, without waiting for pipe EOF held
// by a descendant. Stop returns only its error; `run` drops the child.
KOVA_RT uint8_t kova_os_process_output(void *world, void *stop, void *child, uint32_t *code, uint8_t *signal_number, kova_string *out, kova_string *err, const char *at) {
    if (world != NULL) return kova_sim_child_output(child, stop, code, signal_number, out, err, at);
    struct kova_child *c = child;
    struct kova_bytes got[2] = {{0}, {0}};
    uint8_t lost = 0;
    bool done = false;
    struct kova_waiter *me = kova_child_waiter(at);
    int r = me != NULL ? kova_wait_begin(me, stop) : kova_stop_reason(stop);
    while (r == 0) {
        kova_child_park(me, stop, c, true, at);
        kova_process_drain(c->pipes, got, false);
        done = kova_child_ended(c, &lost);
        if (done || lost != 0) break;
        r = kova_stop_reason(stop);
    }
    if (me != NULL) kova_wait_end(me);
    if (done) kova_process_drain(c->pipes, got, true);
    for (int i = 0; i < 2; i++) {
        if (c->pipes[i] >= 0) close(c->pipes[i]);
        c->pipes[i] = -1;
    }
    if (!done) {
        kova_bytes_free(got[0]);
        kova_bytes_free(got[1]);
        return lost != 0 ? lost : (uint8_t)r;
    }
    kova_child_exit(c, code, signal_number);
    kova_drop_string(out);
    *out = kova_bytes_string(got[0]);
    kova_drop_string(err);
    *err = kova_bytes_string(got[1]);
    return 0;
}

// `os::child_wait(stop, child, mut code, mut signal)`: waits for the child's end, on the
// waiter beside its `pidfd`, and gives how it ended, as `process_output`; again
// after it has, the same. A stop ends the wait with its reason, the child left running; a
// stop cancelled already does nothing, and a time limit passed already asks once, as
// `os::file_lock` tries the lock once. 4 where its end was taken elsewhere.
KOVA_RT uint8_t kova_os_child_wait(void *world, void *stop, void **child, uint32_t *code, uint8_t *signal_number, const char *at) {
    if (world != NULL) return kova_sim_child_wait(*child, stop, code, signal_number, at);
    struct kova_child *c = *child;
    if (c->state == KOVA_CHILD_GONE) return 4;
    if (c->state == KOVA_CHILD_RUNNING) {
        if (kova_stop_reason(stop) == 10) return 10;
        uint8_t lost = 0;
        struct kova_waiter *me = kova_child_waiter(at);
        if (me != NULL) kova_wait_begin(me, stop);
        int r = 0;
        while (!kova_child_ended(c, &lost) && lost == 0) {
            r = kova_stop_reason(stop);
            if (r != 0) break;
            kova_child_park(me, stop, c, false, at);
        }
        if (me != NULL) kova_wait_end(me);
        if (lost != 0) return lost;
        if (r != 0) return (uint8_t)r;
    }
    kova_child_exit(c, code, signal_number);
    return 0;
}

// `os::child_signal(child, number)`: sends the signal numbered `number` to the child, through
// its `pidfd`, so a pid another process has taken since is never reached, or to its group
// where it leads one, which its pid names until its end is taken. A child whose end this
// program has taken, or that has none left to take, takes it as nothing. Gives 0, or the
// failure.
KOVA_RT uint8_t kova_os_child_signal(void *world, void *child, uint8_t number, const char *at) {
    if (world != NULL) return kova_sim_child_signal(child, number, at);
    const struct kova_child *c = child;
    if (c->state != KOVA_CHILD_RUNNING) return 0;
    int r;
    if (c->own_group) r = kill(-c->pid, number);
    else if (c->pidfd >= 0) r = kova_sys_process_signal(c->pidfd, c->pid, number);
    else r = kill(c->pid, number);
    if (r == 0 || errno == ESRCH) return 0;
    return kova_os_failure(errno);
}

// `os::child_pid(child)`: its process id.
KOVA_RT uint32_t kova_os_child_pid(void *world, void *child, const char *at) {
    (void)at;
    if (world != NULL) return ((const struct kova_sim_child *)child)->proc.pid;
    return (uint32_t)((const struct kova_child *)child)->pid;
}

// `os::child_detach(child)`: the child lives on, whatever its drop: the reaper takes its end
// whenever it comes.
KOVA_RT void kova_os_child_detach(void *world, void *child, const char *at) {
    if (world != NULL) {
        kova_sim_here(world, at);
        ((struct kova_sim_child *)child)->detached = true;
        return;
    }
    struct kova_child *c = child;
    if (c->state != KOVA_CHILD_RUNNING) return;
    kova_reaper_take(c->pid, c->pidfd, at);
    c->pidfd = -1;
    c->state = KOVA_CHILD_GONE;
}

// `os::child_drop(child)`: a child still running is sent `SIGKILL`, its group where it leads
// one, and given to the reaper: a drop never waits. Its record freed.
KOVA_RT void kova_os_child_drop(void *world, void *child, const char *at) {
    if (world != NULL) {
        kova_sim_child_drop(child, at);
        return;
    }
    struct kova_child *c = child;
    if (c->state == KOVA_CHILD_RUNNING) {
        if (c->own_group) kill(-c->pid, SIGKILL);
        else if (c->pidfd >= 0) kova_sys_process_signal(c->pidfd, c->pid, SIGKILL);
        else kill(c->pid, SIGKILL);
        kova_reaper_take(c->pid, c->pidfd, at);
    } else if (c->pidfd >= 0) close(c->pidfd);
    for (int i = 0; i < 2; i++) {
        if (c->pipes[i] >= 0) close(c->pipes[i]);
    }
    free(c);
}

// `os::process_pipe(world, mut reader, mut writer)`: a pipe, its two ends into `*reader` and
// `*writer`, each closed in a child's `exec` but where it is given as a standard stream, and
// 0, or the failure; a simulated world's, `kova_sim_pipe_new`'s.
KOVA_RT uint8_t kova_os_process_pipe(void *world, int32_t *reader, int32_t *writer, const char *at) {
    if (world != NULL) {
        kova_sim_pipe_new(kova_sim_here(world, at), reader, writer, at);
        *reader += 3;
        *writer += 3;
        return 0;
    }
    int ends[2];
    if (kova_process_pipe(ends) != 0) return kova_os_failure(errno);
    *reader = ends[0];
    *writer = ends[1];
    return 0;
}

// `os::process_find(world, name, steps, values, mut out)`.
KOVA_RT uint8_t kova_native_os_process_find_ref(void *world, const kova_string *named, const struct kova_native_strings *step_list, const struct kova_native_strings *value_list, kova_string *out, const char *at) {
    const kova_string name = *named;
    const kova_string *steps = step_list->items, *values = value_list->items;
    const size_t step_count = step_list->count;
    const uint8_t invalid = kova_process_valid(name, NULL, 0, steps, values, step_count, (kova_string){0});
    if (invalid != 0) return invalid;
    if (world != NULL) {
        // The process's own environment, as `std` gives no changes here.
        struct kova_world *w = kova_sim_here(world, at);
        size_t node;
        kova_string found = {0};
        const uint8_t failure = kova_sim_program_find(w, name, kova_sim_proc_now(w), &node, &found, at);
        if (failure != 0) return kova_sim_nothing(failure) || failure == 6 ? KOVA_UNKNOWN_PROGRAM : failure;
        kova_drop_string(out);
        *out = found;
        return 0;
    }
    char *path;
    if (name.len > 0 && memchr(name.ptr, '/', name.len) != NULL) {
        path = kova_c_path(name, at);
        if (!kova_runnable(path)) {
            free(path);
            path = NULL;
        }
    } else {
        struct kova_env e = kova_env_of(steps, values, step_count, at);
        path = kova_process_lookup(name, e, at);
        kova_env_free(e);
    }
    if (path == NULL) return KOVA_UNKNOWN_PROGRAM;
    kova_drop_string(out);
    *out = kova_read_string(path);
    free(path);
    return 0;
}
