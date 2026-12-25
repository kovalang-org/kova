// The runtime as a library has it (`KOVA_LIBRARY`): no start-up, so what start-up sets is set by the
// first call to need it, from any thread, and no thread outlives the call that started it. The
// program's runtime is `conformance_test.c`'s.
#define KOVA_LIBRARY 1
static void hash_seeded(void);
#define KOVA_HASH_SEEDED() hash_seeded()
#include "object.c"

#include <stdio.h>
#ifdef KOVA_TEST_THREADS // the file of a system that has no pthreads: their names, and no fork
#include KOVA_TEST_THREADS
#else
#include <sys/wait.h>
#endif

static const char *const here = "the library suite";
// Relaxed, as `conformance_test.c`'s are, to order nothing the runtime should.
static int checks, failures;

#define CHECK(ok) check((ok), #ok, __LINE__)
static void check(bool ok, const char *what, int line) {
    __atomic_fetch_add(&checks, 1, __ATOMIC_RELAXED);
    if (ok) return;
    __atomic_fetch_add(&failures, 1, __ATOMIC_RELAXED);
    fprintf(stderr, "library_test.c:%d: failed: %s\n", line, what);
}

enum { HOSTS = 12, ROUNDS = 200, JOBS = 8, CALLS = 100 };

// ── The hash seed, set once ─────────────────────────────────────────────────────────────────
static uint32_t go;

struct hashes {
    uint64_t seed, hash;
};

// As a library just loaded.
static void hash_forget(void) {
    kova_hash_ready = false;
    kova_hash_seed = 0;
    memset(kova_hash_keys, 0, sizeof kova_hash_keys);
}

// Runs between the seed's store and the keys', and leaves what a system call that failed would.
static _Thread_local bool hash_stops;
static struct kova_baton stopped, resumed;

static void hash_seeded(void) {
    errno = EAGAIN;
    if (!hash_stops) return;
    kova_baton_give(&stopped);
    kova_baton_take(&resumed);
}

static void *hash_main(void *p) {
    struct hashes *h = p;
    while (__atomic_load_n(&go, __ATOMIC_RELAXED) == 0) kova_sys_yield();
    // Half meet the keys first, half the seed.
    if (((uintptr_t)p / sizeof *h) % 2 == 0) h->hash = kova_os_hash_bytes((const uint8_t *)"kova", 4);
    h->seed = kova_os_hash_seed();
    h->hash = kova_os_hash_bytes((const uint8_t *)"kova", 4);
    return NULL;
}

static void test_hash_once(void) {
    uint64_t last = 0;
    int same = 0;
    for (int round = 0; round < ROUNDS; round++) {
        hash_forget();
        __atomic_store_n(&go, 0, __ATOMIC_RELAXED);
        pthread_t id[HOSTS];
        struct hashes got[HOSTS];
        for (int i = 0; i < HOSTS; i++) CHECK(pthread_create(&id[i], NULL, hash_main, &got[i]) == 0);
        __atomic_store_n(&go, 1, __ATOMIC_RELAXED);
        for (int i = 0; i < HOSTS; i++) CHECK(pthread_join(id[i], NULL) == 0);
        for (int i = 0; i < HOSTS; i++) CHECK(got[i].seed == got[0].seed && got[i].hash == got[0].hash);
        same += got[0].seed == last;
        last = got[0].seed;
    }
    CHECK(same == 0);
}

#ifndef KOVA_TEST_THREADS
static void *hash_stopped_main(void *p) {
    hash_stops = true;
    return hash_main(p);
}

