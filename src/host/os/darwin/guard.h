// The guard: a process that ends this one's children once it is gone.

// What a child writes to its parent's guard: itself, and the process it dies with.
struct kovac_host_record {
    uint64_t started;
    int32_t pid;
    int32_t parent;
};

// When process `pid` started, in microseconds since the epoch: with the pid, a process no
// other is. 0 when it has exited.
static uint64_t kovac_host_started_at(int32_t pid) {
    // `struct proc_bsdinfo` (`PROC_PIDTBSDINFO`): 136 bytes, its start time's seconds at
    // byte 120 and microseconds at 128.
    uint64_t info[17];
    if (proc_pidinfo(pid, 3, 0, info, sizeof info) != (int)sizeof info) return 0;
    return info[15] * 1000000u + info[16];
}

int32_t kovac_host_hold(int32_t parent, int32_t guard, bool keep_open) {
    int32_t result = 0;
    const struct kovac_host_record record = {kovac_host_started_at(getpid()), (int32_t)getpid(), parent};
    if (record.started == 0) result = 1;
    // One write of less than `PIPE_BUF` bytes: whole, never mixed with another child's.
    while (result == 0 && write(guard, &record, sizeof record) != (ssize_t)sizeof record) {
        if (errno != EINTR) result = 1;
    }
    // After the write: a parent that ends from here on finds this process in the guard's pipe.
    if (result == 0 && getppid() != parent) result = 2;
    if (!keep_open) close(guard);
    return result;
}

static pthread_mutex_t kovac_host_guard_lock = PTHREAD_MUTEX_INITIALIZER;
static int32_t kovac_host_guard_pipe = -1;

// Starts this process's guard: the write end of its pipe, close-on-exec, which reports `EPIPE`
// rather than raising SIGPIPE should the guard be gone.
static int32_t kovac_host_start_guard(void) {
    int fds[2];
    if (pipe(fds) != 0) return -1;
    for (int i = 0; i < 2; i++) fcntl(fds[i], F_SETFD, FD_CLOEXEC);
    int32_t result = -1;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    char exe[PROC_PIDPATHINFO_MAXSIZE];
    if (fcntl(fds[1], F_SETNOSIGPIPE, 1) != 0 || !kovac_host_own_path(exe) ||
        posix_spawn_file_actions_init(&actions) != 0) {
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    if (posix_spawnattr_init(&attr) != 0) {
        posix_spawn_file_actions_destroy(&actions);
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    // Its read end and nothing else, whatever another thread opens meanwhile; no standard
    // stream of the parent's, so a reader of the parent's output never waits for the guard.
    bool ready = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP) == 0 &&
                 posix_spawnattr_setpgroup(&attr, 0) == 0 &&
                 posix_spawn_file_actions_addinherit_np(&actions, fds[0]) == 0;
    for (int i = 0; ready && i < 3; i++)
        ready = posix_spawn_file_actions_addopen(&actions, i, "/dev/null", O_RDWR, 0) == 0;
    char parent_text[16], fd_text[16];
    snprintf(parent_text, sizeof parent_text, "%d", (int)getpid());
    snprintf(fd_text, sizeof fd_text, "%d", fds[0]);
    char *argv[] = {"kova:parent-guard", "--internal-parent-guard", parent_text, fd_text, NULL};
    char *no_env[] = {NULL};
    pid_t pid;
    if (ready && posix_spawn(&pid, exe, &actions, &attr, argv, no_env) == 0) result = fds[1];
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[0]);
    if (result < 0) close(fds[1]);
    return result;
}

int32_t kovac_host_guard(void) {
    pthread_mutex_lock(&kovac_host_guard_lock);
    if (kovac_host_guard_pipe == -1) kovac_host_guard_pipe = kovac_host_start_guard();
    const int32_t pipe = kovac_host_guard_pipe;
    pthread_mutex_unlock(&kovac_host_guard_lock);
    return pipe;
}

struct kovac_host_held {
    int32_t pid, parent;
    uint64_t started;
};

static struct {
    struct kovac_host_held *items;
    size_t count, room;
} kovac_host_held;

