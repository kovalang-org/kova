#ifdef KOVA_INTERNAL_IO_EPOLL
// FIFO for space in the native queue. A waiting stack subscribes under
// the pool lock. There is no job to retire when a stop wins at admission.
struct kova_io_submitter {
    struct kova_io_submitter *prev, *next;
    struct kova_waiter *waiter;
};

struct kova_io_submitters {
    struct kova_io_submitter *first, *last;
};

// The cap bounds native resources, not opaque syscall or C dependencies.
#define KOVA_NATIVE_QUEUE 8
static const size_t kova_native_threads = 512;
static const time_t kova_native_idle_seconds = 30;

struct kova_io_job {
    void (*run)(void *);
    void *data;
    const struct kova_stop *stop;
    int error;
    bool detached, claimed, done;
    struct kova_waiter *waiter;
    struct kova_io_job *next_release;
};

KOVA_STATE struct {
    struct kova_word_lock lock;
    // Bumped under the lock for each job queued; an idle helper sleeps on it.
    uint32_t work;
    struct kova_io_job *jobs[KOVA_NATIVE_QUEUE];
    size_t count, threads, running;
    struct kova_io_submitters submitters;
    struct kova_io_job *last_release;
} kova_native;

static void kova_io_submit_space(void) {
    struct kova_io_submitter *first = kova_native.submitters.first;
    if (kova_native.count < KOVA_NATIVE_QUEUE && first != NULL && first->waiter != NULL)
        kova_notify(first->waiter);
}

// Under the pool lock: both claiming and withdrawing release a queue slot.
static void kova_io_job_remove(size_t i) {
    --kova_native.count;
    memmove(kova_native.jobs + i, kova_native.jobs + i + 1, (kova_native.count - i) * sizeof *kova_native.jobs);
    kova_native.jobs[kova_native.count] = NULL;
    kova_io_submit_space();
}

static void kova_io_withdraw(struct kova_io_job *job) {
    for (size_t i = 0; i < kova_native.count; i++) {
        if (kova_native.jobs[i] != job) continue;
        kova_io_job_remove(i);
        return;
    }
    // A helper already discarded the stopped job.
}

static void kova_io_complete(struct kova_io_job *job, int error) {
    job->error = error;
    job->done = true;
    if (job->waiter != NULL) kova_notify(job->waiter);
}

static void *kova_io_native_worker(void *unused) {
    (void)unused;
    kova_word_lock_take(&kova_native.lock);
    for (;;) {
        if (kova_native.count == 0) {
            // Keep helpers warm across bursts, not for the process's high water.
            const uint64_t idle = kova_sys_monotonic() + (uint64_t)kova_native_idle_seconds * 1000000000u;
            for (uint64_t now = kova_sys_monotonic(); kova_native.count == 0 && now < idle; now = kova_sys_monotonic()) {
                const uint32_t seen = __atomic_load_n(&kova_native.work, __ATOMIC_RELAXED);
                const struct timespec left = {(time_t)((idle - now) / 1000000000u), (long)((idle - now) % 1000000000u)};
                kova_word_lock_drop(&kova_native.lock);
                kova_park_check();
                syscall(SYS_futex, &kova_native.work, FUTEX_WAIT_PRIVATE, seen, &left, NULL, 0);
                kova_word_lock_take(&kova_native.lock);
            }
            if (kova_native.count == 0) break;
        }
        struct kova_io_job *job = kova_native.jobs[0];
        kova_io_job_remove(0);
        // A stopped caller cannot return until it regains the lock. It is
        // subscribed to the stop, so discarding needs no completion wake.
        if (kova_stop_reason(job->stop) != 0) continue;
        job->claimed = true;
        void (*run)(void *) = job->run;
        void *data = job->data;
        const int initial_errno = job->error;
        if (job->detached) job = NULL; // The queue record can now go away.
        kova_native.running++;
        kova_word_lock_drop(&kova_native.lock);

        errno = initial_errno;
        run(data);
        const int saved = errno;

        kova_word_lock_take(&kova_native.lock);
        kova_native.running--;
        if (job != NULL) kova_io_complete(job, saved);
    }
    // Coordinate retirement with submission: either this helper sees the
    // job or the next submitter sees the free slot and can replace it.
    kova_native.threads--;
    kova_word_lock_drop(&kova_native.lock);
    kova_waiter_close();
    return NULL;
}

