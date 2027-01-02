// The OS layer's conformance suite: a host program around the whole runtime, one translation unit
// as a program's, that checks what `os/sys.h` promises of each OS and what the thick interface
// gives `std`: waits on an address and the runtime's locks on them, the wakeup and process-exit
// events, threads, clocks, memory, entropy, a panic's last words, files, processes, the controlling
// terminal, the HTTP disconnect watcher, failure codes and signals; and the processor's fiber
// switch (`arch/`). Each check is of the contract, never of one OS's way to keep it, so the same
// suite runs on every OS and processor the runtime supports, built as the development and the
// release runtime are, with each I/O backend.
//
// What the tests need of a system beside the runtime, as threads the runtime didn't start and a process of
// their own, is POSIX's here. `KOVA_TEST_SYSTEM` names the file of a system that has another way (what a file must
// define: the section "The system"). A test of a subject such a system lacks is left out there, by name, and counted. So
// is one of a subject whose file here is `os/absent/`'s: `absent_test.c` has its answers.
#include "object.c"

#include <inttypes.h>
#include <limits.h>
#include <locale.h>
#include <math.h>
#include <stdio.h>
#ifdef KOVA_TEST_THREADS // the file of a system that has no pthreads: their names
#include KOVA_TEST_THREADS
#endif

static const char *const here = "the conformance suite";
// Counted by the suite's threads too, by relaxed atomics: a stronger order would be one between
// those threads that the code under test lacks, and hide its races from ThreadSanitizer.
static int checks, failures;

#define CHECK(ok) check((ok), #ok, __LINE__)
static void check(bool ok, const char *what, int line) {
    __atomic_fetch_add(&checks, 1, __ATOMIC_RELAXED);
    if (ok) return;
    __atomic_fetch_add(&failures, 1, __ATOMIC_RELAXED);
    fprintf(stderr, "conformance_test.c:%d: failed: %s\n", line, what);
}

// 64 bits: 5000 of them don't fit 32.
#define MS UINT64_C(1000000)

static kova_string text(const char *s) {
    return KOVA_STRING(s, strlen(s));
}

// An argument as the runtime's `std::os` entries take it from native code, by address: a
// string, a slice of bytes, a slice of strings.
#define REF(s) ((const kova_string[1]){s})
#define BYTES(p, n) (&(const struct kova_native_bytes){(const uint8_t *)(p), (n)})
#define STRINGS(p, n) (&(const struct kova_native_strings){(p), (n)})

static bool same(kova_string s, const char *t) {
    return s.len == strlen(t) && memcmp(s.ptr, t, s.len) == 0;
}

// Runs `run` with `arg` in a process of its own, whose standard error `got` is given, up to `size`, with a 0 after. It
// ends as a test's crash does, with no report, and within 10 s. Returns its exit code, or `CHILD_ABORTED` where a panic
// ended it.
enum { CHILD_ABORTED = 1000, CHILD_OTHER };
typedef void child_main(const char *arg);
static int in_child(child_main *run, const char *arg, char *got, size_t size);

// ── The system ──────────────────────────────────────────────────────────────────────────────
#ifdef KOVA_TEST_SYSTEM
#include KOVA_TEST_SYSTEM
#else
enum { TEST_SECONDS = 100 };

// Whether `fd` is readable within `ms` milliseconds.
static bool readable(int fd, int ms) {
    struct pollfd p = {fd, POLLIN, 0};
    int n;
    do n = poll(&p, 1, ms);
    while (n < 0 && errno == EINTR);
    return n == 1 && (p.revents & POLLIN) != 0;
}

static bool cloexec(int fd) {
    const int flags = fcntl(fd, F_GETFD);
    return flags >= 0 && (flags & FD_CLOEXEC) != 0;
}

static bool nonblocking(int fd) {
    const int flags = fcntl(fd, F_GETFL);
    return flags >= 0 && (flags & O_NONBLOCK) != 0;
}

static size_t read_whole(int fd, char *buf, size_t size) {
    size_t n = 0;
    for (ssize_t k; n < size - 1 && ((k = read(fd, buf + n, size - 1 - n)) > 0 || (k < 0 && errno == EINTR));)
        if (k > 0) n += (size_t)k;
    buf[n] = 0;
    return n;
}

static void pause_ms(unsigned ms) {
    struct timespec t = {ms / 1000, (long)(ms % 1000) * 1000000L};
    while (nanosleep(&t, &t) != 0 && errno == EINTR) {
    }
}

static int in_child(child_main *run, const char *arg, char *got, size_t size) {
    int ends[2], status = 0;
    CHECK(kova_sys_pipe(ends) == 0);
    fflush(stderr);
    const pid_t pid = fork();
    if (pid == 0) {
        alarm(10); // Ends one that sleeps for good, by another signal than a panic's.
        dup2(ends[1], 2);
        (void)kova_sys_start_os(true);
        run(arg);
        _exit(99);
    }
    close(ends[1]);
    read_whole(ends[0], got, size);
    close(ends[0]);
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid);
    if (WIFSIGNALED(status)) return WTERMSIG(status) == SIGABRT ? CHILD_ABORTED : CHILD_OTHER;
    return WEXITSTATUS(status);
}

#define WAKEUP_GONE "panic: a file descriptor that the runtime waits on is gone"

// What the process has open.
static int descriptors(void) {
    int n = 0;
    for (int fd = 0; fd < 1024; fd++) n += fcntl(fd, F_GETFD) >= 0;
    return n;
}

static bool descriptor_open(int fd) {
    return fcntl(fd, F_GETFD) >= 0;
}

static void descriptor_close(int fd) {
    close(fd);
}

// What the test of files asks: a new file's mode, links, and whether the user may do anything.
static uint32_t file_mode(void) {
    const mode_t mask = umask(022);
    umask(mask);
    return 0666 & ~(uint32_t)mask;
}

static bool superuser(void) {
    return geteuid() == 0;
}

#define LINKS_TOO_MANY (int32_t)kova_os_failure(ELOOP)
static int link_to(const char *target, const char *path) {
    return symlink(target, path);
}

static bool links_made(kova_string path) {
    (void)path;
    return true;
}

// A wakeup's own: not a child's too, nor one a caller could wait in for good, nor a standard stream's.
static bool wakeup_kept(int fd) {
    return fd > 2 && cloexec(fd) && nonblocking(fd);
}

static bool wakeup_empty(int fd) {
    return !readable(fd, 0);
}

// Something a wait can wait for, which is ready while `source_set` says.
struct source {
    int ends[2];
};

static struct kova_sys_ready source_open(struct source *s) {
    CHECK(pipe(s->ends) == 0);
    return (struct kova_sys_ready){s->ends[0], POLLIN};
}

static void source_set(struct source *s, bool ready) {
    char byte = 'x';
    CHECK(ready ? write(s->ends[1], &byte, 1) == 1 : read(s->ends[0], &byte, 1) == 1);
}

static bool source_ready(struct source *s) {
    return readable(s->ends[0], 0);
}

static void source_close(struct source *s) {
    close(s->ends[0]);
    close(s->ends[1]);
}

// The CPUs the system has, whichever this process may use; 0 where it won't say.
static size_t system_cpus(void) {
    const long n = sysconf(_SC_NPROCESSORS_CONF);
    return n > 0 ? (size_t)n : 0;
}

// An address in the room set aside for a fault's handler on this thread, which goes with the thread.
static void *fault_room(void) {
    stack_t s;
    CHECK(sigaltstack(NULL, &s) == 0 && (s.ss_flags & SS_DISABLE) == 0);
    CHECK(kova_sys_readable((uintptr_t)s.ss_sp));
    return s.ss_sp;
}

// Standard error is `fd`, or closed for -1, until `stderr_back(saved)`; no check may report between.
static int stderr_to(int fd) {
    fflush(stderr);
    const int saved = fcntl(2, F_DUPFD_CLOEXEC, 3);
    if (fd >= 0) dup2(fd, 2);
    else close(2);
    return saved;
}

static void stderr_back(int saved) {
    dup2(saved, 2);
    close(saved);
}

// A pipe, whose writer can't wait in a write, as a host's may be.
static void pipe_new(int ends[2]) {
    CHECK(kova_sys_pipe(ends) == 0 && fcntl(ends[1], F_SETFL, O_NONBLOCK) == 0);
}

// What it has, once it has some; 0 at its end.
static size_t pipe_read(int fd, void *buf, size_t size) {
    ssize_t n;
    do n = read(fd, buf, size);
    while (n < 0 && errno == EINTR);
    return n > 0 ? (size_t)n : 0;
}

static void pipe_close(int fd) {
    close(fd);
}

// What the file `path` holds, up to `size`, with a 0 after; false where there is none.
static bool file_holds(const char *path, char *buf, size_t size) {
    const int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    read_whole(fd, buf, size);
    close(fd);
    return true;
}

// A new directory.
static void folder_new(char *path, size_t size) {
#ifdef KOVA_TEST_ANDROID
    snprintf(path, size, "./kova-conformance-XXXXXX");
#else
    snprintf(path, size, "/tmp/kova-conformance-XXXXXX");
#endif
    CHECK(mkdtemp(path) != NULL);
}

static void folder_drop(const char *path) {
    CHECK(rmdir(path) == 0);
}

// The errors of the system's own, by the code each is to give.
static const struct {
    kova_sys_error error;
    uint8_t code;
} system_failures[] = {
    {ENOSPC, 1}, {EDQUOT, 1}, {EFBIG, 1}, {EBADF, 2}, {EIO, 3}, {EINVAL, 4}, {ENOENT, 5}, {EACCES, 6},
    {EPERM, 6}, {EEXIST, 7}, {EISDIR, 8}, {ENOTDIR, 9}, {ENOTEMPTY, 16},
};
#endif

// ── Wait on an address ──────────────────────────────────────────────────────────────────────
struct address_waiter {
    uint32_t word;
    uint32_t woke;
};

static void *address_wait_main(void *p) {
    struct address_waiter *a = p;
    while (__atomic_load_n(&a->word, __ATOMIC_ACQUIRE) == 0) kova_sys_address_wait(&a->word, 0);
    __atomic_store_n(&a->woke, 1, __ATOMIC_RELEASE);
    return NULL;
}

static void test_address(void) {
    uint32_t word = 1;
    // A word that doesn't read `expected` ends the wait at once.
    kova_sys_address_wait(&word, 0);
    kova_sys_address_wait_until(&word, 0, UINT64_MAX);
    // A deadline ends it; a wake may come early with nothing changed, so wait again.
    const uint64_t start = kova_sys_monotonic(), until = start + 20 * MS;
    while (kova_sys_monotonic() < until) kova_sys_address_wait_until(&word, 1, until);
    CHECK(kova_sys_monotonic() - start < 5000 * MS);
    // A wake with no one asleep wakes no one.
    kova_sys_address_wake(&word, INT_MAX);
    struct address_waiter a = {0, 0};
    pthread_t id;
    CHECK(pthread_create(&id, NULL, address_wait_main, &a) == 0);
    pause_ms(10);
    __atomic_store_n(&a.word, 1, __ATOMIC_RELEASE);
    kova_sys_address_wake(&a.word, 1);
    CHECK(pthread_join(id, NULL) == 0);
    CHECK(a.woke == 1);
}

// ── The runtime's locks (`core/futex.h`), which stand on it ─────────────────────────────────
enum { LOCKERS = 8, LOCKINGS = 20000, PASSES = 5000 };

static struct {
    struct kova_word_lock lock;
    // Plain memory, changed under the lock alone: a lock that lets two in loses a count, and one
    // that orders nothing is a race to ThreadSanitizer.
    uint64_t count, twice;
    uint32_t done;
} locked;

static void *lock_main(void *unused) {
    (void)unused;
    for (int i = 0; i < LOCKINGS; i++) {
        kova_word_lock_take(&locked.lock);
        const uint64_t n = locked.count;
        if (locked.twice != 2 * n) CHECK(!"the lock's data is whole");
        // Held across a yield at times, so that others sleep.
        if (i % 64 == 0) kova_sys_yield();
        locked.count = n + 1;
        locked.twice = 2 * (n + 1);
        kova_word_lock_drop(&locked.lock);
    }
    __atomic_fetch_add(&locked.done, 1, __ATOMIC_RELEASE);
    return NULL;
}

// Threads that contend, most of them asleep, while wakes come with nothing changed.
static void test_word_lock(void) {
    pthread_t id[LOCKERS];
    for (int i = 0; i < LOCKERS; i++) CHECK(pthread_create(&id[i], NULL, lock_main, NULL) == 0);
    while (__atomic_load_n(&locked.done, __ATOMIC_ACQUIRE) < LOCKERS) {
        kova_sys_address_wake(&locked.lock.state, INT_MAX);
        kova_sys_yield();
    }
    for (int i = 0; i < LOCKERS; i++) CHECK(pthread_join(id[i], NULL) == 0);
    CHECK(locked.count == (uint64_t)LOCKERS * LOCKINGS);
    CHECK(locked.lock.state == 0);
}

static void *lock_once_main(void *unused) {
    (void)unused;
    kova_word_lock_take(&locked.lock);
    locked.count++;
    kova_word_lock_drop(&locked.lock);
    return NULL;
}

// Threads asleep on a lock that one unlock frees and nobody else asks for: each has to wake the
// next, as no other wake comes to make up for one that is lost.
static void test_word_lock_sleepers(void) {
    for (int round = 0; round < 5; round++) {
        pthread_t id[LOCKERS];
        locked.count = 0;
        kova_word_lock_take(&locked.lock);
        for (int i = 0; i < LOCKERS; i++) CHECK(pthread_create(&id[i], NULL, lock_once_main, NULL) == 0);
        pause_ms(20);
        kova_word_lock_drop(&locked.lock);
        for (int i = 0; i < LOCKERS; i++) CHECK(pthread_join(id[i], NULL) == 0);
        CHECK(locked.count == LOCKERS);
        CHECK(locked.lock.state == 0);
    }
}

static struct {
    struct kova_baton there, back;
    uint64_t ball;
    bool over;
    struct kova_baton *given;
} batons;

static void *baton_main(void *unused) {
    (void)unused;
    for (uint64_t k = 0; k < PASSES; k++) {
        kova_baton_take(&batons.there);
        CHECK(batons.ball == 2 * k + 1);
        batons.ball++;
        kova_baton_give(&batons.back);
    }
    // The taker frees each baton at once, while its giver may still be in the give.
    for (int k = 0; k < PASSES; k++) {
        kova_baton_take(&batons.there);
        kova_baton_give(batons.given);
    }
    return NULL;
}

static void *baton_wake_main(void *unused) {
    (void)unused;
    while (!__atomic_load_n(&batons.over, __ATOMIC_RELAXED)) {
        kova_sys_address_wake(&batons.there.state, INT_MAX);
        kova_sys_address_wake(&batons.back.state, INT_MAX);
        kova_sys_yield();
    }
    return NULL;
}

static void test_baton(void) {
    // A give before the take is kept, and two count once. Neither call changes `errno`.
    struct kova_baton b = {0};
    errno = ERANGE;
    kova_baton_give(&b);
    kova_baton_give(&b);
    kova_baton_take(&b);
    CHECK(errno == ERANGE);
    CHECK(b.state == 0);
    // Passed back and forth with what it orders, while wakes come with nothing given.
    pthread_t id, waker;
    CHECK(pthread_create(&id, NULL, baton_main, NULL) == 0);
    CHECK(pthread_create(&waker, NULL, baton_wake_main, NULL) == 0);
    for (uint64_t k = 0; k < PASSES; k++) {
        batons.ball = 2 * k + 1;
        kova_baton_give(&batons.there);
        kova_baton_take(&batons.back);
        CHECK(batons.ball == 2 * k + 2);
    }
    CHECK(errno == ERANGE);
    for (int k = 0; k < PASSES; k++) {
        struct kova_baton *own = calloc(1, sizeof *own);
        batons.given = own;
        kova_baton_give(&batons.there);
        kova_baton_take(own);
        free(own);
    }
    __atomic_store_n(&batons.over, true, __ATOMIC_RELAXED);
    CHECK(pthread_join(id, NULL) == 0);
    CHECK(pthread_join(waker, NULL) == 0);
}

// A wait under a lock with a deadline: the lock is free meanwhile and held after it, and wakes
// that change nothing don't end it before its time.
static void *park_wake_main(void *head) {
    for (int k = 0; k < 10; k++) {
        pause_ms(1);
        kova_word_lock_take(&locked.lock);
        kova_notify_subscribed(*(struct kova_subscription **)head, NULL);
        kova_word_lock_drop(&locked.lock);
    }
    return NULL;
}

static void test_park_deadline(void) {
    struct kova_subscription *head = NULL;
    const uint64_t start = kova_sys_monotonic();
    const struct kova_stop stop = {.until = start + 30 * MS, .due = KOVA_CANCELLED};
    pthread_t id;
    CHECK(pthread_create(&id, NULL, park_wake_main, &head) == 0);
    kova_word_lock_take(&locked.lock);
    while (kova_stop_reason(&stop) == 0) {
        kova_park_subscribed(&locked.lock, &head, NULL, &stop, here);
        CHECK(__atomic_load_n(&locked.lock.state, __ATOMIC_RELAXED) != 0);
        CHECK(head == NULL);
    }
    kova_word_lock_drop(&locked.lock);
    const uint64_t took = kova_sys_monotonic() - start;
    CHECK(took >= 30 * MS && took < 5000 * MS);
    CHECK(pthread_join(id, NULL) == 0);
}

// Jobs on the idle threads, more at once than are kept, each seeing what was written before it, and
// each waiting once on a wakeup.
enum { JOBS = KOVA_THREADS_IDLE + 16, BATCHES = 20 };

static struct {
    struct kova_baton all;
    uint32_t left;
    uint64_t in[JOBS], out[JOBS];
} jobs;

static void job_main(void *in) {
    const size_t i = (size_t)((uint64_t *)in - jobs.in);
    // A wait that a stop could end, which makes the thread's wakeup.
    const struct kova_stop stop = {.until = UINT64_MAX, .due = KOVA_TIMED_OUT};
    CHECK(kova_os_sleep(NULL, (void *)&stop, 1, here) == 0);
    jobs.out[i] = jobs.in[i] + 1;
    if (__atomic_sub_fetch(&jobs.left, 1, __ATOMIC_ACQ_REL) == 0) kova_baton_give(&jobs.all);
}

