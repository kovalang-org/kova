// A thread that takes no signal sends this process SIGTERM a moment after each request.
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static int requested;
// When the last signal was sent, in monotonic nanoseconds; 0 before.
static uint64_t sent_at;

static uint64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

static void *sender(void *unused) {
    (void)unused;
    unsigned seed = 1;
    for (;;) {
        while (!__atomic_load_n(&requested, __ATOMIC_ACQUIRE)) usleep(20);
        usleep((useconds_t)(rand_r(&seed) % 300));
        __atomic_store_n(&requested, 0, __ATOMIC_RELAXED);
        if (kill(getpid(), SIGTERM) != 0) abort();
        __atomic_store_n(&sent_at, now(), __ATOMIC_RELEASE);
    }
    return NULL;
}

void start_sender(void) {
    sigset_t all, before;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &before);
    pthread_t t;
    if (pthread_create(&t, NULL, sender, NULL) != 0) abort();
    pthread_sigmask(SIG_SETMASK, &before, NULL);
    pthread_detach(t);
}

void send_soon(void) {
    __atomic_store_n(&sent_at, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&requested, 1, __ATOMIC_RELEASE);
}

// Whether the signal asked for went out more than 10 s ago: one its stop should have seen.
bool overdue(void) {
    const uint64_t at = __atomic_load_n(&sent_at, __ATOMIC_ACQUIRE);
    return at != 0 && now() - at > UINT64_C(10000000000);
}
