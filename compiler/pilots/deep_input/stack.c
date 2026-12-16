#define _DEFAULT_SOURCE
#include "c.h"
#include <pthread.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

// An address in this call's frame, not a pointer the caller may dereference.
uintptr_t stack_anchor(void) {
    volatile char marker = 0;
    return (uintptr_t)&marker;
}

// Sample only the span reached by the walk on this stack segment. Do not scan
// the stack reservation (the Linux I/O backend can be on a fiber stack).
size_t stack_pages_since(uintptr_t anchor) {
    size_t page = (size_t)sysconf(_SC_PAGESIZE);
    uintptr_t lo = stack_anchor() & ~(page - 1);
    uintptr_t hi = (anchor & ~(page - 1)) + page;
    size_t resident = 0;
    while (lo < hi) {
#if defined(__APPLE__)
        char vec[256];
#else
        unsigned char vec[256];
#endif
        size_t count = (hi - lo) / page;
        if (count > sizeof(vec)) count = sizeof(vec);
        if (mincore((void *)lo, count * page, vec) != 0) abort();
        for (size_t i = 0; i < count; ++i) resident += (vec[i] & 1) != 0;
        lo += count * page;
    }
    return resident;
}

struct job {
    walk_fn walk;
    void *context;
};

static void *run(void *arg) {
    struct job *job = arg;
    job->walk(job->context);
    return NULL;
}

// Price a size at entry without adding a std API or changing any other stack.
int walk_on_stack(size_t bytes, walk_fn walk, void *context) {
    pthread_attr_t attr;
    int err = pthread_attr_init(&attr);
    if (err != 0) return err;
    err = pthread_attr_setstacksize(&attr, bytes);
    pthread_t thread;
    struct job job = {walk, context};
    if (err == 0) err = pthread_create(&thread, &attr, run, &job);
    pthread_attr_destroy(&attr);
    if (err == 0 && pthread_join(thread, NULL) != 0) abort();
    return err;
}
