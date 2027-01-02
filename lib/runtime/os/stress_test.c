// The runtime's stress suite: tasks that hand data to each other, through the runtime's own
// hand-offs, as fast as they can for a time, each check of data the hand-off must make visible.
// A processor that reorders memory, as an arm64 one does, shows an order missing from a
// hand-off as data read stale; x86-64 shows few such misses, so the suite's verdict is the
// arm64 one, on the hardware: an emulator runs on its host's order. A wake that a hand-off loses
// hangs the suite, which its runner ends as a failure.
//
// Each pattern runs on an `io` group, whose tasks use movable stacks, pinned fibers or threads,
// as the build's I/O backend is, and on a `cpu` group, whose tasks run on the CPU pool:
// - a channel passes records between producers and consumers, buffered and unbuffered;
// - two tasks pass a record back and forth through unbuffered channels, each parking each time;
// - a group's `}` reads what its tasks wrote, and runs each once, also where it runs some itself;
// - a task writes, then requests a `std::Stop` or fails its group, and the tasks it stops,
//   parked in a receive or polling, read what it wrote: polling, with no lock between them;
// - tasks that wait for a pipe's bytes are ended by them, by a stop, or by those and a time at once;
// - tasks change data under a `std::Mutex` and a `std::ReadWriteMutex`, and readers check it.
//
//   stress_test [SECONDS]   (default 2; 0 runs one round)
#include "object.c"

#include <stdio.h>

static const char *const here = "the stress suite";
static unsigned failures;

#define CHECK(ok) check((ok), #ok, __LINE__)
static void check(bool ok, const char *what, int line) {
    if (ok) return;
    if (__atomic_fetch_add(&failures, 1, __ATOMIC_RELAXED) < 20) fprintf(stderr, "stress_test.c:%d: failed: %s\n", line, what);
}

// ── Records: words that only make sense together ─────────────────────────────────────────────
struct rec {
    uint64_t w[6];
    // Written by the task that took the record, read once its group has ended.
    uint64_t ack;
};

static uint64_t word(uint64_t seed, int k) {
    return seed * 0x9e3779b97f4a7c15u + (uint64_t)k;
}

static void fill(struct rec *r, uint64_t seed) {
    for (int k = 0; k < 6; k++) r->w[k] = word(seed, k);
}

static bool whole(const struct rec *r, uint64_t seed) {
    for (int k = 0; k < 6; k++) {
        if (r->w[k] != word(seed, k)) return false;
    }
    return true;
}

// Each round's records differ from every earlier round's, so a stale read is a wrong one.
static uint64_t round_seed;

// ── Tasks, as compiled code starts them ──────────────────────────────────────────────────────
static void *root_cap[2];

struct job {
    bool (*fn)(struct job *);
    void *test;
    size_t index;
    // The capability, narrowed by the group: its stop ends with the group's.
    void **cap;
};

static KOVA_ABI bool job_run(void *payload, void *result, const char *at) {
    (void)result;
    (void)at;
    struct job *j = payload;
    return j->fn(j);
}

#if defined(KOVA_TRACE) && defined(KOVA_INTERNAL_IO_EPOLL)
static const struct kova_io_site job_site = {.fn = "stress", .at = "stress_test.c"};
#define JOB_SITE ((void *)&job_site)
#else
#define JOB_SITE NULL
#endif

static struct kova_group *open_group(bool io) {
    return kova_core_group_open(root_cap, SIZE_MAX, io, here);
}

static void spawn(struct kova_group *g, bool (*fn)(struct job *), void *test, size_t index) {
    const struct job j = {.fn = fn, .test = test, .index = index, .cap = root_cap};
    const size_t caps[1] = {offsetof(struct job, cap)};
#ifdef KOVA_TRACED_ENTRIES
    void *r = kova_native_task_prepare(g, &j, sizeof j, caps, 1, here, 0, 0, 16, 0);
#else
    void *r = kova_native_task_prepare(g, &j, sizeof j, caps, 1, here, 0, 0, 16);
#endif
    kova_native_task_enqueue(g, r, job_run, here, JOB_SITE, NULL, NULL, NULL, 0, 0);
}

// Waits for the group's tasks and ends it: whether a task failed.
static bool end_group(struct kova_group *g) {
    kova_native_group_wait(g);
    const bool failed = kova_native_group_failed(g, 0) != 0;
    kova_native_group_close(g);
    return failed;
}

static void *stop_of(struct job *j) {
    return j->cap[1];
}