static void test_idle_threads(void) {
    const int before = descriptors();
    for (uint64_t n = 0; n < BATCHES; n++) {
        __atomic_store_n(&jobs.left, JOBS, __ATOMIC_RELAXED);
        for (size_t i = 0; i < JOBS; i++) {
            jobs.in[i] = n * JOBS + i;
            kova_thread_go(job_main, &jobs.in[i], here);
        }
        kova_baton_take(&jobs.all);
        for (size_t i = 0; i < JOBS; i++) CHECK(jobs.out[i] == n * JOBS + i + 1);
    }
    kova_word_lock_take(&kova_threads.lock);
    CHECK(kova_threads.idle_count <= KOVA_THREADS_IDLE);
    kova_word_lock_drop(&kova_threads.lock);
    // A thread gives its job's wakeup back, idle or ended, though maybe after the job is seen done.
    for (int ms = 0; ms < 5000 && descriptors() != before; ms++) pause_ms(1);
    CHECK(descriptors() == before);
}

// A job taken back from an idle thread never runs, and the thread gets the next one: no job is
// lost or run twice, and none makes a thread while one only has to wake.
enum { BACKS = 20000 };

static uint32_t backs_ran;

static void back_job(void *in) {
    ++*(uint32_t *)in;
    __atomic_add_fetch(&backs_ran, 1, __ATOMIC_RELEASE);
}

static void test_take_back(void) {
    static uint32_t runs[BACKS];
    uint32_t back = 0, made = 0;
    for (size_t i = 0; i < BACKS; i++) {
        struct kova_thread *t = kova_thread_go(back_job, &runs[i], here);
        if (t == NULL) made++;
        // Some at once, some as the thread wakes, some once it has run the job. Only one that hasn't
        // ended may be asked for, and an idle thread can't have another before the next `go`.
        for (size_t k = 0; k < i % 64; k++) kova_spin();
        if (t != NULL && kova_thread_take_back(t)) {
            back++;
            CHECK(runs[i] == 0);
            runs[i] = 1;
        }
        // Each job ends before the next starts, so one thread is enough, but for one still on its
        // way back to the list.
        while (__atomic_load_n(&backs_ran, __ATOMIC_ACQUIRE) + back != i + 1) kova_sys_yield();
    }
    for (size_t i = 0; i < BACKS; i++) CHECK(runs[i] == 1);
    CHECK(back + backs_ran == BACKS);
    CHECK(made < BACKS / 2);
    kova_word_lock_take(&kova_threads.lock);
    CHECK(kova_threads.idle_count <= KOVA_THREADS_IDLE);
    kova_word_lock_drop(&kova_threads.lock);
}

// Stand in for an idle worker that has not woken yet, so cancellation falls exactly between
// the claim and entry. The task still has its own identity during argument cleanup.
static unsigned discarded;

static void claimed_discard(struct kova_task *t) {
    CHECK(kova_task_now == t);
    discarded++;
}

static void claimed_run(struct kova_task *t) {
    (void)t;
    CHECK(false);
}

static void test_claim_cancel(void) {
    struct kova_thread worker = {0};
    struct kova_group g;
    kova_group_open(&g, NULL, NULL, NULL, false);
    struct kova_task task = {.group = &g, .run = claimed_run, .discard = claimed_discard, .kept = true};
    g.unfinished = 1;
    g.given = &task;
    g.given_to = &worker;
    kova_baton_give(&worker.wake);
    kova_threads.idle_count = KOVA_THREADS_IDLE;
    CHECK(!kova_thread_take_back(&worker));
    kova_threads.idle_count = 0;
    if (!kova_cpu_has_room()) return;
    struct kova_cpu_slots cpu = {.limit = 1, .running = 1};
    kova_word_lock_take(&g.lock);
    CHECK(kova_cpu_take_back(&cpu, &g) == &task);
    kova_word_lock_drop(&g.lock);
    CHECK(kova_threads.idle == &worker && kova_threads.idle_count == 1);
    kova_threads.idle = NULL;
    kova_threads.idle_count = 0;
    kova_group_cancel(&g);
    kova_task_run(&task);
    CHECK(discarded == 1 && g.unfinished == 0 && kova_task_now == NULL);
    CHECK(kova_cpu_pause() == &cpu && cpu.running == 0);
}

// Threads that ask for the CPU count first, at once.
static uint32_t count_go;

static void *count_main(void *out) {
    while (__atomic_load_n(&count_go, __ATOMIC_RELAXED) == 0) kova_sys_yield();
    *(size_t *)out = kova_usable_cpus();
    return NULL;
}

static void test_cpu_count(void) {
    for (int round = 0; round < 50; round++) {
        __atomic_store_n(&kova_cpu_count, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&count_go, 0, __ATOMIC_RELAXED);
        pthread_t id[LOCKERS];
        size_t got[LOCKERS] = {0};
        for (int i = 0; i < LOCKERS; i++) CHECK(pthread_create(&id[i], NULL, count_main, &got[i]) == 0);
        __atomic_store_n(&count_go, 1, __ATOMIC_RELAXED);
        for (int i = 0; i < LOCKERS; i++) CHECK(pthread_join(id[i], NULL) == 0);
        for (int i = 0; i < LOCKERS; i++) CHECK(got[i] > 0 && got[i] == kova_usable_cpus());
    }
}

// ── A simulated world's turns, which take no lock ───────────────────────────────────────────
enum { TURN_TASKS = 6, TURN_STEPS = 400, TURN_ROUNDS = 20 };

struct turn_task {
    struct kova_task t;
    struct kova_world *w;
    size_t index;
};

// Plain memory that only the task whose turn it is touches.
static struct {
    size_t n;
    uint8_t order[TURN_TASKS * TURN_STEPS];
} turned, turned_first;

static void turn_run(struct kova_task *t) {
    struct turn_task *me = (struct turn_task *)t;
    for (int i = 0; i < TURN_STEPS; i++) {
        turned.order[turned.n++] = (uint8_t)me->index;
        if (i % 50 == 49) kova_sim_sleep(me->w, me->w->clock + 1 + me->index, NULL, here);
        else kova_sim_here(me->w, here);
    }
}

static void turn_start(void *self, void *job) {
    kova_os_sim_start(self, job, here);
}

// One seed gives one order, and what a task did in its turn the next sees. The turns end as the
// block does, while the last task's thread may still be giving up its own.
static void test_turns(void) {
    for (int round = 0; round < TURN_ROUNDS; round++) {
        struct kova_world *w = kova_os_sim_new(7, here);
        struct kova_group g;
        kova_group_open(&g, w, turn_start, w, true);
        turned.n = 0;
        for (size_t i = 0; i < TURN_TASKS; i++) {
            struct turn_task *t = kova_alloc(sizeof *t, here);
            kova_spawn(&g, &t->t, turn_run, NULL, NULL, false, here);
            t->w = w;
            t->index = i;
        }
        kova_group_end(&g);
        kova_os_sim_drop(w, here);
        CHECK(turned.n == TURN_TASKS * TURN_STEPS);
        if (round == 0) turned_first = turned;
        CHECK(memcmp(turned.order, turned_first.order, turned.n) == 0);
    }
}

// ── A thread's wakeup, and the wait beside it ───────────────────────────────────────────────
static void *wakeup_post_main(void *w) {
    pause_ms(10);
    kova_sys_wakeup_post(w);
    return NULL;
}

// Whether a wait beside `on` ends well before a time 5 s off.
static bool wait_ends(const struct kova_sys_wakeup *w, const struct kova_sys_ready *on, size_t n) {
    const uint64_t start = kova_sys_monotonic();
    kova_sys_wait(w, on, n, start + 5000 * MS);
    return kova_sys_monotonic() - start < 4000 * MS;
}

// Whether nothing but its time ends such a wait: 20 ms, not a moment less.
static bool wait_lasts(const struct kova_sys_wakeup *w, const struct kova_sys_ready *on, size_t n) {
    const uint64_t until = kova_sys_monotonic() + 20 * MS;
    kova_sys_wait(w, on, n, until);
    return kova_sys_monotonic() >= until;
}

static void test_wakeup(void) {
    errno = ERANGE;
    struct kova_sys_wakeup w = {0};
    kova_sys_wakeup_close(&w); // None: nothing to give back.
    CHECK(kova_sys_wakeup_open(&w) == 0);
    const struct kova_sys_wakeup made = w;
    CHECK(kova_sys_wakeup_open(&w) == 0);
    CHECK(memcmp(&made, &w, sizeof w) == 0);
    const int fd = w.os[0];
    CHECK(wakeup_kept(fd));
    CHECK(wait_lasts(&w, NULL, 0));
    // A post before the wait is kept until one takes it; two before it end one wait.
    kova_sys_wakeup_post(&w);
    kova_sys_wakeup_post(&w);
    CHECK(wait_ends(&w, NULL, 0));
    CHECK(wait_lasts(&w, NULL, 0));
    // A post from another thread ends a wait already asleep, one with no time too.
    pthread_t id;
    CHECK(pthread_create(&id, NULL, wakeup_post_main, &w) == 0);
    CHECK(wait_ends(&w, NULL, 0));
    CHECK(pthread_join(id, NULL) == 0);
    CHECK(pthread_create(&id, NULL, wakeup_post_main, &w) == 0);
    kova_sys_wait(&w, NULL, 0, UINT64_MAX);
    CHECK(pthread_join(id, NULL) == 0);
    CHECK(wait_lasts(&w, NULL, 0));
    kova_sys_wakeup_close(&w);
    CHECK(errno == ERANGE);
    CHECK(w.os[0] == 0 && w.os[1] == 0);
    CHECK(!descriptor_open(fd));
}

#ifndef KOVA_TEST_SYSTEM
static void test_wakeup_descriptors(void) {
    struct kova_sys_wakeup w = {0};
    // One made while a standard stream is closed doesn't take its number.
    const int in = fcntl(0, F_DUPFD_CLOEXEC, 3);
    close(0);
    CHECK(kova_sys_wakeup_open(&w) == 0);
    CHECK(w.os[0] > 2);
    CHECK(fcntl(0, F_GETFD) < 0);
    if (in >= 0) {
        dup2(in, 0);
        close(in);
    }
    // A child forked meanwhile makes and uses one of its own.
    const pid_t pid = fork();
    if (pid == 0) {
        struct kova_sys_wakeup own = {0};
        if (kova_sys_wakeup_open(&own) != 0) _exit(1);
        kova_sys_wakeup_post(&own);
        _exit(wait_ends(&own, NULL, 0) && wait_lasts(&own, NULL, 0) ? 0 : 2);
    }
    int status = 0;
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(wait_lasts(&w, NULL, 0));
    kova_sys_wakeup_close(&w);
}
#endif

// C that closes every descriptor it doesn't know closes a wakeup's too. The next post or wait panics:
// a post lost would leave its sleeper asleep, and `poll` returns at once for a closed descriptor.
static void wakeup_gone_main(const char *how) {
    struct kova_sys_wakeup w = {0};
    if (kova_sys_wakeup_open(&w) != 0) return;
    descriptor_close(w.os[0]);
    if (how[0] == 'p') kova_sys_wakeup_post(&w);
    else if (how[0] == 'w') kova_sys_wait(&w, NULL, 0, UINT64_MAX);
#ifndef KOVA_TEST_SYSTEM
    else kova_sys_wakeup_take(&w);
#endif
}

static void test_wakeup_gone(void) {
    static const char *const hows[] = {
        "post", "wait",
#ifndef KOVA_TEST_SYSTEM
        "take",
#endif
    };
    for (size_t i = 0; i < sizeof hows / sizeof *hows; i++) {
        char got[4096];
        CHECK(in_child(wakeup_gone_main, hows[i], got, sizeof got) == CHILD_ABORTED);
        CHECK(strncmp(got, WAKEUP_GONE, strlen(WAKEUP_GONE)) == 0);
    }
}

// What a wait waits for beside the wakeup: each of as many as it takes ends it, whatever its place,
// and stays ready; the wait takes a post only of those that ended it.
static void test_wait_ready(void) {
    struct kova_sys_wakeup w = {0};
    CHECK(kova_sys_wakeup_open(&w) == 0);
    struct source sources[KOVA_SYS_READY_MAX];
    struct kova_sys_ready on[KOVA_SYS_READY_MAX];
    for (size_t i = 0; i < KOVA_SYS_READY_MAX; i++) on[i] = source_open(&sources[i]);
    errno = ERANGE;
    CHECK(wait_lasts(&w, on, KOVA_SYS_READY_MAX));
    for (size_t i = 0; i < KOVA_SYS_READY_MAX; i++) {
        source_set(&sources[i], true);
        CHECK(wait_ends(&w, on, KOVA_SYS_READY_MAX));
        CHECK(wait_ends(&w, on, KOVA_SYS_READY_MAX));
        CHECK(wait_lasts(&w, on, i)); // Those before it alone.
        source_set(&sources[i], false);
    }
    // Both at once: the post is taken, the other left as it was.
    source_set(&sources[0], true);
    kova_sys_wakeup_post(&w);
    CHECK(wait_ends(&w, on, 1));
    CHECK(wait_lasts(&w, NULL, 0));
    CHECK(source_ready(&sources[0]));
    // A post ends a wait none of the others does.
    kova_sys_wakeup_post(&w);
    CHECK(wait_ends(&w, on + 1, KOVA_SYS_READY_MAX - 1));
    CHECK(errno == ERANGE);
#ifndef KOVA_TEST_SYSTEM
    // The end of what is waited for counts too.
    close(sources[1].ends[1]);
    CHECK(wait_ends(&w, on + 1, 1));
    CHECK(errno == ERANGE);
    sources[1].ends[1] = -1;
#endif
    for (size_t i = 0; i < KOVA_SYS_READY_MAX; i++) source_close(&sources[i]);
    kova_sys_wakeup_close(&w);
}

// A wait's time: never early, whatever part of a millisecond is left; one that has passed only
// looks. A sleep is made of such waits, with a stop or without, and `errno` stays the program's.
static void test_wait_until(void) {
    struct kova_sys_wakeup w = {0};
    CHECK(kova_sys_wakeup_open(&w) == 0);
    errno = ERANGE;
    for (unsigned part = 1; part <= 2 * MS; part += 99991) {
        uint64_t until = kova_sys_monotonic() + part;
        kova_sys_wait(&w, NULL, 0, until);
        CHECK(kova_sys_monotonic() >= until);
        until = kova_sys_monotonic() + part;
        // The address wait under it may end early for no reason.
        while (kova_sys_monotonic() < until) kova_sys_wait(NULL, NULL, 0, until);
    }
    uint64_t start = kova_sys_monotonic();
    for (int i = 0; i < 100; i++) {
        kova_sys_wait(&w, NULL, 0, 0);
        kova_sys_wait(&w, NULL, 0, start);
        kova_sys_wait(NULL, NULL, 0, start);
    }
    CHECK(kova_sys_monotonic() - start < 1000 * MS);
    // One past what `poll` counts in, 2^32 ms and one more: the post ends it, not a time cut short.
    pthread_t id;
    start = kova_sys_monotonic();
    CHECK(pthread_create(&id, NULL, wakeup_post_main, &w) == 0);
    kova_sys_wait(&w, NULL, 0, start + (((uint64_t)1 << 32) + 1) * MS);
    CHECK(kova_sys_monotonic() - start >= 10 * MS);
    CHECK(pthread_join(id, NULL) == 0);
    // A passed time still finds what is ready: here, the post.
    kova_sys_wakeup_post(&w);
    kova_sys_wait(&w, NULL, 0, 0);
    CHECK(wait_lasts(&w, NULL, 0));
    kova_sys_wakeup_close(&w);

    struct kova_stop stop = {.until = UINT64_MAX, .due = KOVA_TIMED_OUT};
    errno = ERANGE;
    start = kova_sys_monotonic();
    CHECK(kova_os_sleep(NULL, &stop, 20 * MS, here) == 0);
    CHECK(kova_sys_monotonic() - start >= 20 * MS);
    stop.until = kova_sys_monotonic() + 20 * MS;
    CHECK(kova_os_sleep(NULL, &stop, 5000 * MS, here) == KOVA_TIMED_OUT);
    CHECK(kova_sys_monotonic() >= stop.until && kova_sys_monotonic() - stop.until < 4000 * MS);
    CHECK(errno == ERANGE);
    kova_waiter_close();
}

#ifndef KOVA_TEST_SYSTEM
static void on_alarm(int sig) {
    (void)sig;
}

static void test_sleep_signals(void) {
    struct sigaction act = {.sa_handler = on_alarm}, before;
    CHECK(sigaction(SIGUSR2, &act, &before) == 0);
    const pid_t parent = getpid(), pid = fork();
    if (pid == 0) {
        for (int i = 0; i < 20; i++) {
            pause_ms(2);
            kill(parent, SIGUSR2);
        }
        _exit(0);
    }
    CHECK(pid > 0);
    const uint64_t start = kova_sys_monotonic();
    CHECK(kova_os_sleep(NULL, NULL, 60 * MS, here) == 0);
    CHECK(kova_sys_monotonic() - start >= 60 * MS);
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {
    }
    CHECK(sigaction(SIGUSR2, &before, NULL) == 0);
}

// A sleep needs no descriptor where nothing but its time can end it.
static void test_sleep_no_descriptors(void) {
    struct kova_sys_wakeup w = {0};
    errno = ERANGE;
    struct rlimit files, none;
    CHECK(getrlimit(RLIMIT_NOFILE, &files) == 0);
    none = files;
    none.rlim_cur = 0;
    CHECK(setrlimit(RLIMIT_NOFILE, &none) == 0);
    const uint64_t start = kova_sys_monotonic();
    CHECK(kova_os_sleep(NULL, NULL, 20 * MS, here) == 0);
    CHECK(kova_sys_monotonic() - start >= 20 * MS && kova_sys_monotonic() - start < 5000 * MS);
    CHECK(errno == ERANGE);
    CHECK(kova_sys_wakeup_open(&w) != 0 && w.os[0] == 0);
    CHECK(errno == ERANGE);
    CHECK(setrlimit(RLIMIT_NOFILE, &files) == 0);
}
#endif

