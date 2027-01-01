// One turn of a spin: `isb`, which holds the core about 8 ns on an Apple M4, so `kova_spins()`
// turns last about as long as x86-64's `pause` turns do. `yield` is a no-op on cores without SMT
// (Apple's, Neoverse's: 0.2 ns on the M4), so its spin would give up before another core could
// let go; Rust's `spin_loop` and the JVM on Neoverse use `isb` for the same reason.
static inline void kova_spin(void) {
    __asm__ volatile("isb" ::: "memory");
}

// Before a clock read that must come after this thread's stores are seen, as a stop's cancel
// reads the time it came at after publishing that it is under way (`kova_stop_cancel`): `dsb`
// waits until every store before it is visible to every core. The counter read that follows it
// in the vDSO's `clock_gettime` (`isb; mrs cntvct_el0`) is ordered after earlier instructions,
// but not after their stores becoming visible, and a `dmb`, which orders memory accesses, doesn't
// order a system register read at all.
static inline void kova_clock_after_stores(void) {
    __asm__ volatile("dsb ish" ::: "memory");
}

// How many bytes the registers take that not every processor has, saved for a handler of faults: not known, so none.
static inline unsigned kova_registers_size(void) {
    return 0;
}

// Local-exec TLS: read the thread pointer anew for this access (arch/thread.h).
#define KOVA_LOCAL_EXEC(p, name) \
    __asm__ volatile("mrs %0, tpidr_el0\n\tadd %0, %0, :tprel_hi12:" #name "\n\tadd %0, %0, :tprel_lo12_nc:" #name : "=r"(p))