// A channel's end, dropped; the last frees the channel.
static void drop_end(void *chan, bool sender) {
    if (kova_os_chan_drop(chan, sender, here)) kova_os_chan_free(chan, here);
}

// Sends `r` as `std` does: into the slot the send gives, under the channel's lock.
static bool send_rec(void *chan, struct rec **ring, struct rec *r, void *stop) {
    const size_t slot = kova_os_chan_send(chan, NULL, stop, here);
    if (slot == 0) return false;
    ring[slot - 1] = r;
    return kova_os_chan_sent(chan, NULL, stop, here);
}

static struct rec *receive_rec(void *chan, struct rec **ring, void *stop) {
    const size_t slot = kova_os_chan_receive(chan, NULL, stop, here);
    if (slot == 0) return NULL;
    struct rec *r = ring[slot - 1];
    kova_os_chan_received(chan, true, here);
    return r;
}

// ── A channel between producers and consumers ────────────────────────────────────────────────
enum { PRODUCERS = 3, CONSUMERS = 3, MESSAGES = 1500, ROOM = 4 };

static struct {
    void *chan;
    struct rec *ring[ROOM];
    struct rec recs[PRODUCERS][MESSAGES];
    size_t got[CONSUMERS];
    uint64_t seed;
} pass;

static uint64_t pass_seed(size_t producer, size_t k) {
    return pass.seed + producer * MESSAGES + k;
}

static bool pass_produce(struct job *j) {
    for (size_t k = 0; k < MESSAGES; k++) {
        struct rec *r = &pass.recs[j->index][k];
        fill(r, pass_seed(j->index, k));
        CHECK(send_rec(pass.chan, pass.ring, r, stop_of(j)));
    }
    drop_end(pass.chan, true);
    return false;
}

static bool pass_consume(struct job *j) {
    struct rec *r;
    while ((r = receive_rec(pass.chan, pass.ring, stop_of(j))) != NULL) {
        const size_t producer = (size_t)(r - &pass.recs[0][0]) / MESSAGES;
        const size_t k = (size_t)(r - &pass.recs[0][0]) % MESSAGES;
        CHECK(whole(r, pass_seed(producer, k)));
        r->ack = r->w[0] + 1;
        pass.got[j->index]++;
    }
    drop_end(pass.chan, false);
    return false;
}

static void test_pass(bool io, size_t room) {
    pass.seed = round_seed;
    round_seed += PRODUCERS * MESSAGES;
    pass.chan = kova_os_chan_new(room, here);
    for (size_t i = 1; i < PRODUCERS; i++) kova_os_chan_clone(pass.chan, true, here);
    for (size_t i = 1; i < CONSUMERS; i++) kova_os_chan_clone(pass.chan, false, here);
    for (size_t i = 0; i < CONSUMERS; i++) pass.got[i] = 0;
    struct kova_group *g = open_group(io);
    for (size_t i = 0; i < CONSUMERS; i++) spawn(g, pass_consume, NULL, i);
    for (size_t i = 0; i < PRODUCERS; i++) spawn(g, pass_produce, NULL, i);
    CHECK(!end_group(g));
    size_t got = 0;
    for (size_t i = 0; i < CONSUMERS; i++) got += pass.got[i];
    CHECK(got == PRODUCERS * MESSAGES);
    for (size_t i = 0; i < PRODUCERS; i++) {
        for (size_t k = 0; k < MESSAGES; k++) CHECK(pass.recs[i][k].ack == word(pass_seed(i, k), 0) + 1);
    }
}

static void test_pass_buffered(bool io) {
    test_pass(io, ROOM);
}

static void test_pass_unbuffered(bool io) {
    test_pass(io, 0);
}

// ── A record passed back and forth, each wait a park ─────────────────────────────────────────
enum { VOLLEYS = 2000 };

static struct {
    void *there, *back;
    struct rec *ring_there[1], *ring_back[1];
    struct rec ball[2];
    uint64_t seed;
} rally;

static bool rally_serve(struct job *j) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    errno = EDOM;
#endif
    for (size_t k = 0; k < VOLLEYS; k++) {
        struct rec *r = &rally.ball[k % 2];
        fill(r, rally.seed + 2 * k);
        CHECK(send_rec(rally.there, rally.ring_there, r, stop_of(j)));
        struct rec *back = receive_rec(rally.back, rally.ring_back, stop_of(j));
#ifdef KOVA_INTERNAL_IO_EPOLL
        CHECK(errno == EDOM);
#endif
        CHECK(back == r && whole(back, rally.seed + 2 * k + 1));
    }
    drop_end(rally.there, true);
    drop_end(rally.back, false);
    return false;
}

