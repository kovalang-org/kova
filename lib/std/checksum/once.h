// `pthread_once`, for the C of `std` that asks this CPU once a process what it has, `std::crypto`'s too. Windows has no
// pthreads: there it is `InitOnceExecuteOnce`, in kernel32, declared here as <windows.h> would bring in its many macros.
#ifndef KOVA_STD_ONCE_H
#define KOVA_STD_ONCE_H
#if defined(_WIN32)
typedef struct {
    void *state;
} pthread_once_t;
#define PTHREAD_ONCE_INIT {0}
__declspec(dllimport) int __stdcall InitOnceExecuteOnce(void *, int(__stdcall *)(void *, void *, void **), void *, void **);

static int __stdcall kova_once_call(void *once, void *init, void **context) {
    (void)once, (void)context;
    ((void (*)(void))init)();
    return 1;
}

static inline int pthread_once(pthread_once_t *once, void (*init)(void)) {
    return !InitOnceExecuteOnce(once, kova_once_call, (void *)init, 0);
}
#else
#include <pthread.h>
#endif
#endif
