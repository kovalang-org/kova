// The caller and helper meet under one lock, the native queue's on epoll.
// Only there can a helper read the borrowed stop or notify the caller.
static void kova_disk_finish(void *data) {
    struct kova_disk_owned *job = data;
    struct kova_word_lock *lock = job->lock;
    job->run(job);
    kova_word_lock_take(lock);
    const bool abandoned = job->abandoned;
    job->done = true;
    if (job->waiter != NULL) kova_notify(job->waiter);
    kova_word_lock_drop(lock);
    if (abandoned) job->discard(job);
}

// The epoll pool checks the stop as it claims the job. A thread started
// directly must do the same, before touching the file system.
static void kova_disk_thread(void *data) {
    struct kova_disk_owned *job = data;
    struct kova_word_lock *lock = job->lock;
    kova_word_lock_take(lock);
    const bool abandoned = job->abandoned;
    const bool run = !abandoned && kova_stop_reason(job->stop) == 0;
    if (!run) job->done = true;
    kova_word_lock_drop(lock);
    if (run) kova_disk_finish(job);
    else if (abandoned) job->discard(job);
}

// Claim another operation on the same helper. The stop is borrowed only
// under the caller's lock; a job with no lock has no stop.
static bool kova_disk_continue(struct kova_disk_owned *job) {
    if (job->lock == NULL) return true;
    kova_word_lock_take(job->lock);
    const bool run = !job->abandoned && kova_stop_reason(job->stop) == 0;
    kova_word_lock_drop(job->lock);
    return run;
}

// A helper costs its caller two thread switches, several times the work of opening a cached file.
// So a caller that may not wait first tries the job where that is sure not to wait.
static uint8_t kova_disk_until(struct kova_disk_owned *job, const struct kova_stop *stop, const char *at) {
#ifdef KOVA_DISK_NOW
    if (job->now != NULL && (stop != NULL || kova_io_native_active())) {
        int stopped = kova_stop_reason(stop);
        if (!stopped && job->now(job)) {
#ifdef KOVA_INTERNAL_IO_EPOLL
            if (kova_io_native_active()) kova_io_disk_turn(at);
#endif
            // As when a helper finished before we woke, a stop still wins the open.
            stopped = kova_stop_reason(stop);
            if (!stopped) return 0;
        }
        if (stopped) {
            job->discard(job);
            return (uint8_t)stopped;
        }
    }
#endif
    if (stop == NULL) return kova_disk_job(job->run, job, NULL, at);
    static struct kova_word_lock threads;
    struct kova_word_lock *lock = &threads;
    bool dispatched = true;
#ifdef KOVA_INTERNAL_IO_EPOLL
    struct kova_io_job entry = {.run = kova_disk_finish, .data = job, .stop = stop, .detached = true};
    if (kova_io_native_active()) lock = &kova_native.lock;
#endif
    job->lock = lock;
    job->stop = stop;
    job->done = false; // A completed job can be submitted again.
    // A direct helper needs this lock to check the stop. Start it unlocked:
    // thread start publishes the job, and done records even a completion
    // before we subscribe. Only the epoll queue needs the lock at submission.
    if (lock == &threads) kova_thread_go(kova_disk_thread, job, at);
    kova_word_lock_take(lock);
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (lock == &kova_native.lock) dispatched = kova_io_submit(&entry, at) == 0;
#endif
    int stopped;
    while ((stopped = kova_stop_reason(stop)) == 0 && !job->done)
        kova_park_notified(lock, &job->waiter, stop, at);
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (lock == &kova_native.lock && dispatched && !entry.claimed) {
        kova_io_withdraw(&entry);
        dispatched = false;
    }
#endif
    job->stop = NULL;
    const bool discard = stopped != 0 && (!dispatched || job->done);
    if (stopped != 0 && !discard) {
        job->abandoned = true;
#ifdef KOVA_CHECKED_HEAP
        kova_heap_job_block(job, true);
#endif
    }
    kova_word_lock_drop(lock);
    if (discard) job->discard(job);
    return (uint8_t)stopped;
}