static bool rally_return(struct job *j) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    errno = ERANGE;
#endif
    struct rec *r;
    for (size_t k = 0; (r = receive_rec(rally.there, rally.ring_there, stop_of(j))) != NULL; k++) {
#ifdef KOVA_INTERNAL_IO_EPOLL
        CHECK(errno == ERANGE);
#endif
        CHECK(whole(r, rally.seed + 2 * k));
        fill(r, rally.seed + 2 * k + 1);
        CHECK(send_rec(rally.back, rally.ring_back, r, stop_of(j)));
    }
    drop_end(rally.there, false);
    drop_end(rally.back, true);
    return false;
}

static void test_rally(bool io) {
    rally.seed = round_seed;
    round_seed += 2 * VOLLEYS;
    rally.there = kova_os_chan_new(0, here);
    rally.back = kova_os_chan_new(0, here);
    struct kova_group *g = open_group(io);
    spawn(g, rally_return, NULL, 0);
    spawn(g, rally_serve, NULL, 0);
    CHECK(!end_group(g));
}

// ── A group's `}` reads what its tasks wrote ─────────────────────────────────────────────────
enum { JOINERS = 16, JOINS = 20 };

static struct rec joined[JOINERS];
static uint64_t join_seed;

static bool join_write(struct job *j) {
    fill(&joined[j->index], join_seed + j->index);
    return false;
}

static void test_join(bool io) {
    for (int n = 0; n < JOINS; n++) {
        join_seed = round_seed;
        round_seed += JOINERS;
        struct kova_group *g = open_group(io);
        for (size_t i = 0; i < JOINERS; i++) spawn(g, join_write, NULL, i);
        CHECK(!end_group(g));
        for (size_t i = 0; i < JOINERS; i++) CHECK(whole(&joined[i], join_seed + i));
    }
}

// ── Short groups in a loop, whose join runs the last task itself if its thread is still waking ──
enum { SHORT_TASKS = 3, SHORT_ROUNDS = 60 };

struct short_group {
    struct rec rec[SHORT_TASKS];
    uint32_t runs[SHORT_TASKS];
    uint64_t seed;
    void *chan;
    struct rec *ring[1];
    // How deep its tasks nest, and the one that fails.
    size_t depth, fails;
};

static void short_round(bool io, size_t depth, uint64_t seed);

static bool short_task(struct job *j) {
    struct short_group *s = j->test;
    if (s->depth > 0) short_round(false, s->depth - 1, s->seed + j->index);
    __atomic_add_fetch(&s->runs[j->index], 1, __ATOMIC_RELAXED);
    fill(&s->rec[j->index], s->seed + j->index);
    if (s->chan != NULL && j->index == SHORT_TASKS - 1) CHECK(send_rec(s->chan, s->ring, &s->rec[j->index], stop_of(j)));
    return j->index == s->fails;
}

static void short_round(bool io, size_t depth, uint64_t seed) {
    // Uncapped, capped, one at a time, one that fails, and one whose opener waits for the last task
    // before it joins.
    for (size_t kind = 0; kind < 5; kind++) {
        if (kind == 4 && io) continue;
        struct short_group s = {.seed = seed, .depth = depth, .fails = kind == 3 ? 0 : SHORT_TASKS};
        if (kind == 4) s.chan = kova_os_chan_new(1, here);
        struct kova_group *g = kova_core_group_open(root_cap, kind == 1 ? SHORT_TASKS - 1 : kind == 2 ? 1 : SIZE_MAX, io, here);
        for (size_t i = 0; i < SHORT_TASKS; i++) spawn(g, short_task, &s, i);
        if (kind == 4) CHECK(receive_rec(s.chan, s.ring, NULL) == &s.rec[SHORT_TASKS - 1]);
        CHECK(end_group(g) == (kind == 3));
        for (size_t i = 0; i < SHORT_TASKS; i++) {
            CHECK(s.runs[i] == 1 || (kind == 3 && i > 0 && s.runs[i] == 0));
            if (s.runs[i] != 0) CHECK(whole(&s.rec[i], seed + i));
        }
        if (kind == 4) {
            drop_end(s.chan, false);
            drop_end(s.chan, true);
        }
    }
}

