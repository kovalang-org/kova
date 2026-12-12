// `fs::Lock`: `std::os`'s `file_lock` and `file_unlock`. On the real OS a lock is
// `flock`'s exclusive lock on a file opened to read and write, made where missing;
// its wait is a non-blocking `flock` tried again
// after a sleep on the stop, from 1 ms, doubled to 50 ms at most (provisional): a blocked
// `flock` can't be ended by a stop. In a simulated world it is the world's own: the node of
// the file is held by one task, and a task that waits for it waits in the world's turns
// until the one that holds it lets go, a switch point, and panics as a deadlock where no
// task can let go.
//
// Every lock held in the process, real or simulated, is in one table, `kova_fslocks`, with
// the task that opened it: a task that opens a lock on a file it holds already, with no time
// limit, panics, as it would wait for itself forever. Under a time limit it waits as for
// another's lock, and gives up at the limit. `flock` alone wouldn't tell: two opens of one
// file in one process are two locks, which wait for each other, as two processes' do. A
// lock moved to another task stays its opener's here (costs). The lock is the open file's, and every copy of
// the descriptor holds it: a child another thread starts (`posix_spawn`) holds one from its
// start until its `exec`, where `O_CLOEXEC` closes it, and a child C `fork`s holds one until
// it closes it. So a release unlocks before it closes, which lets go at once whatever copies
// are left.

struct kova_fslock {
    // The world it is held in, NULL for the real OS, and its file there: the device and the
    // inode, a simulated one's node in `ino`.
    void *world;
    uint64_t dev;
    uint64_t ino;
    int32_t fd;
    // The opener's id: a lock moved out of a task can outlive its record.
    uint64_t holder;
    // A simulated one's process, the opener's (`struct kova_sim_proc`), whose end lets it go;
    // NULL on the real OS, where the kernel does.
    const void *proc;
    // The path it was opened by, a copy, which names it in a panic.
    char *path;
};

// A simulated world's task that waits for a lock of that world.
struct kova_fslock_waiter {
    void *world;
    struct kova_turn *turn;
};

KOVA_STATE struct {
    pthread_mutex_t lock;
    struct kova_fslock *held;
    size_t held_count;
    size_t held_capacity;
    struct kova_fslock_waiter *waiting;
    size_t waiting_count;
    size_t waiting_capacity;
} kova_fslocks = {.lock = PTHREAD_MUTEX_INITIALIZER};

// Native callers outside tasks also need distinct ids: a thread can end, and a
// later one can reuse its TLS address. Use the same ids as for task records.
KOVA_STATE _Thread_local uint64_t kova_fslock_thread_id;

static uint64_t kova_fslock_holder_id(void) {
    if (kova_task_now != NULL) return kova_task_id(kova_task_now);
    if (kova_fslock_thread_id == 0) kova_fslock_thread_id = kova_task_id_new();
    return kova_fslock_thread_id;
}

// The place in `kova_fslocks.held` of the lock on the file `dev`, `ino` of `world`, or
// `held_count` for none: under `kova_fslocks.lock`.
static size_t kova_fslock_find(const void *world, uint64_t dev, uint64_t ino) {
    size_t i = 0;
    while (i < kova_fslocks.held_count && !(kova_fslocks.held[i].world == world && kova_fslocks.held[i].dev == dev && kova_fslocks.held[i].ino == ino)) i++;
    return i;
}

// The lock on the file `dev`, `ino` of `world`, opened by `path` as `fd`, is held by the
// running task: under `kova_fslocks.lock`.
static void kova_fslock_add(void *world, uint64_t dev, uint64_t ino, int32_t fd, kova_string path, const char *at) {
    if (kova_fslocks.held_count == kova_fslocks.held_capacity) {
        kova_fslocks.held_capacity = kova_fslocks.held_capacity == 0 ? 4 : kova_fslocks.held_capacity * 2;
        kova_fslocks.held = kova_resize(kova_fslocks.held, kova_fslocks.held_capacity, sizeof *kova_fslocks.held, at);
    }
    char *p = kova_alloc(path.len + 1, at);
    if (path.len > 0) memcpy(p, path.ptr, path.len);
    p[path.len] = 0;
    kova_fslocks.held[kova_fslocks.held_count++] = (struct kova_fslock){world, dev, ino, fd, kova_fslock_holder_id(), world == NULL ? NULL : kova_sim_proc_now(world), p};
}

