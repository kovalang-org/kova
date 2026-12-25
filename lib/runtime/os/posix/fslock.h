// `fs::Lock`: `std::os`'s `file_lock` and `file_unlock`. On the real OS a lock is
// `flock`'s exclusive lock on a file opened to read and write, made where missing;
// a helper blocks in `flock` while the caller waits on its stop. In a simulated
// world the lock is the world's own: the node of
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
    bool shared;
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
    struct kova_word_lock lock;
    struct kova_fslock_job *pending;
    struct kova_subscription *real_waiters;
    struct kova_fslock *held;
    size_t held_count;
    size_t held_capacity;
    struct kova_fslock_waiter *waiting;
    size_t waiting_count;
    size_t waiting_capacity;
} kova_fslocks;

// Native callers outside tasks also need distinct ids: a thread can end, and a
// later one can reuse its TLS address. Use the same ids as for task records.
KOVA_STATE _Thread_local uint64_t kova_fslock_thread_id;

static uint64_t kova_fslock_holder_id(void) {
    if (kova_task_now != NULL) return kova_task_id(kova_task_now);
    if (kova_fslock_thread_id == 0) kova_fslock_thread_id = kova_task_id_new();
    return kova_fslock_thread_id;
}

// The first conflicting lock in `kova_fslocks.held` on `dev`, `ino` of `world`, or
// `held_count` for none. A nonzero holder restricts the search to that task.
static size_t kova_fslock_find(const void *world, uint64_t dev, uint64_t ino, bool shared, uint64_t holder) {
    for (size_t i = 0; i < kova_fslocks.held_count; i++) {
        const struct kova_fslock *l = &kova_fslocks.held[i];
        if (l->world == world && l->dev == dev && l->ino == ino && (!shared || !l->shared) &&
            (holder == 0 || holder == l->holder)) return i;
    }
    return kova_fslocks.held_count;
}

// The lock on the file `dev`, `ino` of `world`, opened by `path` as `fd`, is held by the
// running task: under `kova_fslocks.lock`.
static void kova_fslock_add(void *world, uint64_t dev, uint64_t ino, int32_t fd, bool shared, kova_string path, const char *at) {
    if (kova_fslocks.held_count == kova_fslocks.held_capacity) {
        kova_fslocks.held_capacity = kova_fslocks.held_capacity == 0 ? 4 : kova_fslocks.held_capacity * 2;
        kova_fslocks.held = kova_resize(kova_fslocks.held, kova_fslocks.held_capacity, sizeof *kova_fslocks.held, at);
    }
    char *p = kova_alloc(path.len + 1, at);
    if (path.len > 0) memcpy(p, path.ptr, path.len);
    p[path.len] = 0;
    kova_fslocks.held[kova_fslocks.held_count++] = (struct kova_fslock){world, dev, ino, fd, shared, kova_fslock_holder_id(), world == NULL ? NULL : kova_sim_proc_now(world), p};
}