static void test_short(bool io) {
    for (int n = 0; n < SHORT_ROUNDS; n++) {
        short_round(io, n % 20 == 0 ? 2 : 0, round_seed);
        round_seed += 2 * SHORT_TASKS;
    }
}

// ── A stop and what was written before it ────────────────────────────────────────────────────
enum { STOPPED = 6 };

static struct {
    void *stop; // A `std::Stop`.
    void *chan; // No task sends on it: a receive ends only by a stop.
    struct rec *ring[1];
    struct rec before;
    uint64_t seed;
} halt;

static bool halt_request(struct job *j) {
    (void)j;
    fill(&halt.before, halt.seed);
    kova_os_stop_request(halt.stop, here);
    return false;
}

// Parked in a receive through `io.until(stop)`'s stop.
static bool halt_wait(struct job *j) {
    void *until = kova_os_until(NULL, stop_of(j), halt.stop, here);
    CHECK(receive_rec(halt.chan, halt.ring, until) == NULL);
    CHECK(kova_stop_reason(until) == KOVA_CANCELLED);
    kova_os_stop_drop(until, here);
    CHECK(whole(&halt.before, halt.seed));
    return false;
}

static void halt_parked(bool io, size_t count) {
    halt.seed = round_seed++;
    halt.stop = kova_os_stop_new(here);
    halt.chan = kova_os_chan_new(0, here);
    for (size_t i = 1; i < count; i++) kova_os_chan_clone(halt.chan, false, here);
    struct kova_group *g = open_group(io);
    for (size_t i = 0; i < count; i++) spawn(g, halt_wait, NULL, i);
    spawn(g, halt_request, NULL, 0);
    CHECK(!end_group(g));
    for (size_t i = 0; i < count; i++) drop_end(halt.chan, false);
    drop_end(halt.chan, true);
    kova_os_stop_drop(halt.stop, here);
}

static void test_halt_parked(bool io) {
    halt_parked(io, STOPPED);
}

// Polled: a task requests stops in turn, each once it has written its record, and pollers
// follow close behind, each reading a record once its stop reads requested. No lock passes
// between them: the reason's release and acquire alone order the record, and many stops a
// round give a missing order many chances to show.
enum { POLLERS = 3, POLLS = 2000 };

static struct {
    void *stop[POLLS];
    struct rec rec[POLLS];
    uint64_t seed;
} polled;

static bool poll_request(struct job *j) {
    (void)j;
    for (size_t i = 0; i < POLLS; i++) {
        fill(&polled.rec[i], polled.seed + i);
        kova_os_stop_request(polled.stop[i], here);
    }
    return false;
}

static bool poll_follow(struct job *j) {
    (void)j;
    for (size_t i = 0; i < POLLS; i++) {
        while (!kova_os_stop_requested(polled.stop[i], here)) kova_spin();
        CHECK(whole(&polled.rec[i], polled.seed + i));
    }
    return false;
}

// Each poller holds a thread: only where tasks are threads.
static void test_halt_polled(bool io) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (io) return;
#endif
    polled.seed = round_seed;
    round_seed += POLLS;
    for (size_t i = 0; i < POLLS; i++) polled.stop[i] = kova_os_stop_new(here);
    struct kova_group *g = open_group(io);
    for (size_t i = 0; i < POLLERS; i++) spawn(g, poll_follow, NULL, i);
    spawn(g, poll_request, NULL, 0);
    CHECK(!end_group(g));
    for (size_t i = 0; i < POLLS; i++) kova_os_stop_drop(polled.stop[i], here);
}

// A task that fails cancels its group: the tasks parked in it read what it wrote first.
static bool halt_fail(struct job *j) {
    (void)j;
    fill(&halt.before, halt.seed);
    return true;
}

static bool halt_cancelled(struct job *j) {
    CHECK(receive_rec(halt.chan, halt.ring, stop_of(j)) == NULL);
    CHECK(kova_stop_reason(stop_of(j)) == KOVA_CANCELLED);
    CHECK(whole(&halt.before, halt.seed));
    return false;
}

static void test_cancel(bool io) {
    halt.seed = round_seed++;
    halt.chan = kova_os_chan_new(0, here);
    for (size_t i = 1; i < STOPPED; i++) kova_os_chan_clone(halt.chan, false, here);
    struct kova_group *g = open_group(io);
    for (size_t i = 0; i < STOPPED; i++) spawn(g, halt_cancelled, NULL, i);
    spawn(g, halt_fail, NULL, 0);
    CHECK(end_group(g));
    for (size_t i = 0; i < STOPPED; i++) drop_end(halt.chan, false);
    drop_end(halt.chan, true);
}