#ifdef KOVA_TRACE
// Close can wait for another publisher, or even for this thread's own pending post.
// Catch the lock even when this run happens to have no posts to drain.
static void close_locked_main(const char *arg) {
    (void)arg;
    struct kova_word_lock lock = KOVA_WORD_LOCK_INIT;
    struct kova_sys_wakeup w = {0};
    CHECK(kova_sys_wakeup_open(&w) == 0);
    kova_word_lock_take(&lock);
    kova_sys_wakeup_close(&w);
    kova_word_lock_drop(&lock);
}
#endif

static void *close_while_queued(void *arg) {
    struct kova_sys_wakeup *w = arg;
    kova_sys_wakeup_close(w);
    CHECK(kova_sys_wakeup_open(w) == 0);
    return NULL;
}

// Force retirement and close between deciding to post and sending it. With no
// intervening opens, the next wakeup can get the same handle (and storage).
static void test_post_close(void) {
#ifdef KOVA_TRACE
    char got[4096];
    CHECK(in_child(close_locked_main, "close", got, sizeof got) == CHILD_ABORTED);
    CHECK(strstr(got, "a task parked before unlock") != NULL);
#endif
    for (int i = 0; i < 64; i++) {
        struct kova_word_lock lock = KOVA_WORD_LOCK_INIT;
        struct kova_waiter w = {0};
        CHECK(kova_sys_wakeup_open(&w.wakeup) == 0);
        kova_word_lock_take(&lock);
        // The thread can reuse its wakeup across waits before any post goes out.
        for (int j = 0; j <= i % 8; j++) {
            struct kova_stop stop = {.until = UINT64_MAX};
            CHECK(kova_wait_begin(&w, &stop) == 0);
            kova_stop_cancel(&stop, KOVA_CANCELLED, NULL);
            kova_wait_end(&w);
        }
        CHECK(wakeup_empty(w.wakeup.os[0]));
        pthread_t closer;
        CHECK(pthread_create(&closer, NULL, close_while_queued, &w.wakeup) == 0);
        while (!(__atomic_load_n(&w.wakeup.posts, __ATOMIC_RELAXED) & KOVA_CLOSING)) kova_spin();
        kova_word_lock_drop(&lock);
        CHECK(pthread_join(closer, NULL) == 0);
        CHECK(wakeup_empty(w.wakeup.os[0]));
        kova_sys_wakeup_close(&w.wakeup);
    }
}

#ifdef KOVA_INTERNAL_IO_EPOLL
// ── A wake links its waiter, then posts ─────────────────────────────────────────────────────
// A post that can't end until the test lets it: into an `eventfd` that blocks, one short of full.
// What a poster has done by then is what a scheduler that a post sets going would find.
struct held_wake {
    struct kova_wait_wake owner;
    struct kova_waiter waiter;
    struct kova_stop stop;
};

static void *held_wake_main(void *p) {
    struct held_wake *h = p;
    kova_notify(&h->waiter);
    return NULL;
}

static void *held_stop_main(void *p) {
    struct held_wake *h = p;
    kova_stop_cancel(&h->stop, KOVA_CANCELLED, NULL);
    return NULL;
}

// Even a blocked post leaves the inbox available to the dispatcher.
static bool held_linked(struct held_wake *h) {
    kova_word_lock_take(&h->owner.lock);
    const bool linked = h->owner.pending == &h->waiter;
    kova_word_lock_drop(&h->owner.lock);
    return linked;
}

// Close a channel and request a stop in both orders while the first post is
// still pending. Either way the inbox has one sticky entry, even if the timer
// then retires the wait before the publisher drops its outer lock.
static void test_wake_coalesce(void) {
    for (int i = 0; i < 64; i++) {
        struct held_wake h = {.stop = {.until = UINT64_MAX}};
        CHECK(kova_sys_wakeup_open(&h.owner.wakeup) == 0);
        h.waiter = (struct kova_waiter){.owner = &h.owner, .active = true};
        CHECK(kova_wait_begin(&h.waiter, &h.stop) == 0);
        struct kova_chan_waiter n = {.parked = &h.waiter};
        struct kova_chan c = {.senders = 1, .receivers = 1, .ready = {.first = &n, .last = &n}};
        struct kova_word_lock outer = KOVA_WORD_LOCK_INIT;
        kova_word_lock_take(&outer);
        if (i & 1) held_stop_main(&h);
        CHECK(!kova_os_chan_drop(&c, true, here));
        if (!(i & 1)) held_stop_main(&h);
        CHECK(kova_stop_reason(&h.stop) == KOVA_CANCELLED && c.senders == 0);
        CHECK(h.owner.pending == &h.waiter && h.waiter.notified && h.waiter.pending_next == NULL);
        CHECK(!readable(h.owner.wakeup.os[0], 0));
        if (i & 2) kova_wait_retire(&h.waiter);
        kova_word_lock_drop(&outer);
        uint64_t posts;
        CHECK(read(h.owner.wakeup.os[0], &posts, sizeof posts) == sizeof posts && posts == 1);
        kova_wait_retire(&h.waiter);
        CHECK(h.owner.pending == NULL && h.stop.waits == NULL);
        kova_sys_wakeup_close(&h.owner.wakeup);
    }
}

// Two unlocks before either waiter can resume must reach two different
// subscriptions, and never the unrelated word in the same bucket.
static void test_mutex_wakes(void) {
    uint32_t words[65] = {0};
    struct kova_word_waits *b = kova_word_bucket(words);
    CHECK(b == kova_word_bucket(words + 64));
    struct kova_wait_wake inbox = {0};
    CHECK(kova_sys_wakeup_open(&inbox.wakeup) == 0);
    struct kova_waiter waiters[4];
    struct kova_word_wait links[4];
    kova_word_lock_take(&b->lock);
    CHECK(b->first == NULL);
    for (int i = 0; i < 4; i++) {
        waiters[i] = (struct kova_waiter){.owner = &inbox, .active = true};
        links[i] = (struct kova_word_wait){.waiter = &waiters[i], .key = i == 2 ? words + 64 : words};
        kova_word_enqueue(b, &links[i]);
    }
    kova_word_lock_drop(&b->lock);
    for (int n = 1; n <= 3; n++) {
        kova_futex_wake(words, 1);
        CHECK(waiters[0].notified); // New arrivals must not hide the oldest waiter.
        CHECK(!waiters[2].notified);
        CHECK(waiters[1].notified == (n >= 2));
        CHECK(waiters[3].notified == (n == 3));
    }
    kova_word_lock_take(&b->lock);
    CHECK(b->first == &links[2] && links[2].next == NULL);
    kova_word_unlink(b, &links[2]);
    kova_word_lock_drop(&b->lock);
    // A delayed wake can outlive the mapping containing the word.
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    uint32_t *gone = mmap(NULL, page, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(gone != MAP_FAILED);
    CHECK(munmap(gone, page) == 0);
    kova_futex_wake(gone, 1);
    for (int i = 0; i < 4; i++) kova_wait_retire(&waiters[i]);
    CHECK(inbox.pending == NULL);
    kova_sys_wakeup_close(&inbox.wakeup);
}

static void test_wake_order(void) {
    const int fd = eventfd(0, EFD_CLOEXEC);
    const uint64_t full = UINT64_MAX - 1;
    CHECK(fd >= 0 && write(fd, &full, sizeof full) == sizeof full);
    // An epoll worker's wait: in the worker's inbox by the post.
    struct held_wake h = {.owner = {.wakeup = {.os = {fd, 0}}}, .stop = {.until = UINT64_MAX}};
    h.waiter = (struct kova_waiter){.owner = &h.owner, .active = true};
    pthread_t id;
    CHECK(pthread_create(&id, NULL, held_wake_main, &h) == 0);
    for (int ms = 0; ms < 5000 && !held_linked(&h); ms++) pause_ms(1);
    CHECK(held_linked(&h));
    uint64_t posts;
    CHECK(read(fd, &posts, sizeof posts) == sizeof posts && posts == full);
    CHECK(pthread_join(id, NULL) == 0);
    CHECK(h.owner.pending == &h.waiter && h.waiter.notified);
    // The one post. More wakes, of a source and of a stop, add neither a link nor a post, nor does
    // any once the wait has retired.
    CHECK(read(fd, &posts, sizeof posts) == sizeof posts && posts == 1);
    kova_wake(&h.waiter, true);
    kova_wake(&h.waiter, false);
    CHECK(h.owner.pending == &h.waiter && h.waiter.pending_next == NULL);
    kova_wake_retire(&h.waiter);
    CHECK(h.owner.pending == NULL);
    kova_wake(&h.waiter, true);
    CHECK(h.owner.pending == NULL);
    CHECK(!readable(fd, 0));
    // A thread's own wait: the stop reads stopped by the post.
    CHECK(write(fd, &full, sizeof full) == sizeof full);
    h.waiter = (struct kova_waiter){.wakeup = {.os = {fd, 0}}};
    CHECK(kova_wait_begin(&h.waiter, &h.stop) == 0);
    CHECK(pthread_create(&id, NULL, held_stop_main, &h) == 0);
    for (int ms = 0; ms < 5000 && kova_stop_reason(&h.stop) == 0; ms++) pause_ms(1);
    CHECK(kova_stop_reason(&h.stop) == KOVA_CANCELLED);
    CHECK(read(fd, &posts, sizeof posts) == sizeof posts && posts == full);
    CHECK(pthread_join(id, NULL) == 0);
    kova_wait_end(&h.waiter);
    CHECK(h.stop.waits == NULL);
    close(fd);
}
#endif

// ── Process exit as a waitable event ────────────────────────────────────────────────────────
#if !defined(KOVA_TEST_SYSTEM) && !defined(KOVA_ABSENT_PROCESS)
static void test_process_event(void) {
    pid_t pid = fork();
    if (pid == 0) _exit(3);
    CHECK(pid > 0);
    if (pid < 0) return;
    int event = kova_sys_process_event(pid);
    if (event >= 0) {
        CHECK(cloexec(event));
        CHECK(readable(event, 5000));
    }
    int status = 0;
    CHECK(waitpid(pid, &status, 0) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 3);
    if (event >= 0) close(event);
    // A child that has ended, its end not yet taken: readable at once.
    pid = fork();
    if (pid == 0) _exit(4);
    CHECK(pid > 0);
    if (pid < 0) return;
    siginfo_t ended;
    CHECK(waitid(P_PID, (id_t)pid, &ended, WEXITED | WNOWAIT) == 0);
    event = kova_sys_process_event(pid);
    if (event >= 0) {
        CHECK(cloexec(event));
        CHECK(readable(event, 0));
        CHECK(readable(event, 0));
    }
    CHECK(waitpid(pid, &status, 0) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 4);
    if (event >= 0) close(event);
    // A signal sent through the event reaches the child.
    pid = fork();
    if (pid == 0) {
        for (;;) pause();
    }
    CHECK(pid > 0);
    if (pid < 0) return;
    event = kova_sys_process_event(pid);
    const uint8_t terminate = kova_os_signal_number(1, here);
    CHECK(kova_sys_process_signal(event, pid, terminate) == 0);
    CHECK(waitpid(pid, &status, 0) == pid);
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == terminate);
    if (event >= 0) close(event);
}
#endif

// ── Threads ─────────────────────────────────────────────────────────────────────────────────
struct thread_arg {
    struct kova_baton go;
    uintptr_t frame, top;
};

// A thread's stack holds its frames, is mapped from them to its top, and can grow to its lowest
// address: a write there works, once each page above has been.
__attribute__((no_sanitize("address"))) static uintptr_t stack_top_checked(void) {
    const uintptr_t frame = (uintptr_t)__builtin_frame_address(0);
    const struct kova_stack s = kova_sys_stack();
    CHECK(frame - s.lo < s.size);
    (void)*(volatile const char *)(s.lo + s.size - 1);
    return s.lo + s.size;
}

// Calls itself until less than 64 KiB is left above `lo`, about a page a call: each uses one byte of
// `pad`, by an index Clang can't know. By a constant one it keeps only that byte, and frames so
// small go deeper than the 64Ki calls ThreadSanitizer has room for, past which it overwrites its
// own state.
__attribute__((noinline, no_sanitize("address"))) static size_t descend(uintptr_t lo) {
    volatile char pad[4096];
    const size_t at = lo % sizeof pad;
    pad[at] = 1;
    if ((uintptr_t)__builtin_frame_address(0) - lo < (size_t)64 << 10) return (size_t)pad[at];
    return descend(lo) + (size_t)pad[at];
}

static void *thread_main(void *p) {
    struct thread_arg *a = p;
    a->frame = (uintptr_t)__builtin_frame_address(0);
    a->top = stack_top_checked();
    // The size it was started with, less the little the C library may keep in it, and a guard below.
    const struct kova_stack s = kova_sys_stack();
    CHECK(s.size > KOVA_STACK_SIZE - ((size_t)1 << 20) && !kova_sys_readable(s.lo - 1));
    CHECK(descend(s.lo) > 1);
    kova_baton_take(&a->go);
    return NULL;
}

static void test_threads(void) {
    const uintptr_t frame = (uintptr_t)__builtin_frame_address(0), top = stack_top_checked();
    CHECK(top > frame);
    if (kova_sys_stack().size <= (size_t)64 << 20) CHECK(descend(kova_sys_stack().lo) > 1);
    struct thread_arg a = {0};
    struct kova_sys_thread id;
    CHECK(kova_sys_thread_start(&id, KOVA_STACK_SIZE, thread_main, &a) == 0);
    // A thread that runs isn't joined.
    CHECK(!kova_sys_thread_try_join(&id));
    kova_baton_give(&a.go);
    // One that has ended is.
    bool joined = false;
    for (int tries = 0; !joined && tries < 500; tries++) {
        joined = kova_sys_thread_try_join(&id);
        if (!joined) pause_ms(10);
    }
    CHECK(joined);
    CHECK(a.top > a.frame && a.top != top);
    errno = ERANGE;
    const size_t cpus = kova_sys_cpus();
    CHECK(errno == ERANGE);
    const size_t all = system_cpus();
    CHECK(cpus > 0 && (all == 0 || cpus <= all));
}

// Threads that end as another joins them: by a wait, and by asking until they have. What each wrote
// is plain memory, a race to ThreadSanitizer unless the join orders it, and the last of it is
// written by a thread-local's destructor, which a join waits for too.
enum { ENDERS = 64, END_ROUNDS = 40, CROWD = 1000 };

static pthread_key_t ender_key;

struct ender {
    struct kova_sys_thread id;
    uint32_t started;
    uint64_t in, out, last;
    bool self;
    struct kova_baton asked;
    void *room;
};

static void ender_last(void *p) {
    struct ender *e = p;
    // Of each way the test joins a thread, some whose destructor takes its time.
    if (e->in / 4 % 2 == 0) kova_sys_yield();
    if (e->in / 4 % 16 == 0) pause_ms(1);
    e->last = e->in + 2;
}

static void *ender_main(void *p) {
    struct ender *e = p;
    CHECK(pthread_setspecific(ender_key, e) == 0);
    e->out = e->in + 1;
    return NULL;
}

// A thread held in a thread-local's destructor still runs: asking says so and doesn't wait for it.
static struct kova_baton held_there, held_go;

static void held_last(void *unused) {
    (void)unused;
    kova_baton_give(&held_there);
    kova_baton_take(&held_go);
}

static void *held_main(void *key) {
    CHECK(pthread_setspecific(*(pthread_key_t *)key, key) == 0);
    return NULL;
}

static void test_thread_held(void) {
    pthread_key_t key;
    struct kova_sys_thread id;
    CHECK(pthread_key_create(&key, held_last) == 0);
    CHECK(kova_sys_thread_start(&id, KOVA_STACK_SIZE, held_main, &key) == 0);
    kova_baton_take(&held_there);
    CHECK(!kova_sys_thread_try_join(&id));
    kova_baton_give(&held_go);
    while (!kova_sys_thread_try_join(&id)) kova_sys_yield();
    CHECK(pthread_key_delete(key) == 0);
}

static void test_thread_joins(void) {
    CHECK(pthread_key_create(&ender_key, ender_last) == 0);
    static struct ender e[CROWD];
    for (uint64_t round = 0; round < END_ROUNDS; round++) {
        for (uint64_t i = 0; i < ENDERS; i++) {
            e[i] = (struct ender){.in = round * ENDERS + i};
            CHECK(kova_sys_thread_start(&e[i].id, KOVA_STACK_SIZE, ender_main, &e[i]) == 0);
            // Half are joined as they start and end, half with the others about.
            if (i % 2 == 0) {
                if (i % 4 == 0) CHECK(kova_sys_thread_join(&e[i].id) == 0);
                else while (!kova_sys_thread_try_join(&e[i].id)) kova_sys_yield();
                CHECK(e[i].out == e[i].in + 1 && e[i].last == e[i].in + 2);
            }
        }
        for (uint64_t i = 1; i < ENDERS; i += 2) {
            if (i % 4 == 1) CHECK(kova_sys_thread_join(&e[i].id) == 0);
            else while (!kova_sys_thread_try_join(&e[i].id)) kova_sys_yield();
            CHECK(e[i].out == e[i].in + 1 && e[i].last == e[i].in + 2);
        }
    }
    // Many at once.
    for (uint64_t i = 0; i < CROWD; i++) {
        e[i] = (struct ender){.in = i};
        CHECK(kova_sys_thread_start(&e[i].id, KOVA_STACK_SIZE, ender_main, &e[i]) == 0);
    }
    for (uint64_t i = 0; i < CROWD; i++) {
        CHECK(kova_sys_thread_join(&e[i].id) == 0);
        CHECK(e[i].out == i + 1 && e[i].last == i + 2);
    }
}