// Panics, at `at`, if the running task holds a lock on the file `dev`, `ino` of `world`,
// which it opens by `path`, and `stop`'s chain has no time limit: it would wait for itself
// forever. A limit ends that wait as it ends one for another's lock, so the wait goes on
// and fails with `TimedOut` at the limit. A stop, `stop.after(d)`'s included, is no limit,
// requested or not (`kova_os_limited`): so whether the open panics depends on the `io`'s
// chain, never on when another task requests a stop.
static void kova_fslock_check_held(const void *world, const struct kova_stop *stop, uint64_t dev, uint64_t ino, kova_string path, const char *at) {
    if (kova_os_limited((void *)stop, at)) return;
    pthread_mutex_lock(&kova_fslocks.lock);
    const size_t i = kova_fslock_find(world, dev, ino);
    if (i == kova_fslocks.held_count || kova_fslocks.held[i].holder != kova_fslock_holder_id()) {
        pthread_mutex_unlock(&kova_fslocks.lock);
        return;
    }
    struct kova_bytes reason = {0};
    kova_puts(&reason, "this task holds the fs::Lock on \"");
    kova_put(&reason, path.ptr, path.len);
    kova_puts(&reason, "\" already");
    const char *held = kova_fslocks.held[i].path;
    if (strlen(held) != path.len || memcmp(held, path.ptr, path.len) != 0) {
        kova_puts(&reason, ", opened as \"");
        kova_puts(&reason, held);
        kova_puts(&reason, "\", the same file");
    }
    kova_puts(&reason, ", so it would wait for itself: open the lock once, where the work it guards begins, and do that work under it, or give this open a time limit, as io.within(0s), to have it fail with TimedOut");
    kova_putc(&reason, 0);
    kova_panic(reason.f_items, at);
}

// The file at `path` opened to read and write, made where missing with the permission bits
// `mode` less the umask, as `kova_native_os_open` opens one, given a number past the standard
// streams': its descriptor, or the failure, negative.
static int32_t kova_fslock_open(kova_string path, uint32_t mode, const char *at) {
    char *p = kova_c_path(path, at);
    if (p == NULL) return -4;
    int fd;
    do fd = KOVA_SYS_OPEN(p, O_RDWR | O_CREAT | O_CLOEXEC, (mode_t)mode);
    while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        const int e = errno;
        free(p);
        return -(int32_t)kova_os_failure(e);
    }
    free(p);
    fd = kova_fd_move_above_stdio(fd, true);
    return fd < 0 ? -(int32_t)kova_os_failure(errno) : fd;
}

// The shortest and the longest sleep between two tries of a lock on the real OS.
#define KOVA_FSLOCK_FIRST_NS 1000000u
#define KOVA_FSLOCK_LAST_NS 50000000u

#ifdef KOVA_INTERNAL_IO_EPOLL
struct kova_fslock_try {
    int fd;
    const struct kova_stop *retry_stop;
    int result, stopped;
};

static void kova_fslock_try_native(void *data) {
    struct kova_fslock_try *p = data;
    // A retry may have waited for disk capacity since its timer ended. Check
    // before attempting the lock, never after it has been acquired.
    p->stopped = kova_stop_reason(p->retry_stop);
    if (p->stopped == 0) p->result = flock(p->fd, LOCK_EX | LOCK_NB);
}
#endif