#ifndef KOVA_TEST_NO_PIPES // of a system without `pipe` and `poll`
// ── A wait for the OS that bytes, a stop and a time end at once ──────────────────────────────
enum { RACERS = 9, RACES = 25 };

static struct {
    void *stop; // A `std::Stop`.
    int pipe[RACERS][2];
    struct rec before;
    uint64_t seed;
} race;

static bool race_request(struct job *j) {
    (void)j;
    fill(&race.before, race.seed);
    kova_os_stop_request(race.stop, here);
    return false;
}

static bool race_write(struct job *j) {
    (void)j;
    for (size_t i = 0; i < RACERS; i++) {
        if (i % 3 != 1) CHECK(write(race.pipe[i][1], "x", 1) == 1);
    }
    return false;
}

// Of each three, one is ended by the bytes alone, one by the stop alone, so a wake lost shows
// as a hang, and one by the first of both and a time of about as long.
static bool race_wait(struct job *j) {
    const size_t kind = j->index % 3;
    void *until = kova_os_until(NULL, stop_of(j), race.stop, here);
    void *within = kova_os_deadline(NULL, until, race.seed * 7919 % 1500000, here);
    void *stop = kind == 0 ? stop_of(j) : kind == 1 ? until : within;
    const int fd = race.pipe[j->index][0];
    char byte;
    ssize_t n;
    int reason = 0;
    while ((n = read(fd, &byte, 1)) < 0 && (errno == EAGAIN || errno == EINTR) &&
           (reason = kova_net_wait(NULL, fd, POLLIN, stop, here)) == 0) {
    }
    CHECK(kind == 0 ? n == 1 : kind == 1 ? reason == KOVA_CANCELLED : n == 1 || reason != 0);
    if (reason == KOVA_CANCELLED) CHECK(whole(&race.before, race.seed));
    kova_os_stop_drop(within, here);
    kova_os_stop_drop(until, here);
    return false;
}

static void test_race(bool io) {
    for (int k = 0; k < RACES; k++) {
        race.seed = round_seed++;
        race.stop = kova_os_stop_new(here);
        for (size_t i = 0; i < RACERS; i++) {
            CHECK(pipe(race.pipe[i]) == 0 && fcntl(race.pipe[i][0], F_SETFL, O_NONBLOCK) == 0);
        }
        struct kova_group *g = open_group(io);
        for (size_t i = 0; i < RACERS; i++) spawn(g, race_wait, NULL, i);
        spawn(g, k % 2 == 0 ? race_request : race_write, NULL, 0);
        spawn(g, k % 2 == 0 ? race_write : race_request, NULL, 0);
        CHECK(!end_group(g));
        for (size_t i = 0; i < RACERS; i++) {
            close(race.pipe[i][0]);
            close(race.pipe[i][1]);
        }
        kova_os_stop_drop(race.stop, here);
    }
}
#endif

// ── Mutexes ──────────────────────────────────────────────────────────────────────────────────
enum { LOCKERS = 8, LOCKS = 3000 };

// Under the lock, `rec` is whole for `n`.
static struct {
    void *mutex;
    struct rec rec;
    uint64_t n, seed;
} guarded;

static bool mutex_add(struct job *j) {
    (void)j;
    for (int k = 0; k < LOCKS; k++) {
        kova_mutex_lock(guarded.mutex, here);
        CHECK(whole(&guarded.rec, guarded.seed + guarded.n));
        guarded.n++;
        fill(&guarded.rec, guarded.seed + guarded.n);
        kova_mutex_unlock(guarded.mutex);
    }
    return false;
}

static void test_mutex(bool io) {
    guarded.mutex = kova_os_mutex_new(here);
    guarded.seed = round_seed;
    round_seed += LOCKERS * LOCKS + 1;
    guarded.n = 0;
    fill(&guarded.rec, guarded.seed);
    struct kova_group *g = open_group(io);
    for (size_t i = 0; i < LOCKERS; i++) spawn(g, mutex_add, NULL, i);
    CHECK(!end_group(g));
    CHECK(guarded.n == LOCKERS * LOCKS);
    CHECK(whole(&guarded.rec, guarded.seed + guarded.n));
    kova_os_mutex_free(guarded.mutex, here);
}