// Has the kqueue `kq` report process `pid`'s exit, without reaping it; false when it has exited already.
static bool kovac_host_await_exit(int kq, int32_t pid) {
    struct kevent change;
    EV_SET(&change, (uintptr_t)pid, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
    return kevent(kq, &change, 1, NULL, 0, NULL) == 0;
}

// Kills held child `h` if it still runs: its pid may be another process's once it has ended.
static void kovac_host_kill_held(struct kovac_host_held h) {
    if (kovac_host_started_at(h.pid) == h.started) kill(h.pid, SIGKILL);
}

// Reads the records in the pipe and awaits each child's exit; false at end of file. A child
// that dies with a process other than `parent` that isn't held has outlived it: killed at once.
static bool kovac_host_take(int pipe, int kq, int32_t parent) {
    struct kovac_host_record records[64];
    for (;;) {
        const ssize_t n = read(pipe, records, sizeof records);
        if (n == 0) return false;
        if (n < 0) {
            if (errno == EINTR) continue;
            return errno == EAGAIN;
        }
        for (size_t i = 0; i < (size_t)n / sizeof records[0]; i++) {
            const struct kovac_host_record r = records[i];
            if (!kovac_host_await_exit(kq, r.pid)) continue;
            if (kovac_host_started_at(r.pid) != r.started) {
                struct kevent change;
                EV_SET(&change, (uintptr_t)r.pid, EVFILT_PROC, EV_DELETE, 0, 0, NULL);
                kevent(kq, &change, 1, NULL, 0, NULL);
                continue;
            }
            if (kovac_host_held.count == kovac_host_held.room) {
                kovac_host_held.room = kovac_host_held.room ? 2 * kovac_host_held.room : 64;
                struct kovac_host_held *grown = realloc(kovac_host_held.items, kovac_host_held.room * sizeof *grown);
                if (grown == NULL) _exit(0);
                kovac_host_held.items = grown;
            }
            const struct kovac_host_held h = {r.pid, r.parent, r.started};
            kovac_host_held.items[kovac_host_held.count++] = h;
            if (h.parent == parent) continue;
            bool alive = false;
            for (size_t j = 0; j < kovac_host_held.count; j++) alive = alive || kovac_host_held.items[j].pid == h.parent;
            if (!alive) kovac_host_kill_held(h);
        }
    }
}

// The parent has ended: kills every child that holds a lifeline and is still running.
static _Noreturn void kovac_host_guard_end(int pipe, int kq, int32_t parent) {
    kovac_host_take(pipe, kq, parent);
    for (size_t i = 0; i < kovac_host_held.count; i++) kovac_host_kill_held(kovac_host_held.items[i]);
    _exit(0);
}

_Noreturn void kovac_host_guard_main(int32_t parent, int32_t pipe) {
    const int kq = kqueue();
    if (kq < 0) _exit(0);
    // A parent gone before its exit could be awaited ends what has come.
    if (!kovac_host_await_exit(kq, parent) || getppid() != parent) kovac_host_guard_end(pipe, kq, parent);
    if (fcntl(pipe, F_SETFL, O_NONBLOCK) != 0) _exit(0);
    struct kevent change;
    EV_SET(&change, (uintptr_t)pipe, EVFILT_READ, EV_ADD, 0, 0, NULL);
    if (kevent(kq, &change, 1, NULL, 0, NULL) != 0) _exit(0);
    for (;;) {
        struct kevent events[16];
        const int n = kevent(kq, NULL, 0, events, 16, NULL);
        if (n < 0) {
            if (errno == EINTR) continue;
            _exit(0);
        }
        for (int i = 0; i < n; i++) {
            if (events[i].filter == EVFILT_READ) {
                // End of file: no writer is left, the parent included.
                if (!kovac_host_take(pipe, kq, parent)) kovac_host_guard_end(pipe, kq, parent);
            } else if (events[i].ident == (uintptr_t)parent) {
                kovac_host_guard_end(pipe, kq, parent);
            } else {
                const int32_t gone = (int32_t)events[i].ident;
                for (size_t j = 0; j < kovac_host_held.count; j++) {
                    if (kovac_host_held.items[j].pid != gone) continue;
                    kovac_host_held.items[j] = kovac_host_held.items[--kovac_host_held.count];
                    break;
                }
                // Its children die with it; each one's own exit then ends its children.
                for (size_t j = 0; j < kovac_host_held.count; j++)
                    if (kovac_host_held.items[j].parent == gone) kovac_host_kill_held(kovac_host_held.items[j]);
            }
        }
    }
}