// `os::file_lock` on the real OS.
static uint8_t kova_fslock_real(const struct kova_stop *stop, kova_string path, uint32_t mode, int32_t *out, const char *at) {
    const int32_t fd = kova_fslock_open(path, mode, at);
    if (fd < 0) return (uint8_t)-fd;
    struct stat st;
    if (kova_disk_fstat(fd, &st) != 0) {
        const int e = errno;
        kova_disk_close(fd);
        return kova_os_failure(e);
    }
    kova_fslock_check_held(NULL, stop, (uint64_t)st.st_dev, (uint64_t)st.st_ino, path, at);
    uint64_t ns = KOVA_FSLOCK_FIRST_NS;
#ifdef KOVA_INTERNAL_IO_EPOLL
    const struct kova_stop *retry_stop = NULL; // An expired io still gets the first try.
#endif
    for (;;) {
        int r;
#ifdef KOVA_INTERNAL_IO_EPOLL
        if (kova_io_native_active()) {
            // LOCK_NB can still block on a remote filesystem.
            struct kova_fslock_try p = {.fd = fd, .retry_stop = retry_stop};
            kova_io_borrow_call(kova_fslock_try_native, &p, at);
            if (p.stopped != 0) {
                kova_disk_close(fd);
                return (uint8_t)p.stopped;
            }
            r = p.result;
        } else
#endif
            r = flock(fd, LOCK_EX | LOCK_NB);
        if (r == 0) break;
        const int e = errno;
        if (e == EINTR) continue;
        uint8_t failure = e == EWOULDBLOCK ? (uint8_t)kova_stop_reason(stop) : kova_os_failure(e);
        if (failure == 0) failure = kova_os_sleep(NULL, (void *)stop, ns, at);
        if (failure != 0) {
            kova_disk_close(fd);
            return failure;
        }
#ifdef KOVA_INTERNAL_IO_EPOLL
        retry_stop = stop;
#endif
        ns = ns * 2 < KOVA_FSLOCK_LAST_NS ? ns * 2 : KOVA_FSLOCK_LAST_NS;
    }
    pthread_mutex_lock(&kova_fslocks.lock);
    kova_fslock_add(NULL, (uint64_t)st.st_dev, (uint64_t)st.st_ino, fd, path, at);
    pthread_mutex_unlock(&kova_fslocks.lock);
    *out = fd;
    return 0;
}

// The running task of world `w`, with turns, waits for a lock of the world to be let go, or
// for `stop` to stop: `why` and `fix` phrase a deadlock.
static void kova_fslock_wait(struct kova_world *w, const struct kova_stop *stop, const char *why, const char *fix, const char *at) {
    struct kova_turn *me = kova_sim_me(w);
    pthread_mutex_lock(&kova_fslocks.lock);
    if (kova_fslocks.waiting_count == kova_fslocks.waiting_capacity) {
        kova_fslocks.waiting_capacity = kova_fslocks.waiting_capacity == 0 ? 4 : kova_fslocks.waiting_capacity * 2;
        kova_fslocks.waiting = kova_resize(kova_fslocks.waiting, kova_fslocks.waiting_capacity, sizeof *kova_fslocks.waiting, at);
    }
    kova_fslocks.waiting[kova_fslocks.waiting_count++] = (struct kova_fslock_waiter){w, me};
    pthread_mutex_unlock(&kova_fslocks.lock);
    kova_sim_wait(w, stop, why, fix, at);
    // A stop may have ended the wait, which no let-go has taken out.
    pthread_mutex_lock(&kova_fslocks.lock);
    for (size_t i = 0; i < kova_fslocks.waiting_count; i++) {
        if (kova_fslocks.waiting[i].turn != me) continue;
        kova_fslocks.waiting[i] = kova_fslocks.waiting[--kova_fslocks.waiting_count];
        break;
    }
    pthread_mutex_unlock(&kova_fslocks.lock);
}

// `os::file_lock` on a simulated world: its file opened as one to append to is, made where
// missing with `mode` less the umask, and one already there refused without the read bit
// too, as `O_RDWR` would be; the open that makes a file opens it whatever its mode.
static uint8_t kova_fslock_sim(void *world, const struct kova_stop *stop, kova_string path, uint32_t mode, int32_t *out, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    bool made;
    const int32_t fd = kova_sim_open(w, path, 2, mode, &made, at);
    if (fd < 0) return (uint8_t)-fd;
    const size_t node = w->opens[fd - 3].node;
    if (!made && !kova_sim_may(w, node, 0400)) {
        kova_os_close(world, fd, at);
        return 6;
    }
    kova_fslock_check_held(world, stop, 0, node, path, at);
    char why[512];
    snprintf(why, sizeof why, "waits for the fs::Lock on \"%.*s\", which another task holds", (int)(path.len < 400 ? path.len : 400), (const char *)path.ptr);
    const char *fix = "open locks in one order in every task, and wait for no other task while one is held";
    for (;;) {
        // A process that has ended takes no lock, as the kernel gives a dead one none: its
        // task, run on until its stopped `io` unwinds it, would hold it past a wait for its
        // end, which `kova_fslock_proc_ends` let go of its locks for.
        if (kova_sim_proc_now(w)->ended) {
            kova_os_close(world, fd, at);
            return KOVA_CANCELLED;
        }
        pthread_mutex_lock(&kova_fslocks.lock);
        const bool free_now = kova_fslock_find(world, 0, node) == kova_fslocks.held_count;
        if (free_now) {
            kova_fslock_add(world, 0, node, fd, path, at);
            pthread_mutex_unlock(&kova_fslocks.lock);
            *out = fd;
            return 0;
        }
        pthread_mutex_unlock(&kova_fslocks.lock);
        int stopped = kova_stop_reason(stop);
        if (stopped != 0) {
            kova_os_close(world, fd, at);
            return (uint8_t)stopped;
        }
        if (w->turns != NULL) {
            kova_fslock_wait(w, stop, why, fix, at);
            // A stop that ended the wait wins over a let-go meanwhile, as a stopped
            // capability's call fails even if the lock is available.
            stopped = kova_stop_reason(stop);
            if (stopped == 0) continue;
            kova_os_close(world, fd, at);
            return (uint8_t)stopped;
        }
        // No task of the world runs but this one, which can't let go: only a time limit
        // ends the wait, as the clock moves to it at once, or a request outside the world.
        const uint64_t deadline = kova_stop_until(stop);
        if (deadline != UINT64_MAX) {
            if (deadline > w->clock) w->clock = deadline;
            continue;
        }
        if (kova_sim_await_request(w, stop)) continue;
        char reason[1024];
        snprintf(reason, sizeof reason, "a deadlock: the task %s, and no task is left on the testing::World to end the wait: %s", why, fix);
        kova_panic(reason, at);
    }
}

