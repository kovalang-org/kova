// The checking heap's view of the runtime (`checked_heap.h`), included after the prelude and
// the trace, whose panic state it reads.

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
    kova_panic_begin();
    kova_panic_note(reason);
    kova_tty_put_back();
    kova_panic_line(reason, kova_heap_line());
    kova_sys_abort();
}