// What a thread had for the fault's handler goes as it ends, whoever started it, and a thread that
// asks whether it has ended itself hasn't.
static void *left_main(void *p) {
    struct ender *e = p;
    while (__atomic_load_n(&e->started, __ATOMIC_ACQUIRE) == 0) kova_sys_address_wait(&e->started, 0);
    e->self = kova_sys_thread_try_join(&e->id);
    kova_baton_give(&e->asked);
    CHECK(kova_sys_faults_thread());
    e->room = fault_room();
    return NULL;
}

static void test_thread_leaves(void) {
    for (int by_c = 0; by_c < 2; by_c++) {
        struct ender e = {.self = true};
        pthread_t id;
        if (by_c) {
            CHECK(pthread_create(&id, NULL, left_main, &e) == 0);
            e.id.os = (uintptr_t)id;
        } else CHECK(kova_sys_thread_start(&e.id, KOVA_STACK_SIZE, left_main, &e) == 0);
        __atomic_store_n(&e.started, 1, __ATOMIC_RELEASE);
        kova_sys_address_wake(&e.started, 1);
        kova_baton_take(&e.asked);
        CHECK(kova_sys_thread_join(&e.id) == 0);
        CHECK(!e.self);
        CHECK(e.room != NULL && !kova_sys_readable((uintptr_t)e.room));
    }
}

// A stack larger than the address space's half: a value, with nothing left of the thread.
static void test_thread_refused(void) {
    struct ender e = {.in = 1};
    struct kova_sys_thread none = {.os = 77};
    CHECK(kova_sys_thread_start(&none, SIZE_MAX / 4 * 3 & ~(size_t)0xffff, ender_main, &e) != 0);
    CHECK(none.os == 77 && e.out == 0);
}

#ifndef KOVA_TEST_SYSTEM
// The system refuses a thread by its count: a value too, and a panic that says so where a
// task needs one. macOS has no limit a process can lower: it is met there.
enum { THREADS_MOST = 40000 };
static struct kova_sys_thread *limited;
static uint32_t limit_over;

static void *limited_main(void *unused) {
    while (__atomic_load_n(&limit_over, __ATOMIC_ACQUIRE) == 0) kova_sys_address_wait(&limit_over, 0);
    return unused;
}

static void limited_job(void *unused) {
    limited_main(unused);
}

static void thread_limit(rlim_t n, struct rlimit *before) {
    CHECK(getrlimit(RLIMIT_NPROC, before) == 0);
    const struct rlimit few = {n, before->rlim_max};
    CHECK(setrlimit(RLIMIT_NPROC, &few) == 0);
}

static void thread_limit_main(const char *unused) {
    (void)unused;
    struct rlimit before;
#ifdef KOVA_TEST_ANDROID
    // The crash reporter needs a thread of its own, which the limit refuses.
    CHECK(signal(SIGABRT, SIG_DFL) != SIG_ERR);
#endif
    thread_limit(1, &before);
    for (size_t i = 0; i < THREADS_MOST; i++) kova_thread_go(limited_job, NULL, here);
}

static void test_thread_limit(void) {
    struct ender e = {.in = 1};
    CHECK(pthread_key_create(&ender_key, ender_last) == 0);
    // The limit doesn't bind root.
    if (geteuid() == 0) CHECK(setuid(65534) == 0);
    char got[256];
    const char *want = "panic: the system can't start another thread at the conformance suite\n";
    CHECK(in_child(thread_limit_main, "", got, sizeof got) == CHILD_ABORTED);
    CHECK(strncmp(got, want, strlen(want)) == 0);

    struct rlimit before;
    limited = calloc(THREADS_MOST, sizeof *limited);
    thread_limit(1, &before);
    size_t n = 0;
    kova_sys_error refused = 0;
    while (n < THREADS_MOST && (refused = kova_sys_thread_start(&limited[n], (size_t)64 << 10, limited_main, NULL)) == 0) n++;
    CHECK(refused != 0);
    __atomic_store_n(&limit_over, 1, __ATOMIC_RELEASE);
    kova_sys_address_wake(&limit_over, INT_MAX);
    for (size_t i = 0; i < n; i++) CHECK(kova_sys_thread_join(&limited[i]) == 0);
    // With room again, one starts. (macOS refuses to raise the limit, which binds only its forks.)
    (void)setrlimit(RLIMIT_NPROC, &before);
    CHECK(kova_sys_thread_start(&e.id, KOVA_STACK_SIZE, ender_main, &e) == 0 && kova_sys_thread_join(&e.id) == 0);
    CHECK(e.out == 2 && e.last == 3);
    free(limited);
}
#endif

// ── The checking heap ───────────────────────────────────────────────────────────────────────
// Its counts say whether two threads were ever in it at once: every block goes back, some from
// another thread and some as a thread ends.
enum { HEAP_THREADS = 8, HEAP_BLOCKS = 4000 };
static uint8_t *heap_shared[HEAP_THREADS];
static pthread_key_t heap_key;

static void heap_last(void *p) {
    free(kova_alloc(24, here));
    free(p);
}

static void *heap_main(void *p) {
    uint8_t **mine = p;
    CHECK(pthread_setspecific(heap_key, kova_alloc(40, here)) == 0);
    for (size_t i = 0; i < HEAP_BLOCKS; i++) {
        uint8_t *b = kova_alloc(1 + i % 100, here);
        memset(b, (int)i, 1 + i % 100);
        b = kova_resize(b, 200, 1, here);
        CHECK(b[i % (1 + i % 100)] == (uint8_t)i);
        // Whoever takes it next frees it.
        free(__atomic_exchange_n(&mine[i % 2 == 0 ? 0 : 1], b, __ATOMIC_ACQ_REL));
    }
    return NULL;
}

// Still at work once its job is known to have ended.
static void *heap_finish_main(void *started) {
    void *b = kova_alloc(64, here);
    kova_heap_finish_begin();
    kova_baton_give(started);
    pause_ms(50);
    free(b);
    kova_heap_finish_end();
    return NULL;
}

// A signal thread may still be sending a group of wakes when the last task ends.
static void slow_post(void *started) {
    kova_baton_give(started);
    pause_ms(50);
}

static void *heap_posts_main(void *started) {
    struct kova_word_lock lock = KOVA_WORD_LOCK_INIT;
    uint32_t word = 0;
    kova_word_lock_take(&lock);
    kova_after_drop(slow_post, started);
    for (int i = 0; i < 16; i++) kova_after_drop(kova_wake_word, &word);
    kova_word_lock_drop(&lock);
    return NULL;
}

static void test_checking_heap(void) {
    CHECK(kova_heap_check_start());
    CHECK(pthread_key_create(&heap_key, heap_last) == 0);
    struct kova_sys_thread id[HEAP_THREADS];
    for (size_t i = 0; i < HEAP_THREADS; i++)
        CHECK(kova_sys_thread_start(&id[i], KOVA_STACK_SIZE, heap_main, &heap_shared[i / 4 * 4]) == 0);
    for (size_t i = 0; i < HEAP_THREADS; i++) CHECK(kova_sys_thread_join(&id[i]) == 0);
    for (size_t i = 0; i < HEAP_THREADS; i++) free(heap_shared[i]);
    CHECK(kova_heap_check_end());

    // The end's check waits for what goes on past a job's end.
    struct kova_baton started = {0};
    CHECK(kova_sys_thread_start(&id[0], KOVA_STACK_SIZE, heap_finish_main, &started) == 0);
    kova_baton_take(&started);
    CHECK(kova_heap_check_end());
    CHECK(kova_sys_thread_join(&id[0]) == 0);

    CHECK(kova_sys_thread_start(&id[0], KOVA_STACK_SIZE, heap_posts_main, &started) == 0);
    kova_baton_take(&started);
    CHECK(kova_heap_check_end());
    CHECK(kova_sys_thread_join(&id[0]) == 0);
}

#ifndef KOVA_TEST_SYSTEM
// A child of a fork finds the heap whole and unlocked, whatever other threads did with it.
enum { HEAP_FORKS = 60 };
static uint32_t heap_stop;

static void *heap_churn_main(void *unused) {
    while (__atomic_load_n(&heap_stop, __ATOMIC_RELAXED) == 0) free(kova_alloc(64, here));
    return unused;
}

static void test_checking_heap_forks(void) {
    CHECK(kova_heap_check_start());
    // The heap's first block has forks take its lock: a program has one before its second thread.
    free(kova_alloc(64, here));
    struct kova_sys_thread id[HEAP_THREADS];
    for (size_t i = 0; i < HEAP_THREADS; i++)
        CHECK(kova_sys_thread_start(&id[i], KOVA_STACK_SIZE, heap_churn_main, NULL) == 0);
    int bad = 0;
    for (int i = 0; i < HEAP_FORKS && bad == 0; i++) {
        const pid_t pid = fork();
        if (pid == 0) {
            alarm(10);
            for (int k = 0; k < 50; k++) free(kova_alloc(64, here));
            _exit(0);
        }
        int status = 0;
        bad += pid < 0 || waitpid(pid, &status, 0) != pid || status != 0;
    }
    CHECK(bad == 0);
    __atomic_store_n(&heap_stop, 1, __ATOMIC_RELAXED);
    for (size_t i = 0; i < HEAP_THREADS; i++) CHECK(kova_sys_thread_join(&id[i]) == 0);
}
#endif

#ifndef KOVA_TEST_SYSTEM
// ── Faults ──────────────────────────────────────────────────────────────────────────────────
// Each in a child, whose exit status 0 is the pass: a fault ends it otherwise. What handled faults
// before the runtime did: an `SA_SIGINFO` handler, a plain one that mends the fault and returns, and
// the default. Ignored isn't tried: Linux takes it as the default, macOS faults again for ever.
enum { FAULT_INFO, FAULT_MENDED, FAULT_DEFAULT, FAULT_OVERFLOW, FAULT_KINDS };
static volatile uintptr_t fault_wanted, fault_seen, fault_lo, fault_top;

// Returns, so the fault goes to whoever handled it before (`fault_passed_on`).
static void fault_elsewhere(const struct kova_sys_fault *fault) {
    const struct kova_stack s = kova_sys_stack();
    if (fault->address != fault_wanted || fault->ip == 0 || fault->os == NULL || fault->sp - s.lo >= s.size) _exit(2);
    fault_seen = fault->address;
}

static void fault_passed_on(int sig, siginfo_t *info, void *context) {
    (void)sig;
    (void)context;
    _exit(fault_seen == fault_wanted && (uintptr_t)info->si_addr == fault_wanted ? 0 : 3);
}

// Runs as it was installed: with its own mask, and `errno` as the fault found it. ThreadSanitizer
// runs every handler with all signals blocked and an `errno` of its own.
static void fault_mended(int sig) {
    const int e = errno;
    if (fault_seen != fault_wanted) _exit(3);
#if !__has_feature(thread_sanitizer)
    sigset_t blocked;
    if (e != ENOTTY || pthread_sigmask(SIG_SETMASK, NULL, &blocked) != 0 || sigismember(&blocked, SIGUSR1) != 1 ||
        sigismember(&blocked, sig) != 1 || sigismember(&blocked, SIGUSR2) != 0) _exit(4);
#else
    (void)sig;
#endif
    if (mprotect((void *)(fault_wanted & ~(uintptr_t)(sysconf(_SC_PAGESIZE) - 1)), 1, PROT_READ | PROT_WRITE) != 0) _exit(5);
    errno = e;
}

// The overflow's address is in the guard below the stack, and the handler has room to run off it.
static void fault_overflow(const struct kova_sys_fault *fault) {
    const uintptr_t guard = (size_t)1 << 20, here_at = (uintptr_t)__builtin_frame_address(0);
    if (fault->address - (fault_lo - guard) >= fault_top - (fault_lo - guard)) _exit(2);
    _exit(here_at - fault_lo < fault_top - fault_lo ? 3 : 0);
}

static void *overflow_main(void *p) {
    (void)p;
    const struct kova_stack s = kova_sys_stack();
    fault_lo = s.lo;
    fault_top = s.lo + s.size;
    if (!kova_sys_faults_thread() || !kova_sys_faults_thread()) _exit(4);
    _exit((int)descend(0) | 5);
}

__attribute__((no_sanitize("address", "thread"))) static void fault_child(int kind) {
    if (kind == FAULT_OVERFLOW) {
        kova_sys_faults_start(fault_overflow);
        pthread_attr_t attr;
        pthread_t id;
        // Frames of a page and more could step over a guard of one page.
        if (pthread_attr_init(&attr) == 0 && pthread_attr_setguardsize(&attr, (size_t)256 << 10) == 0 &&
            pthread_create(&id, &attr, overflow_main, NULL) == 0)
            pthread_join(id, NULL);
        _exit(6);
    }
    (void)kova_sys_start_os(true); // No core file where the fault ends the child.
    struct sigaction before = {.sa_sigaction = fault_passed_on, .sa_flags = SA_SIGINFO | SA_ONSTACK};
    if (kind != FAULT_INFO) {
        before.sa_flags = SA_RESTART;
        before.sa_handler = kind == FAULT_MENDED ? fault_mended : SIG_DFL;
        sigaddset(&before.sa_mask, SIGUSR1);
    }
    sigaction(SIGSEGV, &before, NULL);
    sigaction(SIGBUS, &before, NULL);
    kova_sys_faults_start(fault_elsewhere);
    volatile char *p = kova_sys_map(kova_sys_page(), 1);
    if (p == NULL) _exit(7);
    p[123] = 2;
    if (!kova_sys_deny((void *)p, kova_sys_page())) _exit(7);
    fault_wanted = (uintptr_t)p + 123;
    errno = ENOTTY;
    p[123] = 1;
    _exit(kind == FAULT_MENDED && errno == ENOTTY && p[123] == 1 ? 0 : 8);
}

static void test_faults(void) {
#ifdef KOVA_TRACE
    // No readable page, or the interrupted stack pointer already at the top: the walk
    // ends before reading a frame or even the faulting instruction.
    const uintptr_t hi = kova_trace_hi(kova_stack_top, true);
    struct kova_sys_fault fault = {.sp = hi - 16};
    kova_fault_record = (struct kova_fault){&fault, hi};
    struct kova_cursor c = kova_cursor_start();
    struct kova_trace_line line;
    CHECK(!kova_cursor_peek(&c, &line));
    fault.sp = hi;
    kova_fault_record.floor = hi - 16;
    c = kova_cursor_start();
    CHECK(!kova_cursor_peek(&c, &line));
    kova_fault_record = (struct kova_fault){0};
#endif
    for (int kind = 0; kind < FAULT_KINDS; kind++) {
        const pid_t pid = fork();
        if (pid == 0) fault_child(kind);
        CHECK(pid > 0);
        if (pid < 0) return;
        int status = 0;
        CHECK(waitpid(pid, &status, 0) == pid);
        if (kind == FAULT_DEFAULT) {
            CHECK(WIFSIGNALED(status));
            CHECK(WTERMSIG(status) == SIGSEGV || WTERMSIG(status) == SIGBUS);
        } else {
            CHECK(WIFEXITED(status));
            CHECK(WEXITSTATUS(status) == 0);
        }
    }
}
#endif

// ── Clocks ──────────────────────────────────────────────────────────────────────────────────
static void test_clocks(void) {
    const uint64_t a = kova_sys_monotonic();
    CHECK(kova_os_sleep(NULL, NULL, 10 * MS, here) == 0);
    const uint64_t b = kova_sys_monotonic();
    CHECK(b - a >= 10 * MS && b - a < 5000 * MS);
    CHECK(kova_os_clock(NULL, here) >= b);
    // It ticks finer than a microsecond: two readings in a row differ, at least once, by under a
    // millisecond that isn't whole microseconds, as no clock of whole microseconds or coarser
    // can, however slowly they are taken.
    bool fine = false;
    for (int i = 0; i < 1000000 && !fine; i++) {
        const uint64_t x = kova_sys_monotonic(), y = kova_sys_monotonic();
        fine = y - x < MS && (y - x) % 1000 != 0;
    }
    CHECK(fine);
    int64_t seconds = 0;
    const uint32_t nanos = kova_os_wall(NULL, &seconds, here);
    CHECK(nanos < 1000000000u);
    // After 2020 and before 2200.
    CHECK(seconds > 1577836800 && seconds < 7258118400);
}

// ── Memory ──────────────────────────────────────────────────────────────────────────────────
static bool filled(const uint8_t *p, uint8_t byte, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (p[i] != byte) return false;
    return true;
}

static void test_mappings(void) {
    const size_t page = kova_sys_page();
    CHECK(page >= 4096 && (page & (page - 1)) == 0);
    // Aligned from less than a page to far more, zeroed, each its own from its first byte to its last.
    uint8_t *maps[24];
    int made = 0;
    for (size_t alignment = 1; made < 24; alignment = alignment == (size_t)8 << 20 ? 1 : alignment * 2, made++) {
        const size_t n = (size_t)(1 + made % 3) * page;
        uint8_t *p = maps[made] = kova_sys_map(n, alignment);
        CHECK(p != NULL && ((uintptr_t)p & (alignment - 1)) == 0 && ((uintptr_t)p & (page - 1)) == 0);
        if (p == NULL) break;
        CHECK(filled(p, 0, n));
        memset(p, made + 1, n);
    }
    for (int i = 0; i < made; i++) {
        const size_t n = (size_t)(1 + i % 3) * page;
        CHECK(filled(maps[i], (uint8_t)(i + 1), n));
        // Denied, none of it can be read. A write to such a mapping is `fault_child`'s.
        if (i % 2 == 0) {
            CHECK(kova_sys_deny(maps[i], n));
            CHECK(!kova_sys_readable((uintptr_t)maps[i]) && !kova_sys_readable((uintptr_t)maps[i] + n - 1));
        }
        kova_sys_unmap(maps[i], n);
    }
    // Pages whose contents were dropped can be written again, and those beside them are as they were.
    uint8_t *p = kova_sys_map(4 * page, page);
    CHECK(p != NULL);
    if (p != NULL) {
        memset(p, 7, 4 * page);
        kova_sys_drop_pages(p + page, 2 * page);
        CHECK(filled(p, 7, page) && filled(p + 3 * page, 7, page));
        memset(p + page, 9, 2 * page);
        CHECK(filled(p + page, 9, 2 * page));
        kova_sys_unmap(p, 4 * page);
    }
    // Also where it isn't whole pages.
    p = kova_sys_map(3 * page - 5, 1);
    CHECK(p != NULL && filled(p, 0, 3 * page - 5));
    if (p != NULL) kova_sys_unmap(p, 3 * page - 5);
    // What the system can't give is a value: more than it has addresses, also once the room for the
    // alignment is added, and access to what isn't mapped.
    const size_t most = SIZE_MAX & ~(page - 1);
    CHECK(kova_sys_map(most, page) == NULL && kova_sys_map(most, (size_t)1 << 20) == NULL);
    CHECK(!kova_sys_deny((void *)(most - page), page));
    for (size_t alignment = 16; alignment <= (size_t)1 << 20; alignment *= 2) {
        uint8_t *block = kova_sys_alloc_aligned(100, alignment);
        CHECK(block != NULL && ((uintptr_t)block & (alignment - 1)) == 0);
        if (block != NULL) memset(block, 1, 100);
        free(block);
    }
#if !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
    // A sanitizer's heap ends the process instead.
    CHECK(kova_sys_alloc_aligned(PTRDIFF_MAX, 64) == NULL);
#endif
}

