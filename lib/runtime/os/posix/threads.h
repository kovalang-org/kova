// Threads (`os/sys.h`) as the POSIX systems share them. Whether one has ended wholly, and a thread's
// affinity, are each OS's own.

KOVA_SYS kova_sys_error kova_sys_thread_launch(struct kova_sys_thread *id, size_t stack, void *(*run)(void *), void *arg) {
    pthread_attr_t attr;
    pthread_t made;
    int e = pthread_attr_init(&attr);
    if (e != 0) return e;
    if (stack != 0) e = pthread_attr_setstacksize(&attr, stack);
    if (e == 0 && id == NULL) e = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
#ifdef KOVA_SYS_THREAD_STATE
    if (e == 0 && id != NULL) {
        id->state = (KOVA_SYS_THREAD_STATE){.run = run, .arg = arg};
        run = kova_sys_thread_run;
        arg = &id->state;
    }
#endif
    if (e == 0) e = pthread_create(&made, &attr, run, arg);
    pthread_attr_destroy(&attr);
    if (e == 0 && id != NULL) id->os = (uintptr_t)made;
    return e;
}

KOVA_SYS kova_sys_error kova_sys_thread_join(const struct kova_sys_thread *id) {
    const int e = pthread_join((pthread_t)id->os, NULL);
#ifdef KOVA_SYS_THREAD_STATE
    if (e == 0) kova_sys_thread_release(&id->state);
#endif
    return e;
}

// Out of line: its room for a mask is no part of the frame of whoever may ask.
__attribute__((noinline)) KOVA_SYS size_t kova_sys_cpus(void) {
    const size_t n = kova_sys_affinity_count();
    if (n != 0) return n;
    const int saved = errno;
    const long online = sysconf(_SC_NPROCESSORS_ONLN);
    errno = saved;
    return online > 0 ? (size_t)online : 1;
}

// Best effort: where the system has no room to note them, a child may find the lock held.
KOVA_SYS void kova_sys_at_fork(void (*before)(void), void (*after)(void)) {
    (void)pthread_atfork(before, after, after);
}

// Starts a thread that serves the program for the rest of its life, on the system's usual stack.
// A library has none, as a thread would outlive the call that started it: each service there needs
// a way without, or the call's own threads (`kova_thread_go`).
KOVA_FN kova_sys_error kova_service_launch(void *(*run)(void *), void *arg) {
#ifdef KOVA_LIBRARY
    (void)run, (void)arg;
    return ENOTSUP;
#else
    return kova_sys_thread_launch(NULL, 0, run, arg);
#endif
}

KOVA_FN kova_sys_error kova_service_start(void *(*run)(void *), void *arg) {
    kova_wake_check();
    return kova_service_launch(run, arg);
}
