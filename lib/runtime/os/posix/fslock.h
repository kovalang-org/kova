// `fs::Lock` on the real disk (`core/locks.h`): `flock`'s exclusive lock on a file opened to read and
// write, made where missing; a helper blocks in `flock` while the caller waits on its stop. Two opens
// of one file in one process are two locks, which wait for each other, as two processes' do. The lock
// is the open file's, and every copy of
// the descriptor holds it: a child another thread starts (`posix_spawn`) holds one from its
// start until its `exec`, where `O_CLOEXEC` closes it, and a child C `fork`s holds one until
// it closes it. So a release unlocks before it closes, which lets go at once whatever copies
// are left.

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

// A lock of `os::file_lock` or `os::lock_entry` on the real OS. An already expired deadline requests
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

KOVA_SYS uint8_t kova_real_file_lock(const struct kova_stop *stop, kova_string path, uint32_t mode, int32_t *out, const char *at) {
    return kova_fslock_real(stop, path, AT_FDCWD, KOVA_OPEN_LOCK, mode, false, out, at);
}

// `flock`'s unlock lets go, not the close, which leaves the lock held while a child process holds a copy
// of the descriptor. An unlock that fails otherwise than by a signal leaves it to the close, as a drop
// can't report one.
KOVA_SYS void kova_real_file_unlock(int32_t fd) {
    kova_fslock_unlock(fd);
}

KOVA_RT uint8_t kova_native_os_lock_entry(void *world, void *stop, int32_t parent, const kova_string *name, bool shared, bool create, int32_t *out, const char *at) {
    if (kova_stop_reason(stop) == KOVA_CANCELLED) return KOVA_CANCELLED;
    if (world != NULL || !kova_entry_name(*name)) return 4;
    return kova_fslock_real(stop, *name, parent, create ? KOVA_OPEN_CREATE_LOCK : KOVA_OPEN_ENTRY_LOCK, 0, shared, out, at);
}