// `os::file_lock(world, stop, path, mode, mut fd)`.
KOVA_RT uint8_t kova_native_os_file_lock(void *world, void *stop, const kova_string *path, uint32_t mode, int32_t *out, const char *at) {
    if (kova_stop_reason(stop) == 10) return 10;
    if (world == NULL) return kova_fslock_real(stop, *path, mode, out, at);
    return kova_fslock_sim(world, stop, *path, mode, out, at);
}

// Takes the lock at place `i` out of `kova_fslocks.held`: under `kova_fslocks.lock`.
static void kova_fslock_let_go(size_t i) {
    free(kova_fslocks.held[i].path);
    kova_fslocks.held[i] = kova_fslocks.held[--kova_fslocks.held_count];
}

// Every task of `world` that waits for one of its locks tries again: under
// `kova_fslocks.lock`.
static void kova_fslock_wake(const void *world) {
    for (size_t i = 0; i < kova_fslocks.waiting_count;) {
        if (kova_fslocks.waiting[i].world != world) {
            i++;
            continue;
        }
        kova_sim_wake(kova_fslocks.waiting[i].turn);
        kova_fslocks.waiting[i] = kova_fslocks.waiting[--kova_fslocks.waiting_count];
    }
}

// The simulated process `proc` of `world` has ended: each lock it holds is let go at once, as
// the kernel lets go of a dead process's `flock`s before its parent can reap it, so a wait
// for its end that returns finds them free. Its task, which may run on until its `io`'s
// stop unwinds it, finds none of them left at its unlock, and only closes the file.
static void kova_fslock_proc_ends(const void *world, const void *proc) {
    pthread_mutex_lock(&kova_fslocks.lock);
    bool let_go = false;
    for (size_t i = 0; i < kova_fslocks.held_count;) {
        if (kova_fslocks.held[i].world != world || kova_fslocks.held[i].proc != proc) {
            i++;
            continue;
        }
        kova_fslock_let_go(i);
        let_go = true;
    }
    if (let_go) kova_fslock_wake(world);
    pthread_mutex_unlock(&kova_fslocks.lock);
}

// `os::file_unlock(world, fd)`: the lock let go, and every task of its world that waits for one
// tries again, then the file closed. On the real OS `flock`'s unlock lets go, not the close,
// which leaves the lock held while a child process holds a copy of the descriptor. An unlock
// that fails otherwise than by a signal leaves it to the close, as a drop can't report one.
KOVA_RT void kova_os_file_unlock(void *world, int32_t fd, const char *at) {
    if (world != NULL) kova_sim_mine(world, at);
    pthread_mutex_lock(&kova_fslocks.lock);
    for (size_t i = 0; i < kova_fslocks.held_count; i++) {
        if (kova_fslocks.held[i].world != world || kova_fslocks.held[i].fd != fd) continue;
        kova_fslock_let_go(i);
        break;
    }
    kova_fslock_wake(world);
    pthread_mutex_unlock(&kova_fslocks.lock);
    if (world == NULL) {
        while (kova_disk_flock(fd, LOCK_UN) != 0 && errno == EINTR) {
        }
    }
    kova_os_close(world, fd, at);
}