static void kova_io_start_helper(void *unused) {
    (void)unused;
    if (kova_sys_thread_start(NULL, KOVA_STACK_SIZE, kova_io_native_worker, NULL) != 0)
        kova_panic("the system can't start a native I/O helper thread", "native I/O");
}

// Reserve the thread here, but start it only once the caller has finished
// filling in the job and released the queue lock.
static uint8_t kova_io_submit(struct kova_io_job *job, const char *at) {
    struct kova_io_submitters *line = &kova_native.submitters;
    int stopped = kova_stop_reason(job->stop);
    if (stopped == 0 && (line->first != NULL || kova_native.count == KOVA_NATIVE_QUEUE)) {
        struct kova_io_submitter me = {.prev = line->last};
        if (me.prev != NULL) me.prev->next = &me;
        else line->first = &me;
        line->last = &me;
        while ((stopped = kova_stop_reason(job->stop)) == 0 &&
               (line->first != &me || kova_native.count == KOVA_NATIVE_QUEUE))
            kova_io_park_notified(&kova_native.lock, &me.waiter, job->stop, at);
        if (me.prev != NULL) me.prev->next = me.next;
        else line->first = me.next;
        if (me.next != NULL) me.next->prev = me.prev;
        else line->last = me.prev;
        if (stopped != 0) kova_io_submit_space();
    }
    if (stopped != 0) return (uint8_t)stopped;
    if (kova_native.threads < kova_native_threads && kova_native.running + kova_native.count >= kova_native.threads) {
        kova_native.threads++;
        kova_after_drop(kova_io_start_helper, NULL);
    }
    kova_native.jobs[kova_native.count++] = job;
    __atomic_add_fetch(&kova_native.work, 1, __ATOMIC_RELAXED);
    kova_after_drop(kova_wake_word, &kova_native.work);
    kova_io_submit_space();
    return 0;
}

// A stopped walk still has to close its parents. Never queue that close
// behind the stalled child that took the last helper, or an unlock behind
// blocked lock waits. One extra thread drains only these releases. Each
// caller waits for completion as usual, keeping its queue entry alive.
static void kova_io_release(void *data) {
    struct kova_io_job *job = data;
    do {
        errno = job->error;
        job->run(job->data);
        const int saved = errno;
        kova_word_lock_take(&kova_native.lock);
        kova_io_complete(job, saved);
        job = job->next_release;
        if (job == NULL) kova_native.last_release = NULL;
        kova_word_lock_drop(&kova_native.lock);
    } while (job != NULL);
}

#ifdef KOVA_CPU_FIBERS
static bool kova_stream_direct(void (*run)(void *), void *data);

// A direct transfer may block, but needs no helper's own waiter or
// callbacks. Lend this very thread instead. Count it against the native
// bound, leaving room for a normal helper to drain queued jobs.
static bool kova_io_lend(void (*run)(void *), void *data, const struct kova_stop *stop) {
    kova_word_lock_take(&kova_native.lock);
    if (kova_native.threads + 1 >= kova_native_threads || kova_native.count ||
        kova_native.submitters.first != NULL || kova_stop_reason(stop)) {
        kova_word_lock_drop(&kova_native.lock);
        return false;
    }
    kova_native.threads++;
    kova_native.running++;
    kova_word_lock_drop(&kova_native.lock);
    struct kova_cpu_slots *cpu = kova_cpu_current();
    kova_word_lock_take(&cpu->lock);
    cpu->io_running--;
    kova_cpu_unlock(cpu);
    run(data);
    const int saved = errno;
    kova_word_lock_take(&kova_native.lock);
    kova_native.threads--;
    kova_native.running--;
    kova_word_lock_drop(&kova_native.lock);
    kova_word_lock_take(&cpu->lock);
    cpu->io_running++;
    kova_io_turn_locked(cpu);
    errno = saved;
    return true;
}
#endif

