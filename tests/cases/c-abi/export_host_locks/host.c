// Locks each of the library's mutexes from two threads: the first holds it while the second
// locks it, so the second waits, and adds after the first.
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>
#include "guarded.h"

static Counts *counts;
static int signal_pipe[2];
static uint32_t (*call)(const Counts *, int32_t);

static void *holder(void *arg) {
    (void)arg;
    call(counts, signal_pipe[1]);
    return NULL;
}

static void *waiter(void *arg) {
    char byte;
    if (read(signal_pipe[0], &byte, 1) != 1) return NULL;
    *(uint32_t *)arg = call(counts, -1);
    return NULL;
}

static void both(const char *what, uint32_t (*f)(const Counts *, int32_t)) {
    call = f;
    uint32_t second = 0;
    pthread_t a, b;
    pthread_create(&a, NULL, holder, NULL);
    pthread_create(&b, NULL, waiter, &second);
    pthread_join(a, NULL);
    pthread_join(b, NULL);
    printf("%s, the second thread's: %u\n", what, second);
}

int main(void) {
#ifdef _WIN32
    if (_pipe(signal_pipe, 512, 0) != 0) return 1;
#else
    if (pipe(signal_pipe) != 0) return 1;
#endif
    counts = guarded_new();
    both("std::Mutex", guarded_add);
    both("std::ReadWriteMutex", guarded_write);
    guarded_free(counts);
    return 0;
}
