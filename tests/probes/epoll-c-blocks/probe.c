#include "c.h"
#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/syscall.h>

#ifdef EXPECT_EPOLL
static _Thread_local bool stall_cpu_start;
static atomic_bool stalled_cpu_start;
#endif

int __real_pthread_create(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);

int __wrap_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                          void *(*run)(void *), void *arg) {
#ifdef EXPECT_EPOLL
    if (stall_cpu_start) {
        stall_cpu_start = false;
        struct timespec left = {.tv_nsec = 300000000};
        while (nanosleep(&left, &left) != 0) assert(errno == EINTR);
        atomic_store(&stalled_cpu_start, true);
    }
#endif
    return __real_pthread_create(thread, attr, run, arg);
}

int fixture_tid(void) {
#ifdef EXPECT_EPOLL
    // The HTTP handler is about to submit its first CPU task. All twelve
    // helpers are still busy, so this launch must create a thread.
    stall_cpu_start = true;
#endif
    return (int)syscall(SYS_gettid);
}

void fixture_check_cpu_worker(int handler) {
#ifdef EXPECT_EPOLL
    assert((int)syscall(SYS_gettid) != handler);
    assert(atomic_load(&stalled_cpu_start));
#else
    (void)handler;
#endif
}

static pthread_t root;
static _Thread_local pthread_t owner;
static _Thread_local int phase;
static _Thread_local unsigned int job_id;
static atomic_uint entered[11], cleaned[11], finished;
#ifdef EXPECT_EPOLL
static size_t baseline;

static size_t open_fds(void) {
    DIR *dir = opendir("/proc/self/fd");
    assert(dir != NULL);
    size_t count = 0;
    while (readdir(dir) != NULL) count++;
    assert(closedir(dir) == 0);
    return count;
}
#endif

static void report(const char *s) {
    size_t len = strlen(s);
    assert(write(STDOUT_FILENO, s, len) == (ssize_t)len);
}

static void check_owner(int expected) {
    assert(phase == expected && errno == EDOM && pthread_equal(owner, pthread_self()));
}

void fixture_ready(unsigned short port) {
    root = pthread_self();
#ifdef EXPECT_EPOLL
    baseline = open_fds();  // includes the listener
#endif
    char buf[16];
    snprintf(buf, sizeof buf, "%u\n", (unsigned)port);
    report(buf);
}

void fixture_pending(void) {
    assert(atomic_load(&finished) == 0);
    for (size_t i = 0; i < 11; i++) assert(atomic_load(&cleaned[i]) == 0);
}

void fixture_stopping(void) {
    fixture_pending();
    report("joining\n");
}

void fixture_drained(void) {
    assert(atomic_load(&finished) == 11);
#ifdef EXPECT_EPOLL
    // The listener closed; the shared HTTP watcher now owns one epoll fd.
    assert(open_fds() == baseline);
#endif
    for (size_t i = 0; i < 11; i++) {
        assert(atomic_load(&entered[i]) == 1 && atomic_load(&cleaned[i]) == 1);
    }
    report("drained\n");
}

void fixture_begin(unsigned int id) {
    assert(id < 11 && atomic_fetch_add(&entered[id], 1) == 0);
    assert(phase == 0);
    owner = pthread_self();
    job_id = id;
    phase = 1;
    errno = EDOM;
}

// Use the actual exported C symbol with its original ABI.
extern int native_callback(int value);

int fixture_call_inline_stack(void) {
    return native_callback(0);
}

static void wait_for_byte(void) {
    char byte;
    const int saved = errno;
    ssize_t n;
    do n = read(STDIN_FILENO, &byte, 1); while (n < 0 && errno == EINTR);
    assert(n == 1 && byte == 'X');
    errno = saved;
}

void __wrap_kova_crypto_sha256(const uint8_t *in, size_t len, uint8_t *out) {
    assert(len == 5 && memcmp(in, "probe", len) == 0);
    wait_for_byte();
    memset(out, 'X', 32);
}

int fixture_block(unsigned char *borrow) {
    int (*callback)(int) = &native_callback;
    check_owner(1);
    assert(*borrow == '?');
    wait_for_byte();
    assert(*borrow == '?');
    *borrow = '!';
    const int answer = callback(19);
    check_owner(2);
    return answer;
}

int fixture_callback(int value) {
    check_owner(1);
    phase = 2;
    return value + 23;
}

int fixture_nested(void) {
    check_owner(2);
    phase = 3;
    return 17;
}

void fixture_cleanup(unsigned int id) {
    check_owner(3);
    assert(job_id == id && atomic_fetch_add(&cleaned[id], 1) == 0);
    phase = 0;
}

void fixture_finished(void) {
    atomic_fetch_add(&finished, 1);
}

// Touch each page of a real foreign stack frame larger than the old fibers.
__attribute__((noinline)) int fixture_inline_stack(void) {
#ifdef EXPECT_EPOLL
    assert(pthread_equal(root, pthread_self()));
#endif
    volatile unsigned char local[256 * 1024];
    for (size_t i = 0; i < sizeof local; i += 4096) local[i] = 41;
    __asm__ volatile("" : : "r"(local) : "memory");
    return local[0];
}

int fixture_root_call(void) {
    const bool is_root = pthread_equal(root, pthread_self());
#ifdef EXPECT_EPOLL
    assert(!is_root);
#else
    assert(is_root);
#endif
    return 29;
}

void fixture_seed(void) { phase = 71; }
int fixture_stamp(void) { return phase; }

void fixture_remote_dispatch(_Bool helper) { (void)helper; }