#ifndef KOVA_TEST_SYSTEM
// The system's own mapping, with the flag of a stack's.
static void test_stack_mapping(void) {
    const size_t len = 64 * 1024;
    uint8_t *stack = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | KOVA_SYS_MAP_STACK, -1, 0);
    CHECK(stack != MAP_FAILED);
    if (stack != MAP_FAILED) {
        stack[0] = 1;
        stack[len - 1] = 2;
        CHECK(stack[0] + stack[len - 1] == 3);
        // A page that can't be read is told from one that can, without a fault. `errno` is kept.
        const size_t page = (size_t)sysconf(_SC_PAGESIZE);
        CHECK(mprotect(stack, page, PROT_NONE) == 0);
        errno = EINTR;
        CHECK(kova_sys_readable((uintptr_t)stack + page) && errno == EINTR);
        CHECK(!kova_sys_readable((uintptr_t)stack + page - 1) && errno == EINTR);
        CHECK(munmap(stack, len) == 0);
        CHECK(!kova_sys_readable((uintptr_t)stack + page));
    }
}
#endif

static void test_memory(void) {
    for (size_t n = 1; n <= 1 << 20; n *= 7) {
        void *p = malloc(n);
        CHECK(p != NULL && kova_sys_usable_size(p) >= n);
        free(p);
    }
    // A large block the heap moves keeps its bytes where the old one's pages are given back
    // (`heap_growth.h`), aligned as asked, and the heap serves those pages again.
    for (int round = 0; round < 2; round++) {
        size_t n = (size_t)5 << 20;
        uint8_t *p = kova_heap_grow(NULL, n, 16);
        CHECK(p != NULL);
        for (size_t i = 0; i < n; i += 4093) p[i] = (uint8_t)(i * 7 + round);
        for (int step = 0; step < 3; step++) {
            uint8_t *q = kova_heap_grow(p, n * 2, step == 2 ? 4096 : 16);
            CHECK(q != NULL);
#ifdef KOVA_HEAP_MOVE_MIN
            CHECK(step < 2 || ((uintptr_t)q & 4095) == 0);
#endif
            for (size_t i = 0; i < n; i += 4093) CHECK(q[i] == (uint8_t)(i * 7 + round));
            for (size_t i = (n + 4092) / 4093 * 4093; i < n * 2; i += 4093) q[i] = (uint8_t)(i * 7 + round);
            p = q;
            n *= 2;
        }
        free(p);
    }
}

// ── Entropy ─────────────────────────────────────────────────────────────────────────────────
static void test_entropy(void) {
    // An empty draw and an odd length larger than 256 bytes.
    static uint8_t a[1001], b[1001];
    CHECK(kova_sys_entropy(a, 0) == 0);
    CHECK(kova_sys_entropy(a, sizeof a) == 0);
    CHECK(kova_sys_entropy(b, sizeof b) == 0);
    CHECK(memcmp(a, b, sizeof a) != 0);
    size_t zeros = 0;
    for (size_t i = 0; i < sizeof a; i++) zeros += a[i] == 0;
    CHECK(zeros < 100);
    CHECK(strlen(kova_sys_entropy_call()) > 0);
}

// ── Files ───────────────────────────────────────────────────────────────────────────────────
static char dir[512];
// The last `kova_native_os_open` classification.
static uint8_t read_kind;

static kova_string in_dir(char *buf, size_t size, const char *name) {
    snprintf(buf, size, "%s/%s", dir, name);
    return text(buf);
}

static uint8_t stat_kind(kova_string path, uint64_t *size, uint32_t *mode, int64_t *seconds) {
    uint8_t kind = 0;
    uint32_t nanos = 0;
    const uint8_t r = kova_native_os_stat(&path, true, &kind, size, mode, seconds, &nanos, here);
    CHECK(r != 0 || nanos < 1000000000u);
    return r != 0 ? (uint8_t)(100 + r) : kind;
}

static void test_whole_file_boundaries(kova_string path) {
    uint8_t none;
    int32_t out = kova_native_os_open(NULL, &path, 5, 0600, &none, here);
    CHECK(out >= 3);
    if (out < 3) return;
    // One byte is reserved for NUL and another for the read that proves EOF.
    const size_t cap = KOVA_READ_ALL_INITIAL_CAP;
    for (size_t size = cap - 3; size <= cap + 1; size++) {
        CHECK(kova_os_set_size(NULL, NULL, &out, size, here) == 0);
        uint8_t hint;
        int32_t fd = kova_native_os_open(NULL, &path, 0, 0, &hint, here);
        CHECK(fd >= 3);
        if (fd < 3) break;
        CHECK(hint == (size <= cap - 2 ? KOVA_READ_SMALL_REGULAR : KOVA_READ_REGULAR));
        kova_string got = {0};
        CHECK(kova_os_read_all(NULL, &fd, hint, size, &got, here) == 0);
        CHECK(got.len == size && got.ptr[size - 1] == 0 && got.ptr[size] == 0);
        kova_drop_string(&got);
        kova_os_close(NULL, fd, here);
    }
    kova_os_close(NULL, out, here);
    CHECK(kova_native_os_remove(&path, here) == 0);
}

// A new directory, `dir`.
static bool dir_new(void) {
    kova_string made = {0};
    CHECK(kova_os_mkdtemp(&made, here) == 0);
    const bool fits = made.len != 0 && made.len < sizeof dir;
    if (fits) memcpy(dir, made.ptr, made.len);
    dir[fits ? made.len : 0] = 0;
    kova_drop_string(&made);
    return fits;
}

static void test_files(void) {
    if (!dir_new()) return;
    char a[600], b[600], c[600];
    test_whole_file_boundaries(in_dir(a, sizeof a, "read-boundary"));
    const kova_string file = in_dir(a, sizeof a, "file");
    // Create, refused where it exists (`how` 3).
    int32_t fd = kova_native_os_open(NULL, &file, 3, 0666, &read_kind, here);
    CHECK(fd >= 3);
    if (fd < 3) return;
    CHECK(cloexec(fd));
    CHECK(kova_native_os_file_write_ref(NULL, &fd, BYTES("hello", 5), here) == 0);
    kova_os_close(NULL, fd, here);
    CHECK(kova_native_os_open(NULL, &file, 3, 0666, &read_kind, here) == -7 && read_kind == KOVA_READ_UNCLASSIFIED);
    fd = kova_native_os_open(NULL, &file, 0, 0666, &read_kind, here);
    CHECK(fd >= 3 && read_kind == KOVA_READ_SMALL_REGULAR);
    // A regular file, which its open found, is read with no wait.
    uint8_t first = 0;
    CHECK(kova_native_os_read(NULL, NULL, &fd, read_kind != KOVA_READ_UNCLASSIFIED, &(struct kova_native_mut_bytes){&first, 1}, here) == 1);
    CHECK(first == 'h');
    kova_string got = {0};
    CHECK(kova_os_read_all(NULL, &fd, read_kind, 1 << 20, &got, here) == 0);
    CHECK(same(got, "ello"));
    kova_drop_string(&got);
    kova_os_close(NULL, fd, here);
    // An empty one isn't, as a kernel's file that makes its bytes as it is read shows none and
    // may wait.
    const kova_string empty = in_dir(b, sizeof b, "empty");
    fd = kova_native_os_open(NULL, &empty, 3, 0666, &read_kind, here);
    CHECK(fd >= 3);
    if (fd >= 3) kova_os_close(NULL, fd, here);
    fd = kova_native_os_open(NULL, &empty, 0, 0666, &read_kind, here);
    CHECK(fd >= 3 && read_kind == KOVA_READ_UNCLASSIFIED);
    if (fd >= 3) kova_os_close(NULL, fd, here);
    CHECK(kova_native_os_remove(&empty, here) == 0);
    // Its kind, size, permissions under the umask and modification time.
    uint64_t size = 0;
    uint32_t mode = 0;
    int64_t seconds = 0, now = 0;
    kova_os_wall(NULL, &now, here);
    CHECK(stat_kind(file, &size, &mode, &seconds) == 1);
    CHECK(size == 5 && mode == file_mode());
    CHECK(seconds > now - 60 && seconds < now + 60);
    CHECK(stat_kind(text(dir), &size, &mode, &seconds) == 2);
    // Failures, by Kova's codes: nothing there (5), a directory (8), not a directory (9).
    CHECK(stat_kind(in_dir(b, sizeof b, "missing"), &size, &mode, &seconds) == 105);
    CHECK(stat_kind(in_dir(b, sizeof b, "file/below"), &size, &mode, &seconds) == 105);
    CHECK(kova_native_os_open(NULL, REF(in_dir(b, sizeof b, "missing")), 0, 0666, &read_kind, here) == -5);
    CHECK(kova_native_os_open(NULL, REF(text(dir)), 0, 0666, &read_kind, here) == -8);
    CHECK(kova_native_os_open(NULL, REF(in_dir(b, sizeof b, "file/below")), 0, 0666, &read_kind, here) == -9);
    // A name to create followed by a slash is a directory's (8), whether a file has the name or
    // none has, and through a link whose target ends so; a file above the name is not (9).
    CHECK(kova_native_os_open(NULL, REF(in_dir(b, sizeof b, "file/")), 5, 0666, &read_kind, here) == -8);
    CHECK(kova_native_os_open(NULL, REF(in_dir(b, sizeof b, "file/")), 3, 0666, &read_kind, here) == -8);
    CHECK(kova_native_os_open(NULL, REF(in_dir(b, sizeof b, "missing/")), 1, 0666, &read_kind, here) == -8);
    CHECK(kova_native_os_open(NULL, REF(in_dir(b, sizeof b, "file/below/")), 5, 0666, &read_kind, here) == -9);
    // On Windows only a user with the right to may make a link.
    const bool links = links_made(in_dir(b, sizeof b, "slashed"));
    if (links) {
        in_dir(b, sizeof b, "slashed");
        CHECK(link_to("file/", b) == 0);
        CHECK(kova_native_os_open(NULL, REF(text(b)), 2, 0666, &read_kind, here) == -8);
        CHECK(kova_native_os_open(NULL, REF(text(b)), 3, 0666, &read_kind, here) == -7);  // a new file only: the link isn't followed
        CHECK(kova_native_os_remove(REF(text(b)), here) == 0);
        // So is a link to nothing followed by a slash, or whose target ends so, and nothing is made
        // where it leads (macOS before 26 makes it).
        in_dir(b, sizeof b, "dangling");
        CHECK(link_to("made", b) == 0);
        CHECK(kova_native_os_open(NULL, REF(in_dir(c, sizeof c, "dangling/")), 1, 0666, &read_kind, here) == -8);
        CHECK(kova_native_os_remove(REF(text(b)), here) == 0);
        CHECK(link_to("made/", b) == 0);
        CHECK(kova_native_os_open(NULL, REF(text(b)), 1, 0666, &read_kind, here) == -8);
        CHECK(kova_native_os_remove(REF(text(b)), here) == 0);
        CHECK(stat_kind(in_dir(c, sizeof c, "made"), &size, &mode, &seconds) == 105);
        // A link to nothing with no slash makes its target, relative to the link's directory or
        // absolute, and through a chain of links, but not as a new file only (7), which makes
        // nothing; a link to a directory is a directory (8); a target under nothing is nothing (5),
        // under a file not a directory (9); a link to itself is a link too many.
        char absolute[600];
        const kova_string target = in_dir(absolute, sizeof absolute, "made");
        const struct { const char *target; uint8_t how; int32_t want; } through[] = {
            {"made", 1, 0}, {"made", 2, 0}, {"made", 5, 0}, {absolute, 1, 0}, {"chain", 1, 0},
            {"made", 3, -7}, {".", 1, -8}, {dir, 2, -8}, {"missing/made", 1, -5}, {"file/made", 1, -9},
            {"dangling", 1, -LINKS_TOO_MANY},
        };
        in_dir(c, sizeof c, "chain");
        CHECK(link_to("made", c) == 0);
        for (size_t i = 0; i < sizeof through / sizeof through[0]; i++) {
            CHECK(link_to(through[i].target, b) == 0);
            fd = kova_native_os_open(NULL, REF(text(b)), through[i].how, 0666, &read_kind, here);
            CHECK(through[i].want == 0 ? fd >= 3 : fd == through[i].want);
            if (fd >= 3) kova_os_close(NULL, fd, here);
            CHECK(stat_kind(target, &size, &mode, &seconds) == (through[i].want == 0 ? 1 : 105));
            if (through[i].want == 0) CHECK(kova_native_os_remove(&target, here) == 0);
            CHECK(kova_native_os_remove(REF(text(b)), here) == 0);
        }
        CHECK(kova_native_os_remove(REF(text(c)), here) == 0);
    }
    // Directories: one already there is made, a file in the way exists (7), and one with
    // entries isn't empty (16).
    const kova_string sub = in_dir(b, sizeof b, "sub");
    CHECK(kova_native_os_mkdir(&sub, 0777, here) == 0);
    CHECK(kova_native_os_mkdir(&sub, 0777, here) == 0);
    CHECK(kova_native_os_mkdir(&file, 0777, here) == 7);
    fd = kova_native_os_open(NULL, REF(in_dir(c, sizeof c, "sub/inner")), 1, 0666, &read_kind, here);
    CHECK(fd >= 3);
    kova_os_close(NULL, fd, here);
    CHECK(kova_native_os_remove(&sub, here) == 16);
    // A directory's names are synced; a file is no directory (9), and nothing there is 5.
    CHECK(kova_native_os_sync_dir(&sub, here) == 0);
    CHECK(kova_native_os_sync_dir(&file, here) == 9);
    CHECK(kova_native_os_sync_dir(REF(in_dir(c, sizeof c, "missing")), here) == 5);
    // A last name followed by a slash names a directory, and a link with the name is never
    // followed: it is made already where anything has the name (7); a link there to an empty
    // directory isn't removed or renamed, nor is the directory (9), and a file isn't renamed to
    // a name followed by a slash (9), nor a directory onto the link (9); a dangling one isn't
    // followed to make its target (7). A directory followed by a slash is renamed and removed.
    // A last name `..` is a directory with entries (16), and an empty target names nothing (5).
    char d[600];
    CHECK(kova_native_os_mkdir(REF(in_dir(c, sizeof c, "file/")), 0777, here) == 7);
    CHECK(kova_native_os_symlink(REF(text("sub")), REF(in_dir(c, sizeof c, "file/")), here) == 7);
    CHECK(kova_native_os_mkdir(REF(in_dir(c, sizeof c, "sub/empty")), 0777, here) == 0);
    if (links) {
        in_dir(c, sizeof c, "to_empty");
        CHECK(link_to("sub/empty", c) == 0);
        CHECK(kova_native_os_remove(REF(in_dir(c, sizeof c, "to_empty/")), here) == 9);
        CHECK(kova_native_os_rename(REF(in_dir(c, sizeof c, "to_empty/")), REF(in_dir(d, sizeof d, "moved")), here) == 9);
        CHECK(stat_kind(in_dir(c, sizeof c, "sub/empty"), &size, &mode, &seconds) == 2);
    }
    CHECK(kova_native_os_rename(&file, REF(in_dir(c, sizeof c, "missing/")), here) == 9);
    CHECK(kova_native_os_mkdir(REF(in_dir(c, sizeof c, "sub/other")), 0777, here) == 0);
    if (links) CHECK(kova_native_os_rename(REF(in_dir(c, sizeof c, "sub/other")), REF(in_dir(d, sizeof d, "to_empty/")), here) == 9);
    CHECK(stat_kind(in_dir(c, sizeof c, "sub/empty"), &size, &mode, &seconds) == 2);
    CHECK(kova_native_os_rename(REF(in_dir(c, sizeof c, "sub/other/")), REF(in_dir(d, sizeof d, "sub/again/")), here) == 0);
    CHECK(kova_native_os_remove(REF(in_dir(c, sizeof c, "sub/again//")), here) == 0);
    CHECK(stat_kind(in_dir(c, sizeof c, "sub/again"), &size, &mode, &seconds) == 105);
    if (links) {
        in_dir(c, sizeof c, "dangling");
        CHECK(link_to("sub/made", c) == 0);
        CHECK(kova_native_os_mkdir(REF(in_dir(c, sizeof c, "dangling/")), 0777, here) == 7);
        CHECK(stat_kind(in_dir(c, sizeof c, "sub/made"), &size, &mode, &seconds) == 105);
        CHECK(kova_native_os_remove(REF(in_dir(c, sizeof c, "dangling")), here) == 0);
        CHECK(kova_native_os_remove(REF(in_dir(c, sizeof c, "to_empty")), here) == 0);
    }
    CHECK(kova_native_os_remove(REF(in_dir(c, sizeof c, "sub/empty/..")), here) == 16);
    CHECK(kova_native_os_symlink(REF(text("")), REF(in_dir(c, sizeof c, "nothing")), here) == 5);
    CHECK(kova_native_os_remove_tree(&sub, here) == 0);
    CHECK(stat_kind(sub, &size, &mode, &seconds) == 105);
    // Rename, then permission denied (6) to a file no one may write, where the user isn't the superuser.
    const kova_string moved = in_dir(c, sizeof c, "moved");
    CHECK(kova_native_os_rename(&file, &moved, here) == 0);
    CHECK(stat_kind(file, &size, &mode, &seconds) == 105);
    CHECK(kova_native_os_chmod(&moved, 0, here) == 0);
    if (!superuser()) CHECK(kova_native_os_open(NULL, &moved, 2, 0666, &read_kind, here) == -6);
#ifndef KOVA_TEST_SYSTEM
    if (!superuser()) CHECK(kova_native_os_open(NULL, &moved, 0, 0666, &read_kind, here) == -6);
    // A descriptor's file, opened anew through `kova_sys_fd_dir`: at its start and read-only,
    // and given a name of its own.
    const char *fds = kova_sys_fd_dir();
    if (fds != NULL) {
        CHECK(fds[0] == '/');
        fd = kova_native_os_open(NULL, REF(in_dir(b, sizeof b, "named")), 3, 0666, &read_kind, here);
        CHECK(fd >= 3);
        CHECK(kova_native_os_file_write_ref(NULL, &fd, BYTES("abc", 3), here) == 0);
        char self[64];
        CHECK((size_t)snprintf(self, sizeof self, "%s/%d", fds, fd) < sizeof self);
        const int again = open(self, O_RDONLY | O_CLOEXEC);
        CHECK(again >= 0);
        char back[4] = {0};
        CHECK(read(again, back, sizeof back) == 3 && memcmp(back, "abc", 3) == 0);
        CHECK(write(again, "d", 1) < 0);
        close(again);
        const kova_string linked = in_dir(c, sizeof c, "linked");
        CHECK(linkat(AT_FDCWD, self, AT_FDCWD, c, AT_SYMLINK_FOLLOW) == 0);
        bool one = false;
        CHECK(kova_native_os_same_file(REF(text(b)), &linked, &one, here) == 0 && one);
        kova_os_close(NULL, fd, here);
    }
#endif
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

#ifdef KOVA_TEST_FILES
#include KOVA_TEST_FILES
#endif
#ifdef KOVA_TEST_STREAMS
#include KOVA_TEST_STREAMS
#endif
#ifdef KOVA_TEST_PROCESSES
#include KOVA_TEST_PROCESSES
#endif

// ── Failures ────────────────────────────────────────────────────────────────────────────────
static void test_failures(void) {
    static const char *const words[] = {
        [1] = "no space left on the device",
        [2] = "the stream is not open",
        [3] = "the device failed",
        [4] = "the system call failed",
        [5] = "no such file or directory",
        [6] = "permission denied",
        [7] = "the file already exists",
        [8] = "it is a directory",
        [9] = "a part of the path is not a directory",
        [16] = "the directory is not empty",
    };
    for (size_t i = 0; i < sizeof system_failures / sizeof *system_failures; i++) {
        const uint8_t code = kova_os_failure(system_failures[i].error);
        CHECK(code == system_failures[i].code);
        CHECK(strcmp(kova_failure_text(code), words[code]) == 0);
    }
    errno = ENOENT;
    const struct kova_sys_c_error kept = kova_sys_c_error();
    errno = EIO;
    kova_sys_c_error_restore(kept);
    CHECK(errno == ENOENT);
}

// ── Last words ──────────────────────────────────────────────────────────────────────────────
static bool say(const char *a, const char *b, const char *c, uint64_t *until) {
    struct kova_sys_part parts[] = {kova_diag_text(a), kova_diag_text(b), kova_diag_text(c)};
    return kova_sys_stderr(parts, 3, until);
}

// A megabyte, which no pipe holds, in two parts with an empty one between.
enum { LONG_TEXT = 1 << 20 };
static char long_text[LONG_TEXT + 1];

struct slow_reader {
    int fd;
    size_t got;
    bool same;
};

static void *slow_reader_main(void *p) {
    struct slow_reader *r = p;
    static char buf[1 << 16];
    pause_ms(50);
    for (size_t n; (n = pipe_read(r->fd, buf, sizeof buf)) != 0;) {
        r->same = r->same && n <= LONG_TEXT - r->got && memcmp(buf, long_text + r->got, n) == 0;
        r->got += n;
    }
    return NULL;
}

static void *panic_main(void *reason) {
    kova_panic(reason, "there");
}

// A panic met as another is printed: once, or, for `again`, each time.
static bool again;

static void panic_nested(void) {
    if (!again) kova_panic_first = NULL;
    kova_panic("nested", "there");
}

static void slow_message(int ends[2]) {
    uint64_t until = 0;
    // Full until a slow reader takes it: written on from the middle of a part, whole, in order.
    for (size_t i = 0; i < LONG_TEXT; i++) long_text[i] = (char)('a' + (i ^ i >> 8) % 26);
    struct slow_reader reader = {.fd = ends[0], .same = true};
    pthread_t id;
    CHECK(pthread_create(&id, NULL, slow_reader_main, &reader) == 0);
    struct kova_sys_part parts[] = {{long_text, LONG_TEXT / 3}, {NULL, 0}, {long_text + LONG_TEXT / 3, LONG_TEXT - LONG_TEXT / 3}};
#ifndef KOVA_TEST_SYSTEM
    // This checks resuming partial writes, not whether two threads can move a megabyte in a
    // second. Let the child's alarm bound it. last_words_unread checks the actual message budget.
    kova_stderr_left(&until);
    until += TEST_SECONDS * 1000;
#endif
    int saved = stderr_to(ends[1]);
    bool said = kova_sys_stderr(parts, 3, &until);
    stderr_back(saved);
    pipe_close(ends[1]);
    CHECK(pthread_join(id, NULL) == 0);
    CHECK(said && reader.same && reader.got == LONG_TEXT);
    pipe_close(ends[0]);
}

static void test_last_words(void) {
    int ends[2];
    char got[4096];
    uint64_t until = 0;
    pipe_new(ends);
    int saved = stderr_to(ends[1]);
    bool said = say("one ", "", "two\n", &until) && say("", "", "", &until) && say("", "three\n", "", &until);
    stderr_back(saved);
    pipe_close(ends[1]);
    CHECK(said && until == 0);
    size_t n = 0;
    for (size_t k; (k = pipe_read(ends[0], got + n, sizeof got - n)) != 0;) n += k;
    CHECK(n == 14 && memcmp(got, "one two\nthree\n", 14) == 0);
    pipe_close(ends[0]);

    // No reader, and closed: no more to wait for.
    pipe_new(ends);
    pipe_close(ends[0]);
    saved = stderr_to(ends[1]);
    said = say("lost", "", "", &until);
    stderr_back(saved);
    CHECK(!said && until == 0);
    pipe_close(ends[1]);
    saved = stderr_to(-1);
    said = say("lost", "", "", &until);
    stderr_back(saved);
    CHECK(!said && until == 0);

    pipe_new(ends);
    slow_message(ends);
#ifndef KOVA_TEST_SYSTEM
    CHECK(kova_sys_pipe(ends) == 0);
    slow_message(ends);
#endif
}

#ifndef KOVA_TEST_SYSTEM
// Full, and nobody reads: given up after a second, which the message's next call has spent.
static void test_last_words_unread(void) {
    int ends[2];
    char got[4096];
    uint64_t until = 0;
    pipe_new(ends);
    memset(got, '~', sizeof got);
    while (write(ends[1], got, sizeof got) > 0 || write(ends[1], got, 1) > 0) {
    }
    const uint64_t start = kova_sys_monotonic();
    int saved = stderr_to(ends[1]);
    bool said = say("lost", "", "", &until);
    const uint64_t middle = kova_sys_monotonic();
    said = say("lost", "", "", &until) || said;
    stderr_back(saved);
    const uint64_t stop = kova_sys_monotonic();
    CHECK(!said);
    CHECK(middle - start >= 900 * (uint64_t)MS && middle - start < 10000 * (uint64_t)MS);
    CHECK(stop - middle < 900 * (uint64_t)MS);
    CHECK((fcntl(ends[1], F_GETFL) & O_NONBLOCK) != 0);

    // The child inherits the same full pipe, now blocking. No reader helps it, even at exit.
    CHECK(fcntl(ends[1], F_SETFL, 0) == 0);
    const pid_t pid = fork();
    if (pid == 0) {
        alarm(4);
        if (dup2(ends[1], STDERR_FILENO) < 0) _exit(99);
#ifdef KOVA_TEST_QEMU
        // qemu itself writes an unbounded SIGABRT diagnostic to this same full pipe.
        uint64_t deadline = 0;
        _exit(say("panic: ", "nobody hears it", " at there\n", &deadline) ? 99 : 0);
#else
        kova_panic("nobody hears it", "there");
#endif
    }
    pause_ms(100);
    CHECK(!nonblocking(ends[1]));
    int status = 0;
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid);
#ifdef KOVA_TEST_QEMU
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
#else
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT);
#endif
    const uint64_t took = kova_sys_monotonic() - stop;
    CHECK(took >= 900 * MS && took < 10000 * (uint64_t)MS);  // the child's alarm is the limit
    CHECK(!nonblocking(ends[1]));
    pipe_close(ends[0]);
    pipe_close(ends[1]);
}
#endif