// A disk call made on the worker doesn't park, as one that a helper makes does. So that a task
// with only such calls doesn't keep the worker, every 16th gives the others a turn.
KOVA_LOCAL(unsigned, kova_io_disk_calls)
#define kova_io_disk_calls (*kova_io_disk_calls_here())
static void kova_io_disk_turn(const char *at) {
    if (++kova_io_disk_calls % 16 == 0) kova_io_after_accept(at);
}

// The mutex publishes both directions, including accesses to caller memory
// (also under TSan). A stop can prevent dispatch, not undo a claimed syscall
// or release its borrow. A claimed job waits for completion, not for stop.
static uint8_t kova_io_borrow_until(void (*run)(void *), void *data, const struct kova_stop *stop, const char *at) {
    const int initial_errno = errno;
    if (kova_stop_reason(stop) == 0 && kova_disk_now(run, data)) {
        kova_io_disk_turn(at);
        return 0;
    }
    errno = initial_errno;
#ifdef KOVA_CPU_FIBERS
    if (kova_stream_direct(run, data) && kova_io_lend(run, data, stop)) return 0;
#endif
    struct kova_io_job job = {.run = run, .data = data, .stop = stop, .error = initial_errno};
    kova_word_lock_take(&kova_native.lock);
    uint8_t stopped = 0;
    if ((kova_native.running + kova_native.count >= kova_native_threads ||
         kova_native.count == KOVA_NATIVE_QUEUE || kova_native.submitters.first != NULL) &&
        kova_disk_is_release(run, data)) {
        job.claimed = true;
        if (kova_native.last_release == NULL) kova_thread_go(kova_io_release, &job, at);
        else kova_native.last_release->next_release = &job;
        kova_native.last_release = &job;
    } else stopped = kova_io_submit(&job, at);
    if (stopped == 0) {
        while (!job.done) {
            if (!job.claimed && (stopped = (uint8_t)kova_stop_reason(stop)) != 0) {
                kova_io_withdraw(&job);
                break;
            }
            kova_io_park_notified(&kova_native.lock, &job.waiter, job.claimed ? NULL : stop, at);
        }
    }
    kova_word_lock_drop(&kova_native.lock);
    errno = job.error;
    return stopped;
}

static void kova_io_borrow_call(void (*run)(void *), void *data, const char *at) {
    (void)kova_io_borrow_until(run, data, NULL, at);
}

static void kova_io_c_run(void *data) {
    const struct kova_io_c_work *work = data;
    const int saved = errno;
    kova_stack_start();
    errno = saved;
    // Do not install the caller's task or dispatcher on this native thread.
    // Nested wrappers and synchronous callbacks already run here.
    const char *outer = kova_caller;
    kova_caller = work->at;
#ifdef KOVA_TRACE
    // The trace goes on from the callback's frames to the caller's (`core/trace.h`).
    struct kova_frame *trace = kova_top;
    struct kova_trace_jump jump = work->trace;
    kova_top = &jump.frame;
#endif
    kova_io_c_current = work;
    work->run(work->args);
    kova_io_c_current = NULL;
    kova_waiter_close();
#ifdef KOVA_TRACE
    kova_top = trace;
#endif
    kova_caller = outer;
}

KOVA_FN bool kova_io_c_call(void (*run)(void *), void *args, const char *at) {
    // The native root of a real group can drive dispatch while it waits, too.
    if (kova_io_group == NULL || kova_sim_now != NULL) return false;
    struct kova_io_c_work work = {.run = run, .args = args, .at = at,
                                  .lock_owner = kova_lock_id(kova_task_now), .read_holds = kova_rw_holds,
#ifdef KOVA_TRACE
                                  .trace = KOVA_TRACE_HERE(),
#endif
    };
    kova_io_borrow_call(kova_io_c_run, &work, at);
    return true;
}
#endif

KOVA_FN bool kova_io_native_active(void) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    return kova_io_group != NULL;
#else
    return false;
#endif
}