// The first holder fails with the others at the lock. The next may be
// woken before cancellation reaches it, or afterwards. Half the tasks
// have deadlines that expire at the lock. All must enter and leave in turn.
static bool mutex_cancel(struct job *j) {
    unsigned *arrived = j->test;
    void *deadline = j->index % 2 ? kova_os_deadline(NULL, NULL, 100000, here) : NULL;
    __atomic_add_fetch(arrived, 1, __ATOMIC_RELAXED);
    kova_mutex_lock(guarded.mutex, here);
    const bool first = guarded.n++ == 0;
    if (first) {
        while (__atomic_load_n(arrived, __ATOMIC_RELAXED) != LOCKERS)
            CHECK(kova_os_sleep(NULL, NULL, 100000, here) == 0);
        CHECK(kova_os_sleep(NULL, NULL, 200000, here) == 0);
    } else if (deadline != NULL) {
        CHECK(kova_stop_reason(deadline) == KOVA_TIMED_OUT);
    } else {
        CHECK(kova_os_sleep(NULL, stop_of(j), UINT64_C(60000000000), here) == KOVA_CANCELLED);
    }
    kova_mutex_unlock(guarded.mutex);
    if (deadline != NULL) kova_os_stop_drop(deadline, here);
    return first;
}

static void test_mutex_cancel(bool io) {
    unsigned arrived = 0;
    guarded.mutex = kova_os_mutex_new(here);
    guarded.n = 0;
    struct kova_group *g = open_group(io);
    for (size_t i = 0; i < LOCKERS; i++) spawn(g, mutex_cancel, &arrived, i);
    CHECK(end_group(g));
    CHECK(guarded.n == LOCKERS);
    kova_os_mutex_free(guarded.mutex, here);
}

// Even tasks write, odd ones read.
static bool rwmutex_use(struct job *j) {
    for (int k = 0; k < LOCKS; k++) {
        if (j->index % 2 == 0) {
            kova_rwmutex_lock(guarded.mutex, here);
            CHECK(whole(&guarded.rec, guarded.seed + guarded.n));
            guarded.n++;
            fill(&guarded.rec, guarded.seed + guarded.n);
            kova_rwmutex_unlock(guarded.mutex);
        } else {
            struct kova_rw_hold h = {.state = guarded.mutex};
            kova_rwmutex_lock_shared(&h, here);
            CHECK(whole(&guarded.rec, guarded.seed + guarded.n));
            kova_rwmutex_unlock_shared(&h);
        }
    }
    return false;
}

static void test_rwmutex(bool io) {
    guarded.mutex = kova_os_rwmutex_new(here);
    guarded.seed = round_seed;
    round_seed += LOCKERS / 2 * LOCKS + 1;
    guarded.n = 0;
    fill(&guarded.rec, guarded.seed);
    struct kova_group *g = open_group(io);
    for (size_t i = 0; i < LOCKERS; i++) spawn(g, rwmutex_use, NULL, i);
    CHECK(!end_group(g));
    CHECK(guarded.n == LOCKERS / 2 * LOCKS);
    kova_os_rwmutex_free(guarded.mutex, here);
}

#ifdef KOVA_CPU_FIBERS
// One slot. The first task parks and its thread runs the second, which
// wakes the first under the scheduler lock and cannot leave its system
// wait until the first runs on a different thread. Main cannot help.
struct migration {
    struct kova_baton submitted, moved, finished;
    struct kova_word_lock source;
    struct kova_waiter *waiting;
    struct kova_thread_state *thread;
};

static bool migrate(struct job *j) {
    struct migration *m = j->test;
    kova_baton_take(&m->submitted);
    m->thread = kova_state_here();
    void *task = kova_task_now;
    const struct kova_fiber_guard *guard = kova_io_guard;
    kova_word_lock_take(&m->source);
    kova_park_notified(&m->source, &m->waiting, NULL, here);
    kova_word_lock_drop(&m->source);
    CHECK(kova_state_here() != m->thread);
    CHECK(task != NULL && task == kova_task_now);
    CHECK(guard != NULL && guard == kova_io_guard);
    sigset_t mask;
    CHECK(pthread_sigmask(SIG_SETMASK, NULL, &mask) == 0);
    CHECK(!sigismember(&mask, SIGSEGV));
    CHECK(kova_stack_left((uintptr_t)&task) > KOVA_STACK_SIZE / 2);
    stack_t alt;
    CHECK(sigaltstack(NULL, &alt) == 0 && !(alt.ss_flags & SS_DISABLE));
    kova_baton_give(&m->moved);
    return false;
}