// A panic does not unwind a lock or join its waiters: the whole process
// must end even with another caller asleep on the holder's mutex.
static void *panic_waiter(void *arg) {
    kova_mutex_lock(arg, here);
    kova_panic("waiter entered", here);
}

static void panic_holder_main(const char *reason) {
    struct kova_mutex m = {0};
    kova_mutex_lock(&m, here);
    pthread_t thread;
    if (pthread_create(&thread, NULL, panic_waiter, &m) != 0) return;
    while (__atomic_load_n(&m.state, __ATOMIC_RELAXED) != 2) pause_ms(1);
    kova_panic(reason, "there");
}

static void panic_twice_main(const char *note) {
    kova_panic_path = note;
    pthread_t other;
    if (pthread_create(&other, NULL, panic_main, "other") == 0) panic_main("this one");
}

static void panic_nested_main(const char *how) {
    again = how[0] == 'a';
    kova_panic_first = panic_nested;
    kova_panic("outer", "there");
}

#ifndef KOVA_TEST_SYSTEM
// A fault can arrive with the program's own alarm blocked and already pending.
// It must not end the panic before the reader gets even the first line.
static void panic_alarm_main(const char *reason) {
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGALRM);
    if (pthread_sigmask(SIG_BLOCK, &mask, NULL) || raise(SIGALRM)) _exit(99);
    kova_panic(reason, "there");
}
#endif

static void test_panics(void) {
    // An unaligned release record at the very end of its section. The distance and the
    // column take two bytes, the greatest line five, and the last byte is the greatest that ends a number.
    static const unsigned char places[] = {
        'f', 0, [129] = 0xff, 0x81, 1, 0xff, 0xff, 0xff, 0xff, 15, 0xff, 127,
    };
    const char *at = (const char *)places + 129;
    char digits[KOVA_POSITION_BYTES];
    const struct kova_sys_part pos = kova_position(&at, digits);
    const char want[] = ":4294967295:16383";
    CHECK(at == (const char *)places && pos.n == sizeof want - 1 && memcmp(pos.p, want, pos.n) == 0);

    char root[512], note[600], none[600], got[4096];
#ifndef KOVA_TEST_SYSTEM
    CHECK(in_child(panic_alarm_main, "pending", got, sizeof got) == CHILD_ABORTED);
    CHECK(strncmp(got, "panic: pending at there\n", 24) == 0);
#endif
    folder_new(root, sizeof root);
    snprintf(note, sizeof note, "%s/note", root);
    snprintf(none, sizeof none, "%s/none/note", root);
    // The note takes the place of what the file held; one that can't be made is no failure.
    kova_sys_note(note, kova_diag_text("a longer note"));
    kova_sys_note(note, kova_diag_bytes("a note!", 6));
    kova_sys_note(none, kova_diag_text("a note"));
    CHECK(file_holds(note, got, sizeof got) && strcmp(got, "a note") == 0);
    CHECK(!file_holds(none, got, sizeof got));

    CHECK(in_child(panic_holder_main, "holder", got, sizeof got) == CHILD_ABORTED);
    CHECK(strncmp(got, "panic: holder at there\n", 23) == 0);

    // Two threads panic at once: one speaks, its note the same, and the process ends as an abort.
    CHECK(in_child(panic_twice_main, note, got, sizeof got) == CHILD_ABORTED);
    const char *reason = strncmp(got, "panic: other at there\n", 22) == 0 ? "other" : "this one";
    char line[64];
    const size_t size = (size_t)snprintf(line, sizeof line, "panic: %s at there\n", reason);
    CHECK(strncmp(got, line, size) == 0 && strstr(got + size, "panic: ") == NULL);
    CHECK(file_holds(note, got, sizeof got) && strcmp(got, reason) == 0);
    CHECK(remove(note) == 0);
    folder_drop(root);

    // A thread that panics as it prints its panic waits for no other: the second is printed, and
    // a third ends the process.
    CHECK(in_child(panic_nested_main, "once", got, sizeof got) == CHILD_ABORTED);
    CHECK(strncmp(got, "panic: nested at there\n", 23) == 0 && strstr(got + 23, "panic: ") == NULL);
    CHECK(in_child(panic_nested_main, "again", got, sizeof got) == CHILD_ABORTED);
#ifdef KOVA_TEST_QEMU
    // qemu-user can append its own diagnostic even when the child disabled core dumps.
    if (strcmp(got, "qemu: uncaught target signal 6 (Aborted) - core dumped\n") == 0) {
        printf("panics: only qemu's SIGABRT diagnostic on stderr\n");
        got[0] = 0;
    }
#endif
    CHECK(got[0] == 0);
}

#ifndef KOVA_TEST_SYSTEM
// ── Pipes and anonymous files ───────────────────────────────────────────────────────────────
static void test_pipes(void) {
    int ends[2];
    CHECK(kova_sys_pipe(ends) == 0);
    CHECK(cloexec(ends[0]) && cloexec(ends[1]));
    CHECK(write(ends[1], "ab", 2) == 2);
    char got[2] = {0};
    CHECK(read(ends[0], got, 2) == 2 && got[0] == 'a' && got[1] == 'b');
    close(ends[0]);
    close(ends[1]);
    const int fd = kova_sys_anon_file();
    if (fd < 0) return;
    CHECK(cloexec(fd));
    CHECK(write(fd, "abc", 3) == 3);
    kova_sys_anon_file_seal(fd);
    // Read-only for good.
    CHECK(write(fd, "d", 1) < 0);
    char back[3] = {0};
    CHECK(pread(fd, back, 3, 0) == 3 && memcmp(back, "abc", 3) == 0);
    close(fd);
}

// ── A pipe read with a stop ─────────────────────────────────────────────────────────────────
// Readiness reserves no bytes: another reader of a pipe can take those that ended a wait for
// them. What it leaves, a pipe with no bytes and a writer, must not hold a read past its stop.
// A deadline's can end it on every OS; where `kova_sys_pipe_stoppable` says a request's can,
// one made 100 ms in does too.
struct pipe_cancel {
    struct kova_stop *stop;
    int done;
};

static void *pipe_cancel_later(void *p) {
    struct pipe_cancel *c = p;
    if (!readable(c->done, 100)) kova_stop_cancel(c->stop, KOVA_CANCELLED, NULL);
    return NULL;
}

static void pipe_read_stop(bool cancel) {
    int ends[2], done[2];
    CHECK(pipe(ends) == 0 && pipe(done) == 0);
    const uint64_t start = kova_sys_monotonic();
    struct kova_stop stop = {.until = cancel ? UINT64_MAX : start + 100 * MS, .due = KOVA_TIMED_OUT};
    CHECK(cancel || kova_sys_pipe_stoppable(&stop));
    if (kova_sys_pipe_stoppable(&stop)) {
        struct pipe_cancel c = {&stop, done[0]};
        pthread_t canceller;
        if (cancel) CHECK(pthread_create(&canceller, NULL, pipe_cancel_later, &c) == 0);
        // The caller waits again after a read that ends without bytes or a reason.
        char byte;
        uint8_t stopped = 0;
        ssize_t n;
        do {
            n = kova_sys_pipe_read(ends[0], &byte, 1, &stop, &stopped);
            if (n < 0 && stopped == 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
                stopped = (uint8_t)kova_wait_on(&(struct kova_sys_ready){ends[0], POLLIN}, 1, &stop, here);
                continue;
            }
            break;
        } while (stopped == 0 && kova_sys_monotonic() - start < 10000 * MS);
        CHECK(n < 0 && stopped == (cancel ? KOVA_CANCELLED : KOVA_TIMED_OUT));
        // Due after 100 ms; the rest is for a loaded machine.
        CHECK(kova_sys_monotonic() - start < 5000 * MS);
        CHECK(!nonblocking(ends[0]));
        CHECK(write(done[1], "x", 1) == 1);
        if (cancel) CHECK(pthread_join(canceller, NULL) == 0);
    }
    close(ends[0]);
    close(ends[1]);
    close(done[0]);
    close(done[1]);
}

static void test_pipe_stops(void) {
    // A signal at its default can carry the flags of a handler a parent had: a .NET parent's
    // SIGURG leaves `SA_SIGINFO | SA_RESTART` behind through `exec` on macOS. It is still the
    // default, so a runtime that signals the read can take it. Set before the process's first
    // stoppable pipe read, which looks once.
    struct sigaction inherited = {.sa_handler = SIG_DFL, .sa_flags = SA_SIGINFO | SA_RESTART};
    sigemptyset(&inherited.sa_mask);
    CHECK(sigaction(SIGURG, &inherited, NULL) == 0);
    pipe_read_stop(false);
    pipe_read_stop(true);
}