// Panics, at `at`, if the running task holds a lock on the file `dev`, `ino` of `world`,
// which it opens by `path`, and `stop`'s chain has no time limit: it would wait for itself
// forever. A limit ends that wait as it ends one for another's lock, so the wait goes on
// and fails with `TimedOut` at the limit. A stop, `stop.after(d)`'s included, is no limit,
// requested or not (`kova_os_limited`): so whether the open panics depends on the `io`'s
// chain, never on when another task requests a stop.
static void kova_fslock_check_held(const void *world, const struct kova_stop *stop, uint64_t dev, uint64_t ino, bool shared, kova_string path, const char *at) {
    if (kova_os_limited((void *)stop, at)) return;
    kova_word_lock_take(&kova_fslocks.lock);
    const size_t i = kova_fslock_find(world, dev, ino, shared, kova_fslock_holder_id());
    if (i == kova_fslocks.held_count) {
        kova_word_lock_drop(&kova_fslocks.lock);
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

// Reserve the inode before calling flock, not just after acquiring it.
// Conflicting opens must exclude each other even if the filesystem implements
// flock with process-wide locks. Never unlock another task's lock.
struct kova_fslock_job {
    struct kova_disk_owned work;
    struct kova_fslock_job *next;
    struct kova_open_result file;
    mode_t mode;
    int parent;
    uint8_t how;
    bool close_parent, shared, just_try, reserved, acquired;
    uint8_t failure;
};

// Under kova_fslocks.lock. A helper can take a free inode but never waits here.
static bool kova_fslock_reserve(struct kova_fslock_job *job) {
    const uint64_t dev = job->file.dev, ino = job->file.ino;
    if (kova_fslock_find(NULL, dev, ino, job->shared, 0) != kova_fslocks.held_count) return false;
    for (struct kova_fslock_job *p = kova_fslocks.pending; p != NULL; p = p->next)
        if (p->file.dev == dev && p->file.ino == ino && (!p->shared || !job->shared)) return false;
    job->next = kova_fslocks.pending;
    kova_fslocks.pending = job;
    job->reserved = true;
    return true;
}

static void kova_fslock_unreserve(struct kova_fslock_job *job) {
    struct kova_fslock_job **p = &kova_fslocks.pending;
    while (*p != job) p = &(*p)->next;
    *p = job->next;
}

// Only a library's inline retry loop can borrow the caller's stop. A
// detached helper has no such borrow, even when a signal interrupts it.
static void kova_fslock_acquire(struct kova_fslock_job *job, const struct kova_stop *stop) {
    const int op = (job->shared ? LOCK_SH : LOCK_EX) | (job->just_try ? LOCK_NB : 0);
    for (;;) {
        job->failure = (uint8_t)kova_stop_reason(stop);
        if (job->failure != 0) return;
        if (flock(job->file.fd, op) == 0) {
            job->acquired = true;
            return;
        }
        if (errno == EINTR) continue;
        job->failure = errno == EWOULDBLOCK ? KOVA_TIMED_OUT : kova_os_failure(errno);
        return;
    }
}

static void kova_fslock_run(void *data) {
    struct kova_fslock_job *job = data;
    if (!job->reserved) {
        const char *name = (const char *)(job + 1);
        job->file = job->how == KOVA_OPEN_LOCK ? kova_open_path(name, KOVA_OPEN_LOCK, job->mode)
                                               : kova_open_entry(job->parent, name, job->how);
        if (job->close_parent) {
            kova_disk_close(job->parent);
            job->close_parent = false;
        }
        if (job->file.fd < 0) return;
        // Claim under the table lock: a stop while waiting for the table
        // must still prevent both the reservation and a blocking flock.
        kova_word_lock_take(&kova_fslocks.lock);
        const bool reserved = kova_disk_continue(&job->work) && kova_fslock_reserve(job);
        kova_word_lock_drop(&kova_fslocks.lock);
        if (!reserved) return; // On contention the caller checks for self-lock and waits.
    }
#ifndef KOVA_LIBRARY
    kova_fslock_acquire(job, NULL);
#endif
}

static void kova_fslock_unlock(int fd) {
    while (kova_disk_flock(fd, LOCK_UN) != 0 && errno == EINTR) {
    }
}

static void kova_fslock_discard(void *data) {
    struct kova_fslock_job *job = data;
    if (job->close_parent) kova_disk_close(job->parent);
    if (job->acquired) kova_fslock_unlock(job->file.fd);
    if (job->file.fd >= 0) kova_disk_close(job->file.fd);
    if (job->reserved) {
        kova_word_lock_take(&kova_fslocks.lock);
        kova_fslock_unreserve(job);
        kova_notify_subscribed(kova_fslocks.real_waiters, NULL);
        kova_word_lock_drop(&kova_fslocks.lock);
    }
    free(job);
}

// `os::file_lock` on the real OS. An already expired deadline requests
// one nonblocking try, including the open that identifies the file.
static uint8_t kova_fslock_real(const struct kova_stop *stop, kova_string path, int parent, uint8_t how, uint32_t mode, bool shared, int32_t *out, const char *at) {
    const bool just_try = kova_stop_reason(stop) == KOVA_TIMED_OUT;
    struct kova_fslock_job *job = kova_disk_path(sizeof *job, path, at);
    if (job == NULL) return 4;
    *job = (struct kova_fslock_job){.work = {.run = kova_fslock_run, .discard = kova_fslock_discard},
                                    .file.fd = -1, .mode = (mode_t)mode, .how = how, .shared = shared, .just_try = just_try};
    job->parent = kova_open_parent(parent, just_try ? NULL : stop, &job->close_parent);
    if (job->close_parent && job->parent < 0) {
        const uint8_t failure = kova_os_failure(errno);
        free(job);
        return failure;
    }
    uint8_t stopped = kova_disk_until(&job->work, just_try ? NULL : stop, at);
    if (stopped != 0) return stopped;
    const int32_t fd = job->file.fd;
    const uint64_t dev = job->file.dev, ino = job->file.ino;
    if (fd < 0) {
        free(job);
        return (uint8_t)-fd;
    }
    if (!job->reserved) {
        kova_fslock_check_held(NULL, stop, dev, ino, shared, path, at);
        kova_word_lock_take(&kova_fslocks.lock);
        while ((stopped = (uint8_t)kova_stop_reason(stop)) == 0 && !kova_fslock_reserve(job))
            kova_park_subscribed(&kova_fslocks.lock, &kova_fslocks.real_waiters, NULL, stop, at);
        kova_word_lock_drop(&kova_fslocks.lock);
        if (stopped != 0) {
            kova_fslock_discard(job);
            return stopped;
        }
#ifndef KOVA_LIBRARY
        stopped = kova_disk_until(&job->work, stop, at);
        if (stopped != 0) return stopped;
#endif
    }
#ifdef KOVA_LIBRARY
    // An export must join all its threads before returning to C (dlclose).
    // An abandoned flock would turn its timeout back into an unbounded wait.
    job->just_try = stop != NULL;
    for (;;) {
        kova_fslock_acquire(job, just_try ? NULL : stop);
        if (job->failure != KOVA_TIMED_OUT || just_try) break;
        job->failure = kova_os_sleep(NULL, (void *)stop, 1000000, at);
        if (job->failure != 0) break;
    }
#endif
    if (job->failure != 0) {
        const uint8_t failure = job->failure;
        kova_fslock_discard(job);
        return failure;
    }
    kova_word_lock_take(&kova_fslocks.lock);
    kova_fslock_unreserve(job);
    kova_fslock_add(NULL, dev, ino, fd, shared, path, at);
    kova_word_lock_drop(&kova_fslocks.lock);
    free(job);
    *out = fd;
    return 0;
}

// The running task of world `w`, with turns, waits for a lock of the world to be let go, or
// for `stop` to stop: `why` and `fix` phrase a deadlock.
static void kova_fslock_wait(struct kova_world *w, const struct kova_stop *stop, const char *why, const char *fix, const char *at) {
    struct kova_turn *me = kova_sim_me(w);
    kova_word_lock_take(&kova_fslocks.lock);
    if (kova_fslocks.waiting_count == kova_fslocks.waiting_capacity) {
        kova_fslocks.waiting_capacity = kova_fslocks.waiting_capacity == 0 ? 4 : kova_fslocks.waiting_capacity * 2;
        kova_fslocks.waiting = kova_resize(kova_fslocks.waiting, kova_fslocks.waiting_capacity, sizeof *kova_fslocks.waiting, at);
    }
    kova_fslocks.waiting[kova_fslocks.waiting_count++] = (struct kova_fslock_waiter){w, me};
    kova_word_lock_drop(&kova_fslocks.lock);
    kova_sim_wait(w, stop, why, fix, at);
    // A stop may have ended the wait, which no let-go has taken out.
    kova_word_lock_take(&kova_fslocks.lock);
    for (size_t i = 0; i < kova_fslocks.waiting_count; i++) {
        if (kova_fslocks.waiting[i].turn != me) continue;
        kova_fslocks.waiting[i] = kova_fslocks.waiting[--kova_fslocks.waiting_count];
        break;
    }
    kova_word_lock_drop(&kova_fslocks.lock);
}

// `os::file_lock` on a simulated world: its file opened as one to append to is, made where
// missing with `mode` less the umask, and one already there refused without the read bit
// too, as `O_RDWR` would be; the open that makes a file opens it whatever its mode.
static uint8_t kova_fslock_sim(void *world, const struct kova_stop *stop, kova_string path, uint32_t mode, int32_t *out, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    bool made;
    const int32_t fd = kova_sim_open(w, path, 2, mode, &made, at);
    if (fd < 0) return (uint8_t)-fd;
    const size_t node = w->opens[fd - 3].node;
    if (!made && !kova_sim_may(w, node, 0400)) {
        kova_os_close(world, fd, at);
        return 6;
    }
    kova_fslock_check_held(world, stop, 0, node, false, path, at);
    char why[512];
    snprintf(why, sizeof why, "waits for the fs::Lock on \"%.*s\", which another task holds", (int)(path.len < 400 ? path.len : 400), (const char *)path.ptr);
    const char *fix = "open locks in one order in every task, and wait for no other task while one is held";
    for (;;) {
        kova_word_lock_take(&kova_fslocks.lock);
        const bool free_now = kova_fslock_find(world, 0, node, false, 0) == kova_fslocks.held_count;
        if (free_now) {
            kova_fslock_add(world, 0, node, fd, false, path, at);
            kova_word_lock_drop(&kova_fslocks.lock);
            *out = fd;
            return 0;
        }
        kova_word_lock_drop(&kova_fslocks.lock);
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
    if (world == NULL) return kova_fslock_real(stop, *path, AT_FDCWD, KOVA_OPEN_LOCK, mode, false, out, at);
    return kova_fslock_sim(world, stop, *path, mode, out, at);
}

KOVA_RT uint8_t kova_native_os_lock_entry(void *world, void *stop, int32_t parent, const kova_string *name, bool shared, bool create, int32_t *out, const char *at) {
    if (kova_stop_reason(stop) == KOVA_CANCELLED) return KOVA_CANCELLED;
    if (world != NULL || !kova_entry_name(*name)) return 4;
    return kova_fslock_real(stop, *name, parent, create ? KOVA_OPEN_CREATE_LOCK : KOVA_OPEN_ENTRY_LOCK, 0, shared, out, at);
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
KOVA_SYS void kova_fslock_proc_ends(const void *world, const void *proc) {
    kova_word_lock_take(&kova_fslocks.lock);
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
    kova_word_lock_drop(&kova_fslocks.lock);
}

// `os::file_unlock(world, fd)`: the lock let go, and every task of its world that waits for one
// tries again, then the file closed. On the real OS `flock`'s unlock lets go, not the close,
// which leaves the lock held while a child process holds a copy of the descriptor. An unlock
// that fails otherwise than by a signal leaves it to the close, as a drop can't report one.
KOVA_RT void kova_os_file_unlock(void *world, int32_t fd, const char *at) {
    if (world != NULL) kova_sim_mine(world, at);
    else kova_fslock_unlock(fd);
    kova_word_lock_take(&kova_fslocks.lock);
    for (size_t i = 0; i < kova_fslocks.held_count; i++) {
        if (kova_fslocks.held[i].world != world || kova_fslocks.held[i].fd != fd) continue;
        kova_fslock_let_go(i);
        break;
    }
    if (world == NULL) kova_notify_subscribed(kova_fslocks.real_waiters, NULL);
    else kova_fslock_wake(world);
    kova_word_lock_drop(&kova_fslocks.lock);
    kova_os_close(world, fd, at);
}

// The fs lock registry retains capacity for reuse. Drop empty tables before
// counting live allocations, without hiding a lock or waiter left behind.
KOVA_SYS void kova_fslocks_release_idle(void) {
    kova_word_lock_take(&kova_fslocks.lock);
    if (kova_fslocks.held_count == 0) {
        free(kova_fslocks.held);
        kova_fslocks.held = NULL;
        kova_fslocks.held_capacity = 0;
    }
    if (kova_fslocks.waiting_count == 0) {
        free(kova_fslocks.waiting);
        kova_fslocks.waiting = NULL;
        kova_fslocks.waiting_capacity = 0;
    }
    kova_word_lock_drop(&kova_fslocks.lock);
}