// A host forks while another thread, not in the child, is setting the seed: both processes hash,
// with the seed that thread chose, and neither waits for it.
static void test_hash_fork(void) {
    hash_forget();
    __atomic_store_n(&go, 1, __ATOMIC_RELAXED);
    pthread_t id;
    struct hashes got;
    CHECK(pthread_create(&id, NULL, hash_stopped_main, &got) == 0);
    kova_baton_take(&stopped);
    const uint64_t chosen = __atomic_load_n(&kova_hash_seed, __ATOMIC_RELAXED);
    CHECK(chosen != 0 && !__atomic_load_n(&kova_hash_ready, __ATOMIC_RELAXED));
    const pid_t pid = fork();
    // A child that waits ends by SIGALRM.
    if (pid == 0) alarm(20);
    errno = ERANGE;
    const uint64_t hash = kova_os_hash_bytes((const uint8_t *)"kova", 4);
    const bool right = errno == ERANGE && kova_os_hash_seed() == chosen && kova_hash_keys[3] == kova_hash_drawn(chosen, 3);
    if (pid == 0) _exit(right ? 0 : 1);
    CHECK(right);
    int status = 0;
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    kova_baton_give(&resumed);
    CHECK(pthread_join(id, NULL) == 0);
    CHECK(got.seed == chosen && got.hash == hash);
}
#endif

// ── A call's threads, joined as it ends ─────────────────────────────────────────────────────
struct call {
    uint64_t in[JOBS], out[JOBS];
};

static void job_main(void *in) {
    uint64_t *at = in;
    // Some end as the host starts the next, some once it waits.
    if (*at % 3 == 0) kova_sys_yield();
    at[JOBS] = *at + 1;
}

static void *host_main(void *p) {
    const uint64_t first = (uint64_t)(uintptr_t)p;
    const bool none = kova_alt_none();
    for (uint64_t n = 0; n < CALLS; n++) {
        struct call c = {0};
        kova_library_enter();
        errno = ERANGE;
        for (size_t i = 0; i < JOBS; i++) {
            c.in[i] = first + n * JOBS + i;
            kova_thread_go(job_main, &c.in[i], here);
        }
        // As a task on the host's own stack, where the call's join runs some, starts.
        kova_stack_start();
        kova_library_leave();
        CHECK(errno == ERANGE);
        // Nothing of the library's is left on the thread, which may outlive it.
        CHECK(kova_alt_none() == none);
        for (size_t i = 0; i < JOBS; i++) CHECK(c.out[i] == c.in[i] + 1);
        CHECK(kova_export_scope.running == 0 && kova_export_scope.finished == NULL);
    }
    return NULL;
}

static void test_scope(void) {
    pthread_t id[4];
    for (uintptr_t i = 0; i < 4; i++) CHECK(pthread_create(&id[i], NULL, host_main, (void *)(i * 1000000)) == 0);
    for (int i = 0; i < 4; i++) CHECK(pthread_join(id[i], NULL) == 0);
}

// A thread-local's destructor of C's calls the library again, on a thread whose job is over: what it
// starts belongs to the same call, and looks for ended threads to join with its own among them.
static pthread_key_t late_key;
static uint32_t late;

static void late_job(void *unused) {
    (void)unused;
    __atomic_fetch_add(&late, 1, __ATOMIC_RELAXED);
}

static void late_main(void *unused) {
    (void)unused;
    kova_library_enter();
    kova_thread_go(late_job, NULL, here);
    kova_thread_go(late_job, NULL, here);
    kova_library_leave();
}

static void late_start(void *unused) {
    (void)unused;
    CHECK(pthread_setspecific(late_key, &late) == 0);
}

static void test_late_calls(void) {
    CHECK(pthread_key_create(&late_key, late_main) == 0);
    for (int n = 0; n < CALLS; n++) {
        late = 0;
        kova_library_enter();
        for (int i = 0; i < JOBS; i++) kova_thread_go(late_start, NULL, here);
        kova_library_leave();
        CHECK(late == 2 * JOBS);
        CHECK(kova_export_scope.running == 0 && kova_export_scope.finished == NULL);
    }
}

#ifdef KOVA_TEST_LIBRARY // the file of a system with tests of its own
#include KOVA_TEST_LIBRARY
#endif

int main(void) {
    test_hash_once();
#ifndef KOVA_TEST_THREADS
    test_hash_fork();
#endif
    test_scope();
    test_late_calls();
#ifdef KOVA_TEST_LIBRARY
    test_system();
#endif
    if (failures != 0) {
        fprintf(stderr, "library conformance: %d of %d checks failed\n", failures, checks);
        return 1;
    }
    printf("library conformance: %d checks passed\n", checks);
    return 0;
}