// ── Processes ───────────────────────────────────────────────────────────────────────────────
#ifndef KOVA_ABSENT_PROCESS
// A child of `sh -c script`, its standard output captured, its standard input the descriptor
// `in` of this program, or the null device for -1.
static void *start_sh_from(const char *script, int in) {
    kova_string path = {0};
    CHECK(kova_native_os_process_find_ref(NULL, REF(text("sh")), STRINGS(NULL, 0), STRINGS(NULL, 0), &path, here) == 0);
    if (path.len == 0) return NULL;
    CHECK(path.ptr[0] == '/');
    const kova_string args[] = {text("-c"), text(script)};
    uint8_t failure = 0;
    void *child = kova_native_os_process_start_ref(NULL, &path, STRINGS(args, 2), STRINGS(NULL, 0), STRINGS(NULL, 0), false, REF((kova_string){0}), false, in < 0 ? 0 : 2, in, BYTES(NULL, 0), -3, -1, &failure, here);
    CHECK(failure == 0 && child != NULL);
    kova_drop_string(&path);
    return child;
}

static void *start_sh(const char *script) {
    return start_sh_from(script, -1);
}

#ifdef KOVA_SYS_FORK_EXEC
static void test_fork_exec(void) {
    // A failed chdir or exec must not look like a successful start and exit 127.
    const int nulls[] = {-1, -1, -1};
    char *argv[] = {"sh", "-c", "test \"$PWD\" = / && exit 127", NULL};
    kova_string shell = {0};
    CHECK(kova_native_os_process_find_ref(NULL, REF(text("sh")), STRINGS(NULL, 0), STRINGS(NULL, 0), &shell, here) == 0);
    CHECK(shell.len != 0);
    if (shell.len == 0) return;
    pid_t pid;
    const char *path = (const char *)shell.ptr;
    CHECK(kova_sys_spawn(&pid, path, argv, environ, "/no-such-directory", false, nulls) == ENOENT);
    CHECK(kova_sys_spawn(&pid, "/no-such-file", argv, environ, NULL, false, nulls) == ENOENT);
    int status;
    CHECK(kova_sys_spawn(&pid, path, argv, environ, "/", true, nulls) == 0 &&
          waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 127);
    // Even a descriptor the host opened without CLOEXEC must stay out of the child.
    // Its mask starts empty, but an ignored signal stays ignored.
    int saved[3];
    for (int i = 0; i < 3; i++) saved[i] = fcntl(i, F_DUPFD_CLOEXEC, 3);
    const int extra = fcntl(saved[1], F_DUPFD, 100);
    CHECK(extra >= 100);
    char script[128];
    snprintf(script, sizeof script, "test ! -e /proc/self/fd/%d && kill -USR1 $$ && kill -USR2 $$", extra);
    argv[2] = script;
    sigset_t block, before, after;
    sigemptyset(&block);
    sigaddset(&block, SIGUSR2);
    CHECK(pthread_sigmask(SIG_BLOCK, &block, &before) == 0);
    CHECK(signal(SIGUSR1, SIG_IGN) != SIG_ERR);
    CHECK(signal(SIGUSR2, on_alarm) != SIG_ERR);
    for (int i = 0; i < 3; i++) close(i);
    const int failed = kova_sys_spawn(&pid, "/no-such-file", argv, environ, NULL, false, nulls);
    const int started = kova_sys_spawn(&pid, path, argv, environ, NULL, false, nulls);
    for (int i = 0; i < 3; i++) {
        if (saved[i] < 0) continue;
        dup2(saved[i], i);
        close(saved[i]);
    }
    close(extra);
    CHECK(pthread_sigmask(SIG_SETMASK, &before, &after) == 0 && sigismember(&after, SIGUSR2));
    CHECK(failed == ENOENT);
    CHECK(started == 0 && waitpid(pid, &status, 0) == pid && WIFSIGNALED(status) && WTERMSIG(status) == SIGUSR2);
    kova_drop_string(&shell);
    CHECK(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD);
}
#endif

static void test_processes(void) {
#ifdef KOVA_SYS_FORK_EXEC
    test_fork_exec();
#endif
    void *child = start_sh("echo out; exit 3");
    if (child != NULL) {
        uint32_t code = 0;
        uint8_t signal_number = 0;
        kova_string out = {0}, err = {0};
        CHECK(kova_os_process_output(NULL, NULL, child, &code, &signal_number, &out, &err, here) == 0);
        CHECK(code == 3 && signal_number == 0);
        CHECK(same(out, "out\n"));
        kova_drop_string(&out);
        kova_drop_string(&err);
        kova_os_child_drop(NULL, child, here);
    }
    child = start_sh("exec sleep 30");
    if (child != NULL) {
        const uint8_t terminate = kova_os_signal_number(1, here);
        CHECK(kova_os_child_pid(NULL, child, here) > 0);
        CHECK(kova_os_child_signal(NULL, child, terminate, here) == 0);
        uint32_t code = 7;
        uint8_t signal_number = 0;
        CHECK(kova_os_child_wait(NULL, NULL, &child, &code, &signal_number, here) == 0);
        CHECK(code == 0 && signal_number == terminate);
        kova_os_child_drop(NULL, child, here);
    }
    kova_string none = {0};
    CHECK(kova_native_os_process_find_ref(NULL, REF(text("no-such-program-anywhere")), STRINGS(NULL, 0), STRINGS(NULL, 0), &none, here) == KOVA_UNKNOWN_PROGRAM);
    // A child given this program's standard input as its own starts, open or closed here.
    for (int closed = 0; closed < 2; closed++) {
        const int saved = closed ? fcntl(0, F_DUPFD_CLOEXEC, 3) : -1;
        if (closed) close(0);
        child = start_sh_from("exit 0", 0);
        if (closed && saved >= 0) {
            dup2(saved, 0);
            close(saved);
        }
        if (child == NULL) continue;
        uint32_t code = 7;
        uint8_t signal_number = 0;
        CHECK(kova_os_child_wait(NULL, NULL, &child, &code, &signal_number, here) == 0);
        CHECK(code == 0 && signal_number == 0);
        kova_os_child_drop(NULL, child, here);
    }
#if defined(POSIX_SPAWN_CLOEXEC_DEFAULT) && !defined(KOVA_SYS_FORK_EXEC)
    // Where the system closes in a child every descriptor it isn't given, it does so for one
    // without close-on-exec too.
    int open_here[2];
    CHECK(pipe(open_here) == 0);
    char script[64];
    snprintf(script, sizeof script, "if true >&%d; then echo open; else echo closed; fi", open_here[1]);
    child = start_sh(script);
    if (child != NULL) {
        uint32_t code = 0;
        uint8_t signal_number = 0;
        kova_string out = {0}, err = {0};
        CHECK(kova_os_process_output(NULL, NULL, child, &code, &signal_number, &out, &err, here) == 0);
        CHECK(same(out, "closed\n"));
        kova_drop_string(&out);
        kova_drop_string(&err);
        kova_os_child_drop(NULL, child, here);
    }
    close(open_here[0]);
    close(open_here[1]);
#endif
}

// This program's own file (`kova_sys_executable`, through `os::process_executable`): absolute,
// every link resolved, the file `argv[0]` names.
static void test_executable(const char *argv0) {
    kova_string path = {0};
    CHECK(kova_os_process_executable(NULL, &path, here) == 0);
    if (path.len == 0) return;
    CHECK(path.ptr[0] == '/' && path.ptr[path.len] == 0);
    char *resolved = realpath((const char *)path.ptr, NULL);
    CHECK(resolved != NULL && same(path, resolved));
    free(resolved);
    bool one = false;
    CHECK(kova_native_os_same_file(&path, REF(text(argv0)), &one, here) == 0 && one);
    // Run by a link that names another file by the time it asks (`relinked`, in the child).
    char link[PATH_MAX];
    snprintf(link, sizeof link, "%s.link", (const char *)path.ptr);
    unlink(link);
    CHECK(symlink((const char *)path.ptr, link) == 0);
    fflush(stderr);
    const pid_t pid = fork();
    if (pid == 0) {
        execl(link, link, "relinked", (const char *)path.ptr, (char *)NULL);
        _exit(errno == ENOEXEC ? 0 : 1);  // another processor's program, which only the emulator runs
    }
    int status = 0;
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    unlink(link);
    kova_drop_string(&path);
}

static int relinked(const char *link, const char *file) {
    kova_string path = {0};
    const bool kept = unlink(link) == 0 && symlink("/bin/sh", link) == 0 &&
                      kova_os_process_executable(NULL, &path, here) == 0 && same(path, file);
    kova_drop_string(&path);
    return kept ? 0 : 1;
}
#endif

// ── The controlling terminal ────────────────────────────────────────────────────────────────
#ifndef KOVA_ABSENT_TTY
// POSIX's, which a C library may declare only for a newer X/Open than the runtime asks for.
int posix_openpt(int flags);
int grantpt(int fd);
int unlockpt(int fd);
char *ptsname(int fd);

// Whether the terminal's descriptor `fd` is one `poll` waits on: readable once a line is typed
// at the pseudo-terminal's other side, `master`. Reads the line.
static bool tty_waits(int fd, int master) {
    if (write(master, "x\n", 2) != 2 || !readable(fd, 5000)) return false;
    char line[8];
    return read(fd, line, sizeof line) > 0;
}

// In a session of its own, on a pseudo-terminal: the terminal opens as a descriptor `poll` waits
// on, or not at all. So too where its device's name can't be opened, as after `su` to another
// user, whose device is the login's: then from a standard stream open on it, else not at all.
static void tty_session(int master, const char *name) {
    CHECK(setsid() > 0);
    const int slave = open(name, O_RDWR | O_NOCTTY);
    CHECK(slave >= 0 && ioctl(slave, TIOCSCTTY, 0) == 0);
    // No echo: macOS's last close of the terminal waits for output that nobody reads.
    struct termios mode;
    CHECK(tcgetattr(slave, &mode) == 0);
    mode.c_lflag &= ~(tcflag_t)ECHO;
    CHECK(tcsetattr(slave, TCSANOW, &mode) == 0);
    int fd = kova_sys_tty_open();
    CHECK(fd >= 0 && cloexec(fd) && tty_waits(fd, master));
    if (fd >= 0) close(fd);
    struct stat st;
    CHECK(stat(name, &st) == 0);
    // A sandbox can forbid changing the terminal even to its creator.
    const bool changed = chmod(name, 0) == 0;
#ifdef KOVA_TEST_ANDROID
    CHECK(changed || errno == EACCES || errno == EPERM);
#else
    CHECK(changed);
#endif
    fd = kova_sys_tty_open();
    CHECK(fd < 0 || tty_waits(fd, master));
    if (fd >= 0) close(fd);
    CHECK(dup2(slave, 0) == 0);
    fd = kova_sys_tty_open();
    CHECK(fd > 2 && cloexec(fd) && tty_waits(fd, master));
    if (fd >= 0) close(fd);
    if (changed) CHECK(chmod(name, st.st_mode & 07777) == 0);
}

static void test_terminal(void) {
    const int master = posix_openpt(O_RDWR | O_NOCTTY);
    CHECK(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0);
    const char *name = master >= 0 ? ptsname(master) : NULL;
    CHECK(name != NULL);
    if (name == NULL) return;
    fflush(stderr);
    const pid_t pid = fork();
    if (pid == 0) {
        tty_session(master, name);
        _exit(failures != 0);
    }
    CHECK(pid > 0);
    int status = 0;
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    close(master);
}
#endif
#endif

// ── The HTTP disconnect watcher ─────────────────────────────────────────────────────────────
// Two ends of a connection of this machine, by the runtime's own calls.
static void net_pair(void *ends[2]) {
    void *l;
    char at[32];
    CHECK(kova_native_os_net_listen(NULL, NULL, REF(text("127.0.0.1:0")), &l, here) == 0);
    snprintf(at, sizeof at, "127.0.0.1:%u", (unsigned)kova_os_net_port(l, here));
    CHECK(kova_native_os_net_connect(NULL, NULL, REF(text(at)), &ends[0], here) == 0);
    CHECK(kova_os_net_accept(NULL, NULL, &l, &ends[1], here) == 0);
    kova_os_net_drop(l, 0, here);
}

static void test_hangup(void) {
    void *ends[2];
    net_pair(ends);
    void *gone = kova_os_stop_new(here);
    kova_os_net_watch(NULL, ends[0], gone, here);
    // Bytes the peer sends, left unread, are not its end.
    CHECK(kova_native_os_net_write_ref(NULL, NULL, ends[1], BYTES("x", 1), here) == 0);
    pause_ms(50);
    CHECK(!kova_os_stop_requested(gone, here));
    // Its end is, behind the unread bytes.
    kova_os_net_drop(ends[1], 2, here);
    for (int tries = 0; tries < 500 && !kova_os_stop_requested(gone, here); tries++) pause_ms(10);
    CHECK(kova_os_stop_requested(gone, here));
    kova_os_net_unwatch(ends[0], here);
    kova_os_stop_drop(gone, here);
    kova_os_net_drop(ends[1], 1, here);
    kova_os_net_drop(ends[0], 2, here);
    kova_os_net_drop(ends[0], 1, here);
    // A reused socket unwatched before anything happens to it.
    net_pair(ends);
    gone = kova_os_stop_new(here);
    kova_os_net_watch(NULL, ends[0], gone, here);
    kova_os_net_unwatch(ends[0], here);
    kova_os_stop_drop(gone, here);
    gone = kova_os_stop_new(here);
    kova_os_net_watch(NULL, ends[0], gone, here);
    kova_os_net_unwatch(ends[0], here);
    kova_os_net_drop(ends[1], 2, here);
    kova_os_net_drop(ends[1], 1, here);
    pause_ms(50);
    CHECK(!kova_os_stop_requested(gone, here));
    // A later handler must see the end even if the watcher already
    // consumed the event while no handler was listening.
    void *again = kova_os_stop_new(here);
    kova_os_net_watch(NULL, ends[0], again, here);
    for (int tries = 0; tries < 500 && !kova_os_stop_requested(again, here); tries++) pause_ms(10);
    CHECK(kova_os_stop_requested(again, here));
    CHECK(!kova_os_stop_requested(gone, here));
    kova_os_net_unwatch(ends[0], here);
    kova_os_stop_drop(again, here);
    kova_os_net_drop(ends[0], 2, here);
    kova_os_net_drop(ends[0], 1, here);
    kova_os_stop_drop(gone, here);
}

#ifdef KOVA_TEST_NET
#include KOVA_TEST_NET
#endif

// ── Addresses ───────────────────────────────────────────────────────────────────────────────
// The runtime takes an address written as numbers just where `inet_pton` does on Linux, for a host of a
// simulated world (`kova_sim_numeric`) and of a redirect. A real connection asks `getaddrinfo`, which also
// takes the short, octal and hexadecimal forms of IPv4, as `127.1`.
static void test_addresses(void) {
    const char *const hosts[] = {
        "0.0.0.0", "127.0.0.1", "255.255.255.255", "256.0.0.1", "1.2.3", "1.2.3.4.5", "1.2.3.", "1.2.3.0",
        "1.2.3.4 ", "0x1.2.3.4", "", "localhost", "::", "::1", "1::", "1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7::", "::2:3:4:5:6:7:8",
        "1:2:3:4:5:6:7::8", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "1::2::3", ":::", ":1", "1:", "FFFF::abcd", "12345::", "g::",
        "::ffff:1.2.3.4", "1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:7:1.2.3.4", "::1.2.3", "::1.2.3.4:5",
    };
    for (size_t i = 0; i < sizeof hosts / sizeof *hosts; i++) {
        unsigned char bytes[16];
        CHECK(kova_net_ipv4(hosts[i]) == (inet_pton(AF_INET, hosts[i], bytes) == 1));
        CHECK(kova_net_ipv6(hosts[i]) == (inet_pton(AF_INET6, hosts[i], bytes) == 1));
    }
    // A zero before a digit, and a zone: some OSes take them, the runtime on none.
    CHECK(!kova_net_ipv4("01.2.3.4") && !kova_net_ipv4("1.2.3.00") && !kova_net_ipv6("::01.2.3.4") && !kova_net_ipv6("fe80::1%lo"));
}

#if !defined(KOVA_TEST_SYSTEM) && !defined(KOVA_ABSENT_SIGNAL)
// ── Signals ─────────────────────────────────────────────────────────────────────────────────
static void test_signals(void) {
    const uint8_t last = kova_os_signal_last(here);
    CHECK(last >= 31 && last <= KOVA_SIGNALS);
    // The C library's own, in the order of `std::Signal`.
    static const int named[] = {
        SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGKILL, SIGABRT, SIGALRM, SIGPIPE, SIGUSR1, SIGUSR2,
        SIGSTOP, SIGTSTP, SIGCONT, SIGWINCH, SIGSEGV, SIGBUS, SIGFPE, SIGILL,
    };
    _Static_assert(sizeof kova_signal_numbers == sizeof named / sizeof *named, "every variant");
    uint64_t seen = 0;
    for (uint8_t i = 0; i < sizeof kova_signal_numbers; i++) {
        const uint8_t n = kova_os_signal_number(i, here);
        CHECK(n == named[i]);
        CHECK(n >= 1 && n <= last && (seen >> (n - 1) & 1) == 0);
        if (n >= 1 && n <= 64) seen |= UINT64_C(1) << (n - 1);
    }
    // A signal of the OS requests the stop that lists it (`std::Stop.on`), `User1`.
    const uint8_t user1 = kova_os_signal_number(8, here);
    void *stop = kova_os_stop_on(NULL, UINT64_C(1) << (user1 - 1), here);
    CHECK(!kova_os_stop_requested(stop, here));
    CHECK(raise(user1) == 0);
    for (int tries = 0; tries < 500 && !kova_os_stop_requested(stop, here); tries++) pause_ms(10);
    CHECK(kova_os_stop_requested(stop, here));
    kova_os_stop_drop(stop, here);
    // A list with one the OS lets no program hold: none of it is held after, and a signal another stop
    // holds already stays held, by that stop alone.
    const int kept = SIGHUP, fresh = SIGINT;
    struct sigaction before, after;
    CHECK(sigaction(fresh, NULL, &before) == 0);
    stop = kova_os_stop_on(NULL, UINT64_C(1) << (kept - 1), here);
    kova_word_lock_take(&kova_signals.lock);
    CHECK(kova_real_signals_hold(UINT64_C(1) << (kept - 1) | UINT64_C(1) << (fresh - 1) | UINT64_C(1) << (SIGKILL - 1), here) == SIGKILL);
    CHECK(kova_signal_holds.count[kept - 1] == 1 && kova_signal_holds.count[fresh - 1] == 0 && kova_signal_holds.count[SIGKILL - 1] == 0);
    kova_word_lock_drop(&kova_signals.lock);
    CHECK(sigaction(fresh, NULL, &after) == 0 && after.sa_handler == before.sa_handler);
    CHECK(raise(kept) == 0);
    for (int tries = 0; tries < 500 && !kova_os_stop_requested(stop, here); tries++) pause_ms(10);
    CHECK(kova_os_stop_requested(stop, here));
    kova_os_stop_drop(stop, here);
    CHECK(kova_signals.first == NULL && kova_signal_holds.count[kept - 1] == 0);
}
#endif