static bool block_carrier(struct job *j) {
    struct migration *m = j->test;
    struct kova_cpu_slots *cpu = kova_cpu_slot;
    kova_word_lock_take(&m->source);
    CHECK(kova_state_here() == m->thread);
    kova_word_lock_take(&cpu->lock);
    kova_notify(m->waiting);
    kova_word_lock_drop(&cpu->lock);
    kova_word_lock_drop(&m->source);
    // As on the signal service thread, a new carrier inherits a blocked
    // fault signal unless it restores the program's mask before running.
    sigset_t all, prior;
    sigfillset(&all);
    CHECK(pthread_sigmask(SIG_SETMASK, &all, &prior) == 0);
    kova_cpu_pause();
    CHECK(pthread_sigmask(SIG_SETMASK, &prior, NULL) == 0);
    kova_baton_take(&m->moved);
    kova_cpu_resume(cpu);
    kova_baton_give(&m->finished);
    return false;
}

// A delayed stop can gain a deadline after the stack wait is chosen
// but before it subscribes. No request remains to wake this stack.
static void test_grace_before_subscription(void) {
    struct kova_stop base = {.until = UINT64_MAX};
    struct kova_stop delayed = {.after = &base, .grace = UINT64_C(2000000), .due = KOVA_CANCELLED};
    CHECK(kova_stop_until(&delayed) == UINT64_MAX);
    struct kova_waiter me = {.stack = kova_cpu_on, .note = KOVA_NOTE_IDLE};
    kova_stop_cancel(&base, KOVA_CANCELLED, NULL);
    struct kova_word_lock lock = KOVA_WORD_LOCK_INIT;
    struct kova_waiter *waiting = NULL;
    kova_word_lock_take(&lock);
    kova_park_source(&lock, &waiting, &me, &delayed, kova_cpu_park_source, here);
    kova_word_lock_drop(&lock);
    CHECK(waiting == NULL && delayed.waits == NULL && kova_stop_reason(&delayed) == KOVA_CANCELLED);
}

// The first deadline is far away. Once epoll has committed to that
// sleep, an earlier I/O timer must interrupt it even on one CPU.
struct poll_race {
    int fd;
    unsigned waits;
    bool busy, done;
};

static bool watch_peer(struct job *j) {
    struct poll_race *p = j->test;
    struct kova_stop stop = {.until = kova_sys_monotonic() + UINT64_C(5000000000), .due = KOVA_TIMED_OUT};
    errno = EDOM;
    CHECK(kova_io_park(p->fd, EPOLLIN, &p->waits, &stop, here));
    CHECK(errno == EDOM);
    CHECK(kova_sys_monotonic() < stop.until);
    char byte;
    CHECK(read(p->fd, &byte, 1) == (ssize_t)j->index);
    sigset_t mask;
    stack_t alt;
    CHECK(pthread_sigmask(SIG_SETMASK, NULL, &mask) == 0 && !sigismember(&mask, SIGSEGV));
    CHECK(sigaltstack(NULL, &alt) == 0 && !(alt.ss_flags & SS_DISABLE));
    __atomic_store_n(&p->done, true, __ATOMIC_RELEASE);
    return false;
}

// A short transfer can finish before the looker runs, every time. On
// one I/O place the returning writer must sample the socket itself.
static void test_returning_writer(void) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    struct kova_group *io = open_group(true);
    cpu->io_limit = 1;
    cpu->looking = true; // Hold the looker back before the first worker starts.
    int pair[2];
    CHECK(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, pair) == 0);
    struct poll_race p = {.fd = pair[0]};
    spawn(io, watch_peer, &p, 1);
    kova_io_after_accept(here);
    CHECK(p.waits == 1);
    const uint8_t byte = 42;
    struct kova_stream_transfer out = {.fd = pair[1], .events = POLLOUT, .buf.out = &byte, .count = 1};
    CHECK(kova_io_lend(kova_stream_run, &out, NULL));
    CHECK(out.n == 1 && p.done);
    CHECK(close(pair[1]) == 0);
    cpu->looking = false;
    CHECK(!end_group(io));
    kova_poll_close(p.fd, here);
    CHECK(close(p.fd) == 0);
}

