// A compiler can keep the address of a thread-local across arbitrary calls,
// including a stack switch. In a build with native fibers, resolve it inside
// a separate call and make the result opaque: neither the lookup nor its
// result can be shared with another call. Let C choose the TLS model. With
// no stack switch, or only one thread (the browser), ordinary TLS suffices.
#define KOVA_FRESH_LOCAL(name, value)                                                     \
    static __attribute__((unused, noinline)) __typeof__(&(value)) name##_here(void) {    \
        __typeof__(&(value)) p = &(value);                                                \
        __asm__ volatile("" : "+r"(p));                                                  \
        return p;                                                                        \
    }