// ── The fiber switch (the epoll backend's) ──────────────────────────────────────────────────
#ifdef KOVA_INTERNAL_IO_EPOLL
#include <fenv.h>

// Fibers in a ring, each switching to the next, many times: every value a fiber holds across a
// switch (in the callee-saved registers, integer and floating-point, at -O2), and its rounding
// mode, must come back as it left them, however many other fibers ran in between.
enum { FIBERS = 64, FIBER_ROUNDS = 1000, FIBER_STACK = 64 << 10 };
static struct kova_fiber_context fiber_main, fiber_context[FIBERS];
static int fibers_started, fiber_rounds, fiber_bad, fiber_bad_entries;
static const int fiber_rounding[4] = {FE_TONEAREST, FE_UPWARD, FE_DOWNWARD, FE_TOWARDZERO};
static struct {
    uint64_t ints[12];
    double floats[8];
} fiber_values[FIBERS];

#define FIBER_INTS(X) X(0) X(1) X(2) X(3) X(4) X(5) X(6) X(7) X(8) X(9) X(10) X(11)
#define FIBER_FLOATS(X) X(0) X(1) X(2) X(3) X(4) X(5) X(6) X(7)
#define FIBER_LOAD_INT(k) const uint64_t i##k = ints[k];
#define FIBER_LOAD_FLOAT(k) const double f##k = floats[k];
#define FIBER_SAME_INT(k) same = same && i##k == ints[k];
#define FIBER_SAME_FLOAT(k) same = same && f##k == floats[k];

// One round of fiber `i`: fresh values, read through `volatile` so that each is loaded once
// before the switch and must survive it, never recomputed after it.
__attribute__((noinline)) static void fiber_round(int i, int round) {
    for (int k = 0; k < 12; k++) fiber_values[i].ints[k] = (uint64_t)(i * FIBER_ROUNDS + round) * 0x9e3779b97f4a7c15u + (uint64_t)k;
    for (int k = 0; k < 8; k++) fiber_values[i].floats[k] = (double)(i * FIBER_ROUNDS + round) + k / 8.0;
    const volatile uint64_t *ints = fiber_values[i].ints;
    const volatile double *floats = fiber_values[i].floats;
    FIBER_INTS(FIBER_LOAD_INT)
    FIBER_FLOATS(FIBER_LOAD_FLOAT)
    kova_fiber_swap(&fiber_context[i], &fiber_context[(i + 1) % FIBERS], false);
    bool same = fegetround() == fiber_rounding[i % 4];
    FIBER_INTS(FIBER_SAME_INT)
    FIBER_FLOATS(FIBER_SAME_FLOAT)
    fiber_bad += !same;
    fiber_rounds++;
}

// Not instrumented, as the epoll backend's entry: AddressSanitizer must hear that the switch to
// a fresh stack has ended before instrumented code runs there.
__attribute__((noreturn)) KOVA_FIBER_NO_SANITIZE static void fiber_entry(void) {
    // Fibers start in ring order: the first by the suite, each next by the one before it.
    const int i = fibers_started++;
#if __has_feature(address_sanitizer)
    // The first learns the bounds of the suite's own stack, which the last switches back to.
    __sanitizer_finish_switch_fiber(NULL, i == 0 ? &fiber_main.bottom : NULL, i == 0 ? &fiber_main.size : NULL);
#endif
    // Entered as by a call, its frame 16-byte aligned, and with nowhere to return to, which ends
    // a frame walk or an unwinder.
    fiber_bad_entries += ((uintptr_t)__builtin_frame_address(0) & 15) != 0 || __builtin_return_address(0) != NULL;
    fesetround(fiber_rounding[i % 4]);
    for (int round = 0; round < FIBER_ROUNDS; round++) fiber_round(i, round);
    // Done: the next fiber finishes its last round, and the last fiber returns to the suite.
    kova_fiber_swap(&fiber_context[i], i + 1 < FIBERS ? &fiber_context[i + 1] : &fiber_main, true);
    abort();
}

static void test_fibers(void) {
    if (!kova_fiber_abi_supported()) {
        printf("os conformance: fiber switch not run (a shadow stack, split stacks or GCC's LeakSanitizer is on)\n");
        return;
    }
    char *stacks = aligned_alloc(64, (size_t)FIBERS * FIBER_STACK);
    CHECK(stacks != NULL);
    if (stacks == NULL) return;
    for (int i = 0; i < FIBERS; i++)
        fiber_context[i] = kova_fiber_enter(stacks + (size_t)i * FIBER_STACK, FIBER_STACK, fiber_entry);
#if __has_feature(thread_sanitizer)
    fiber_main.tsan = __tsan_get_current_fiber();
#endif
    kova_fiber_swap(&fiber_main, &fiber_context[0], false);
#if __has_feature(thread_sanitizer)
    for (int i = 0; i < FIBERS; i++) __tsan_destroy_fiber(fiber_context[i].tsan);
#endif
    CHECK(fibers_started == FIBERS);
    CHECK(fiber_rounds == FIBERS * FIBER_ROUNDS);
    CHECK(fiber_bad == 0);
    CHECK(fiber_bad_entries == 0);
    CHECK(fegetround() == FE_TONEAREST);
    free(stacks);
}
#else
static void test_fibers(void) {
}
#endif

static void check_fixed(kova_string *out, uint64_t bits, int places) {
    double v;
    memcpy(&v, &bits, sizeof v);
    char want[512] = ">";
    int n = isfinite(v) ? snprintf(want + 1, sizeof want - 1, "%.*f", places, v)
                       : snprintf(want + 1, sizeof want - 1, "%s", isnan(v) ? "nan" : v < 0 ? "-inf" : "inf");
    out->len = 0;
    kova_text_putc(out, '>');
    kova_native_fmt_fixed(out, v, places);
    const bool same = n > 0 && (size_t)n < sizeof want - 1 && out->len == (size_t)n + 1 &&
                      memcmp(out->ptr, want, out->len + 1) == 0;
    CHECK(same);
    if (!same) fprintf(stderr, "  %016" PRIx64 " at .%d: got %s; want %s\n", bits, places, out->ptr, want);
}

static void check_fixed_signs(kova_string *out, double v, int places) {
    uint64_t bits;
    memcpy(&bits, &v, sizeof bits);
    check_fixed(out, bits, places);
    check_fixed(out, bits ^ (UINT64_C(1) << 63), places);
}

static void check_fixed_neighbors(kova_string *out, double v, int places) {
    check_fixed_signs(out, nextafter(v, 0.0), places);
    check_fixed_signs(out, v, places);
    check_fixed_signs(out, nextafter(v, INFINITY), places);
}

static void test_fixed(void) {
    kova_string out = {0};
    const double edges[] = {
        0.0, DBL_TRUE_MIN, nextafter(DBL_MIN, 0.0), DBL_MIN, DBL_MAX, INFINITY, NAN,
        2.675, 0.9999, nextafter(0x1p53, 0.0), 0x1p53, nextafter(0x1p53, INFINITY),
        nextafter(0x1p64, 0.0), 0x1p64, nextafter(0x1p128, 0.0), 0x1p128,
    };
    uint64_t random = UINT64_C(0x8afc34e562d19b07);
    const int extra[] = {23, 24, 32, 50, 99, 100};
    for (int i = 0; i < 23 + (int)(sizeof extra / sizeof extra[0]); i++) {
        const int places = i <= 22 ? i : extra[i - 23];
        for (size_t j = 0; j < sizeof edges / sizeof edges[0]; j++) check_fixed_signs(&out, edges[j], places);
        // odd * 2^(-places-1) scales to odd * 5^places / 2: exact ties of both parities.
        for (int odd = 1; odd <= 3; odd += 2) {
            check_fixed_neighbors(&out, ldexp(odd, -places - 1), places);
        }
        if (places <= 22) {
            const double scale = kova_exact_pow10[places];
            check_fixed_neighbors(&out, 0.5 / scale, places); // zero to one unit
            check_fixed_neighbors(&out, 10.0 - 0.5 / scale, places); // carry into a new digit
            // Bracket the last scaled integer that fits in 128 bits. Since 2^128 is
            // exact and the division rounds once, an adjacent float is on each side.
            check_fixed_neighbors(&out, 0x1p128 / scale, places);
            // A full significand with shifts of -127 and -128, then +127 and +128.
            check_fixed_signs(&out, 0x1.fffffffffffffp52 * ldexp(1.0, -127 - places), places);
            check_fixed_signs(&out, 0x1.fffffffffffffp52 * ldexp(1.0, -128 - places), places);
            check_fixed_signs(&out, ldexp(0x1p52, 127 - places), places);
            check_fixed_signs(&out, ldexp(0x1p52, 128 - places), places);
        }
        for (int j = 0; j < 4096; j++) {
            random ^= random << 13;
            random ^= random >> 7;
            random ^= random << 17;
            check_fixed(&out, random, places);
            // Also sample densely around exponents that exercise the integer path.
            const uint64_t exponent = 943 + (random >> 52 & 0xff);
            check_fixed(&out, (random & UINT64_C(0x800fffffffffffff)) | (exponent << 52), places);
        }
    }
    const int modes[] = {FE_DOWNWARD, FE_UPWARD, FE_TOWARDZERO};
    for (size_t i = 0; i < sizeof modes / sizeof modes[0]; i++) {
        CHECK(fesetround(modes[i]) == 0);
        check_fixed(&out, UINT64_C(0x3fc0000000000000), 2); // 0.125
        check_fixed(&out, UINT64_C(0xbfc0000000000000), 2);
        check_fixed(&out, 1, 2);
    }
    CHECK(fesetround(FE_TONEAREST) == 0);
    if (setlocale(LC_NUMERIC, "de_DE.UTF-8")) {
        check_fixed(&out, UINT64_C(0x3ff4000000000000), 2); // 1.25
        check_fixed(&out, UINT64_C(0xffefffffffffffff), 100);
        CHECK(setlocale(LC_NUMERIC, "C") != NULL);
    }
    kova_drop_string(&out);
}

// Try every short length around the growth boundary. Allocate exactly n bytes
// so AddressSanitizer catches overreads.
static void test_append(void) {
    for (size_t n = 0; n <= 40; n++) {
        uint8_t *from = n ? malloc(n) : NULL;
        CHECK(from != NULL || n == 0);
        for (size_t i = 0; i < n; i++) from[i] = (uint8_t)(i + 1);
        for (size_t room = 0; room <= n + 2; room++) {
            kova_string s = {kova_alloc(4 + room, here), 3, 4 + room};
            memset((uint8_t *)s.ptr + 4, 0xff, room);
            memcpy((uint8_t *)s.ptr, "abc", 4);
            const uint8_t *before = s.ptr;
            kova_text_put(&s, from, n);
            CHECK(s.len == 3 + n && s.len < s.cap && s.ptr[s.len] == 0);
            CHECK(memcmp(s.ptr, "abc", 3) == 0 && (n == 0 || memcmp(s.ptr + 3, from, n) == 0));
            CHECK(n > room || (s.ptr == before && s.cap == 4 + room));
            kova_drop_string(&s);
        }
        kova_string literal = text("abc");
        kova_text_put(&literal, from, n);
        CHECK(literal.len == 3 + n && memcmp(literal.ptr, "abc", 3) == 0 && literal.ptr[literal.len] == 0);
        CHECK((literal.cap == 0) == (n == 0) && (n == 0 || memcmp(literal.ptr + 3, from, n) == 0));
        kova_drop_string(&literal);
        free(from);
    }
    // A part of the text itself, where it fits.
    kova_string s = {kova_alloc(64, here), 0, 64};
    kova_text_put(&s, "abcdefghijklmnopqrst", 20);
    kova_text_put(&s, s.ptr, 20);
    kova_text_put(&s, s.ptr + 35, 5);
    kova_text_put(&s, s.ptr + 44, 1);
    CHECK(s.len == 46 && strcmp((const char *)s.ptr, "abcdefghijklmnopqrstabcdefghijklmnopqrstpqrstt") == 0);
    kova_drop_string(&s);
}

#ifndef KOVA_TEST_SYSTEM
// The name of the program's file, as it was started.
static const char *program;

#ifndef KOVA_ABSENT_PROCESS
static void test_this_executable(void) {
    test_executable(program);
}
#endif

// Each test runs in a child of its own, forked while this process has one thread, so none meets the
// threads another left: a child that a test forks beside some may start no thread under
// ThreadSanitizer, and finds none of the idle ones it lists.
static bool in_process(size_t i, void (*run)(size_t i)) {
    const pid_t pid = fork();
    if (pid == 0) {
        // One that hangs ends, by SIGALRM, before the suite's own time is up.
        alarm(TEST_SECONDS);
        run(i);
        // Through `exit`, where LeakSanitizer looks.
        exit(failures != 0);
    }
    int status = 0;
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid);
    if (status != 0) fprintf(stderr, "wait status %#x\n", (unsigned)status);
    return status == 0;
}

static bool system_main(int argc, char **argv, int *status) {
#ifdef KOVA_ABSENT_PROCESS
    (void)argc, (void)argv, (void)status;
    return false;
#else
    if (argc != 3 || strcmp(argv[1], "relinked") != 0) return false;
    *status = relinked(argv[0], argv[2]);
    return true;
#endif
}
#endif

// A test of what every system has to do; one of POSIX, with why another system leaves it out; and one that a build has
// no use for.
#define TEST(name) {#name, test_##name, NULL}
#ifdef KOVA_TEST_SYSTEM
#define POSIX_TEST(name, why) {#name, NULL, why}
#else
#define POSIX_TEST(name, why) TEST(name)
#endif
#ifdef KOVA_ABSENT_PROCESS
#define PROCESS_TEST(name) {#name, NULL, "no processes"}
#else
#define PROCESS_TEST(name) TEST(name)
#endif
#ifdef KOVA_ABSENT_TTY
#define TTY_TEST(name) {#name, NULL, "no terminal"}
#else
#define TTY_TEST(name) TEST(name)
#endif
#ifdef KOVA_ABSENT_SIGNAL
#define SIGNAL_TEST(name) {#name, NULL, "no signals"}
#else
#define SIGNAL_TEST(name) TEST(name)
#endif
static const struct {
    const char *name;
    void (*run)(void);
    const char *left_out;
} tests[] = {
    TEST(faults), TEST(fixed), TEST(append), TEST(address), TEST(word_lock), TEST(word_lock_sleepers), TEST(baton), TEST(park_deadline),
    TEST(idle_threads), TEST(take_back), TEST(claim_cancel), TEST(cpu_count), TEST(turns), TEST(wakeup), TEST(wakeup_gone), TEST(wait_ready), TEST(wait_until),
    POSIX_TEST(wakeup_descriptors, "no standard stream's number to take, and no fork"),
    TEST(post_close),
    POSIX_TEST(sleep_signals, "no signal interrupts a call"),
    POSIX_TEST(sleep_no_descriptors, "no limit on handles"),
#ifdef KOVA_INTERNAL_IO_EPOLL
    TEST(wake_order), TEST(wake_coalesce), TEST(mutex_wakes),
#endif
    TEST(threads), TEST(thread_joins), TEST(thread_held), TEST(thread_leaves), TEST(thread_refused),
    POSIX_TEST(thread_limit, "no limit on threads: threads_refused is by memory"),
    TEST(checking_heap), POSIX_TEST(checking_heap_forks, "no fork"),
    TEST(clocks), TEST(memory), TEST(mappings), POSIX_TEST(stack_mapping, "no mapping of a stack's own kind"),
    TEST(entropy), TEST(failures), TEST(last_words),
    POSIX_TEST(last_words_unread, "a write can't be given up: the test of the system's own"),
    TEST(panics),
    TEST(files), TEST(pipes), TEST(pipe_stops),
#ifndef KOVA_ABSENT_PROCESS
    POSIX_TEST(process_event, "a child's handle is waited for itself"),
#else
    PROCESS_TEST(process_event),
#endif
    PROCESS_TEST(processes), PROCESS_TEST(this_executable), TTY_TEST(terminal),
    TEST(hangup), TEST(addresses), SIGNAL_TEST(signals),
#if defined(KOVA_INTERNAL_IO_EPOLL) || !defined(KOVA_TEST_SYSTEM)
    TEST(fibers),
#endif
#ifdef KOVA_TEST_SYSTEM
    SYSTEM_TESTS
#endif
};

static void run_test(size_t i) {
    failures = checks = 0;
    tests[i].run();
    printf("%s: %d checks\n", tests[i].name, checks);
}

int main(int argc, char **argv) {
    kova_start();
#ifndef KOVA_TEST_SYSTEM
    program = argv[0];
#endif
    int status;
    if (system_main(argc, argv, &status)) return status;
    size_t left_out = 0;
    for (size_t i = 0; i < sizeof tests / sizeof *tests; i++) {
        fflush(stdout);
        if (tests[i].left_out != NULL) {
            printf("%s: left out, %s\n", tests[i].name, tests[i].left_out);
            left_out++;
            continue;
        }
        const bool passed = in_process(i, run_test);
        if (!passed) fprintf(stderr, "test_%s failed\n", tests[i].name);
        CHECK(passed);
    }
    if (failures != 0) {
        fprintf(stderr, "os conformance: %d of %d checks failed\n", failures, checks);
        return 1;
    }
    if (left_out != 0) printf("os conformance: %zu tests left out\n", left_out);
    printf("os conformance: %d checks passed\n", checks);
    return 0;
}
