// One turn of a spin: tells the core the thread waits, which frees it for its other thread.
static inline void kova_spin(void) {
    __builtin_ia32_pause();
}

// Before a clock read that must come after this thread's stores are seen (`kova_stop_cancel`):
// nothing, as the store to order is a locked read-modify-write, which completes only once it is
// visible, and the vDSO's `clock_gettime` reads the time stamp counter after `lfence` or with
// `rdtscp`, which wait for every earlier instruction to complete.
static inline void kova_clock_after_stores(void) {
}
