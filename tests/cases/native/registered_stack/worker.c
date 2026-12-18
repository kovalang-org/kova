#define _GNU_SOURCE
#include "c.h"
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

// The private compiler table in runtime/object.c.
struct stack_hooks {
    int (*fiber_low)(uintptr_t);
    bool (*register_worker)(uintptr_t, size_t);
};
#ifdef __APPLE__
extern const struct stack_hooks hooks __asm("section$start$__DATA_CONST$__kova_stack");
#else
extern const struct stack_hooks hooks __asm("__start_kova_stack");
#endif

static void *worker(void *arg) {
    void (*run)(void) = *(void (**)(void))arg;
#ifdef __APPLE__
    size_t size = pthread_get_stacksize_np(pthread_self());
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
#else
    pthread_attr_t attr;
    size_t size;
    void *addr;
    if (pthread_getattr_np(pthread_self(), &attr) || pthread_attr_getstack(&attr, &addr, &size)) abort();
    pthread_attr_destroy(&attr);
    uintptr_t top = (uintptr_t)addr + size;
#endif
    if (hooks.fiber_low((uintptr_t)&size) != -1 || !hooks.register_worker(top, size + sysconf(_SC_PAGESIZE))) abort();
    run();
    return NULL;
}

void on_worker(void (*run)(void)) {
    pthread_attr_t attr;
    pthread_t thread;
    if (pthread_attr_init(&attr) || pthread_attr_setstacksize(&attr, 16u << 20) ||
        pthread_create(&thread, &attr, worker, &run) || pthread_join(thread, NULL)) abort();
    pthread_attr_destroy(&attr);
}
