// One turn of a spin, which one thread never makes.
static inline void kova_spin(void) {
}

// Before a clock read that must come after this thread's stores are seen (`kova_stop_cancel`): no
// other thread sees them.
static inline void kova_clock_after_stores(void) {
}
