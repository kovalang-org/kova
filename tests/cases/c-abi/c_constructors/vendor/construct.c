#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include "../c.h"
#include <pthread.h>
#include <stdlib.h>
#ifdef __linux__
#include <errno.h>
#include <sched.h>
#include <sys/syscall.h>
#include <unistd.h>

static pid_t worker_tid;
#endif

static uint8_t n, from_thread;
static _Thread_local uint8_t tls_value;

static void *worker(void *unused) {
    (void)unused;
#ifdef __linux__
    worker_tid = gettid();
#endif
    tls_value = 17;
    from_thread = constructor_thread_value();
    return NULL;
}

__attribute__((constructor)) static void init(void) {
    n = answer();
    tls_value = 9;
    pthread_t thread;
    if (pthread_create(&thread, NULL, worker, NULL) || pthread_join(thread, NULL)) abort();
#ifdef __linux__
    // pthread_join can return before Linux removes the exiting task. Wait for
    // its TID to disappear so LeakSanitizer cannot race its kernel teardown.
    const pid_t pid = getpid();
    while (syscall(SYS_tgkill, pid, worker_tid, 0) == 0) sched_yield();
    if (errno != ESRCH) abort();
#endif
    if (from_thread != 17 || tls_value != 9) abort();
}

uint8_t constructed(void) { return n++; }
uint8_t thread_value(void) { return tls_value; }
