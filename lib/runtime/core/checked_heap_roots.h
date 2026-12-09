// The checking heap's view of the runtime (`checked_heap.h`), included after the prelude and
// the trace, whose panic state it reads.

// The fs lock registry retains capacity for reuse. Drop empty tables before
// counting live allocations, without hiding a lock or waiter left behind.
static void kova_heap_release_idle_storage(void) {
    pthread_mutex_lock(&kova_fslocks.lock);
    if (kova_fslocks.held_count == 0) {
        free(kova_fslocks.held);
        kova_fslocks.held = NULL;
        kova_fslocks.held_capacity = 0;
    }
    if (kova_fslocks.waiting_count == 0) {
        free(kova_fslocks.waiting);
        kova_fslocks.waiting = NULL;
        kova_fslocks.waiting_capacity = 0;
    }
    pthread_mutex_unlock(&kova_fslocks.lock);
}

// The line the program is at: the innermost frame's in a development build.
static const char *kova_heap_line(void) {
#ifdef KOVA_TRACE
    const char *at = kova_trace_line_now();
    if (at != NULL) return at;
#endif
    return kova_caller;
}

// Use the same panic note as regular panics, but no stdio or locks in a signal handler.
__attribute__((noreturn)) static void kova_heap_signal_panic(const char *reason) {
    if (__atomic_exchange_n(&kova_panicking, 1, __ATOMIC_SEQ_CST)) for (;;) pause();
    kova_panic_note(reason);
    kova_tty_put_back();
    kova_panic_line(reason, kova_heap_line());
    kova_sys_abort();
}
