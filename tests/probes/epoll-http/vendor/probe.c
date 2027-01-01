#include "../c.h"
#include <assert.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <time.h>

// The selector gate constrains affinity to four CPUs instead of supplying
// the scheduler's fixture override. This is only the probe's expectation.
#ifndef KOVA_INTERNAL_IO_WORKERS
#define KOVA_INTERNAL_IO_WORKERS 4
#endif

static bool retry_parked;
static pid_t root_tid;
static unsigned accepts, accepted, closed;
static uint64_t cutoff_at;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int sockets[4]; // fd + 1, for accepted sockets only
static pid_t handlers[KOVA_INTERNAL_IO_WORKERS];
static unsigned exchanges;
// Match every guarded mapping to its actual release, allowing address reuse.
// The native alt stack isn't guarded by the fiber allocator's mprotect.
static char *stacks[16];
static unsigned mapped, unmapped;
static long page;

void fixture_arm(void) {
    page = sysconf(_SC_PAGESIZE);
    assert(page > 0);
    root_tid = gettid();
}

bool fixture_fail_accept(void) {
    assert(gettid() == root_tid); // The fixture has exactly one listener owner.
    return accepts++ == 0;
}

long fixture_accepted(long fd) {
    if (fd < 0) return fd;
    pthread_mutex_lock(&lock);
    for (unsigned i = 0; i < sizeof sockets / sizeof *sockets; i++) {
        if (sockets[i] == 0) {
            sockets[i] = (int)fd + 1;
            accepted++;
            pthread_mutex_unlock(&lock);
            return fd;
        }
    }
    assert(!"too many live HTTP sockets");
}

int __real_close(int);
int __wrap_close(int fd) {
    pthread_mutex_lock(&lock);
    const int result = __real_close(fd);
    for (unsigned i = 0; i < sizeof sockets / sizeof *sockets; i++) {
        if (sockets[i] != fd + 1) continue;
        assert(result == 0);
        sockets[i] = 0;
        closed++;
        break;
    }
    pthread_mutex_unlock(&lock);
    return result;
}

static void retry_wait(int64_t ns) {
    if (gettid() == root_tid && accepts == 1) {
        // The listener hasn't reached an EAGAIN yet. The sole wait is the
        // real timeout of stock serve's retry sleep through its shutdown io.
        assert(ns > 0 && ns <= 10000000);
        retry_parked = true;
    }
}

int __real_epoll_wait(int, struct epoll_event *, int, int);
int __wrap_epoll_wait(int fd, struct epoll_event *ev, int max, int ms) {
    retry_wait((int64_t)ms * 1000000);
    return __real_epoll_wait(fd, ev, max, ms);
}

#ifdef SYS_epoll_pwait2
long fixture_pwait2(long number, ...) {
    va_list args;
    va_start(args, number);
    int fd = va_arg(args, int);
    struct epoll_event *events = va_arg(args, struct epoll_event *);
    int count = va_arg(args, int);
    const struct timespec *delay = va_arg(args, const struct timespec *);
    void *mask = va_arg(args, void *);
    size_t size = va_arg(args, size_t);
    va_end(args);
    retry_wait(delay->tv_sec * INT64_C(1000000000) + delay->tv_nsec);
    return (syscall)(number, fd, events, count, delay, mask, size);
}
#endif

int __real_mprotect(void *, size_t, int);
int __wrap_mprotect(void *addr, size_t len, int prot) {
    const int result = __real_mprotect(addr, len, prot);
    if (result == 0 && prot == PROT_NONE) {
        assert(len == (size_t)page);
        pthread_mutex_lock(&lock);
        for (unsigned i = 0; i < sizeof stacks / sizeof *stacks; i++) {
            if (stacks[i] == NULL) {
                stacks[i] = addr;
                mapped++;
                pthread_mutex_unlock(&lock);
                return 0;
            }
        }
        assert(!"too many live fiber stacks");
    }
    return result;
}

int __real_munmap(void *, size_t);
int __wrap_munmap(void *addr, size_t len) {
    pthread_mutex_lock(&lock); // An unmapped address may be reused immediately.
    const int result = __real_munmap(addr, len);
    for (unsigned i = 0; i < sizeof stacks / sizeof *stacks; i++) {
        if (stacks[i] != addr) continue;
        assert(result == 0 && len > (size_t)page);
        stacks[i] = NULL;
        unmapped++;
        break;
    }
    pthread_mutex_unlock(&lock);
    return result;
}

void fixture_exchange(void) {
    const pid_t tid = gettid();
    pthread_mutex_lock(&lock);
    for (unsigned i = 0; i < KOVA_INTERNAL_IO_WORKERS; i++) {
        if (handlers[i] == 0 || handlers[i] == tid) {
            handlers[i] = tid;
            exchanges++;
            pthread_mutex_unlock(&lock);
            return;
        }
    }
    assert(!"an exchange ran off the scheduler");
}

void fixture_cutoff(void) {
    struct timespec now;
    assert(cutoff_at == 0 && clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    cutoff_at = (uint64_t)now.tv_sec * 1000000000 + (uint64_t)now.tv_nsec;
}

uint64_t fixture_check(void) {
    assert(gettid() == root_tid && accepts > 1 && retry_parked);
    const unsigned extra = KOVA_INTERNAL_IO_WORKERS - 1;
    assert(accepted == 6 + extra && closed == accepted);
    assert(exchanges == 70 + extra && mapped != 0 && mapped <= accepted && mapped == unmapped);
    assert(cutoff_at != 0);
    printf("handlers");
    for (unsigned i = 0; i < KOVA_INTERNAL_IO_WORKERS; i++) {
        assert(handlers[i] != 0);
        printf(" %d", handlers[i]);
    }
    printf("\n");
    assert(fflush(stdout) == 0);
    return cutoff_at;
}