static bool busy_compute(struct job *j) {
    struct poll_race *p = j->test;
    __atomic_store_n(&p->busy, true, __ATOMIC_RELEASE);
    while (!__atomic_load_n(&p->done, __ATOMIC_ACQUIRE)) { }
    return false;
}

static void test_poll(void) {
    struct kova_cpu_slots *cpu = kova_cpu_current();
    for (int i = 0; i < 8; i++) {
        int pair[2];
        CHECK(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, pair) == 0);
        struct poll_race p = {.fd = pair[0]};
        struct kova_group *g = open_group(false);
        struct kova_group *io = open_group(true);
        // In alternate rounds the socket itself has to make progress
        // while the sole compute slot runs a task that never yields.
        const bool socket_io = i % 2;
        if (socket_io) {
            kova_word_lock_take(&cpu->lock);
            cpu->io_limit = 2; // Main and the reader, even on one CPU.
            kova_word_lock_drop(&cpu->lock);
        }
        spawn(socket_io ? io : g, watch_peer, &p, 0);
        for (;;) {
            kova_word_lock_take(&cpu->lock);
            const bool asleep = kova_poll_sleep && kova_poll_sleep != UINT64_MAX && kova_poller.pending;
            kova_word_lock_drop(&cpu->lock);
            if (asleep) break;
            sched_yield();
        }
        spawn(g, busy_compute, &p, 0);
        while (!__atomic_load_n(&p.busy, __ATOMIC_ACQUIRE)) sched_yield();
        CHECK(kova_os_sleep(NULL, NULL, 1000000, here) == 0);
        CHECK(close(pair[1]) == 0);
        if (!socket_io) __atomic_store_n(&p.done, true, __ATOMIC_RELEASE);
        CHECK(!end_group(io));
        CHECK(!end_group(g));
        CHECK(p.waits == 0);
        kova_poll_close(p.fd, here);
        CHECK(close(p.fd) == 0);
    }
}

static void test_migration(void) {
    struct migration m = {0};
    struct kova_cpu_slots *cpu = kova_cpu_current();
    cpu->limit = 1; // Before the first worker starts.
    struct kova_group *g = open_group(false);
    spawn(g, migrate, &m, 0);
    spawn(g, block_carrier, &m, 0);
    kova_baton_give(&m.submitted);
    kova_baton_take(&m.finished);
    CHECK(!end_group(g));
    // Still one slot. Every receiver must park before the last task can
    // request the stop. The whole wake list is sent after the lock drops.
    halt_parked(false, 2048);
    test_poll();
    kova_word_lock_take(&cpu->lock);
    cpu->limit = kova_usable_cpus();
    kova_word_lock_drop(&cpu->lock);
}
#endif

// ── The run ──────────────────────────────────────────────────────────────────────────────────
static const struct {
    const char *name;
    void (*run)(bool io);
} tests[] = {
    {"channel", test_pass_buffered},
    {"unbuffered channel", test_pass_unbuffered},
    {"rally", test_rally},
    {"join", test_join},
    {"short groups", test_short},
    {"stop parked", test_halt_parked},
    {"stop polled", test_halt_polled},
    {"cancel", test_cancel},
#ifndef KOVA_TEST_NO_PIPES
    {"bytes, stop and time", test_race},
#endif
    {"mutex", test_mutex},
    {"mutex cancellation", test_mutex_cancel},
    {"rwmutex", test_rwmutex},
};

int main(int argc, char **argv) {
    kova_start();
#ifdef KOVA_CPU_FIBERS
    test_returning_writer();
    test_migration();
    test_grace_before_subscription();
#endif
    const double seconds = argc > 1 ? atof(argv[1]) : 2;
    const uint64_t start = kova_sys_monotonic();
    const uint64_t until = start + (uint64_t)(seconds * 1e9);
    unsigned long rounds = 0;
    do {
        for (size_t i = 0; i < sizeof tests / sizeof tests[0]; i++) {
            tests[i].run(true);
            tests[i].run(false);
        }
        rounds++;
    } while (kova_sys_monotonic() < until && failures == 0);
    const double took = (double)(kova_sys_monotonic() - start) / 1e9;
    if (failures != 0) {
        fprintf(stderr, "runtime stress: %u checks failed in %lu rounds, %.1f s\n", failures, rounds, took);
        return 1;
    }
    printf("runtime stress: %lu round%s of %zu patterns on io and cpu groups in %.1f s passed\n", rounds,
           rounds == 1 ? "" : "s", sizeof tests / sizeof tests[0], took);
    return 0;
}
