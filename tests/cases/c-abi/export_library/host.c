// Calls the library of this case through tally.h: from two threads at once, with no call to
// set it up first, then into a panic, in a child process.
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#ifdef _WIN32
#include "windows_host.h"
#else
#include <sys/wait.h>
#endif
#include <unistd.h>

#include "tally.h"

// The threads that have started: each waits for both (macOS has no `pthread_barrier_t`).
static atomic_int started;

// Each thread counts the different numbers of a list of its own, many times; the two make
// their first calls together, so both hash first.
static void *count(void *arg) {
    const uint32_t base = *(const uint32_t *)arg;
    uint32_t xs[64];
    for (uint32_t i = 0; i < 64; i++) xs[i] = base + i % 16;
    uint32_t n = 0;
    atomic_fetch_add(&started, 1);
    while (atomic_load(&started) < 2) {
    }
    for (int k = 0; k < 200; k++) n = tally_distinct(xs, 64);
    return (void *)(uintptr_t)n;
}

int main(int argc, char **argv) {
    (void)argv;
    if (argc > 1) {
        tally_at((uint32_t[]){5, 6}, 2, 2);
        return 1;
    }
    pthread_t a, b;
    uint32_t one = 0, two = 1000;
    pthread_create(&a, NULL, count, &one);
    pthread_create(&b, NULL, count, &two);
    void *ra, *rb;
    pthread_join(a, &ra);
    pthread_join(b, &rb);
    printf("distinct, on two threads: %lu %lu\n", (unsigned long)(uintptr_t)ra, (unsigned long)(uintptr_t)rb);
    // `geo`'s `export c struct`, which this library's header defines.
    Point m = tally_mid((Point){0, 0}, (Point){4, -2});
    printf("mid: %d %d\n", m.x, m.y);
    uint32_t xs[] = {5, 6};
    printf("at 1: %u\n", tally_at(xs, 2, 1));
    // A panic ends the process it is in, here a child's.
    fflush(stdout);
#ifdef _WIN32
    printf("the child: %s\n", child_panicked() ? "aborted" : "didn't abort");
#else
    const pid_t child = fork();
    if (child == 0) {
        tally_at(xs, 2, 2);
        _exit(0);
    }
    int status;
    waitpid(child, &status, 0);
    printf("the child: %s\n", WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT ? "aborted" : "didn't abort");
#endif
    return 0;
}
