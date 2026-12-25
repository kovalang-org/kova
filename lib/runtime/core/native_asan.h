// AddressSanitizer's options, under `--sanitize`; `ASAN_OPTIONS` still overrides them. A report
// ends the program by `exit(1)` on every system, an UndefinedBehaviorSanitizer one too (it
// shares these): Apple's runtime defaults to `abort()`, a different status and a crash report.
// ThreadSanitizer's are `group.h`'s. A library defines none: they are its host's, and its only
// global symbols are its exports. Visible and kept, as the runtime is compiled hidden: on macOS
// the sanitizer's own library looks it up in the executable.
#ifndef KOVA_LIBRARY
const char *__asan_default_options(void);
__attribute__((used, visibility("default"))) const char *__asan_default_options(void) {
    return "abort_on_error=0";
}
#endif

// The native selector calls these between instructions with live registers.
extern void __asan_poison_memory_region(const void *, size_t);
extern void __asan_unpoison_memory_region(const void *, size_t);

// Keep compiler-rt's frame header and its trailing allocation flag outside
// the slot area. The compiler passes an eight-byte-rounded payload size and
// the slots' alignment, at least 16; the frame keeps its own extent after the
// header and its base just below the slots.
#define KOVA_ASAN_CLASSES(X) X(0) X(1) X(2) X(3) X(4) X(5) X(6) X(7) X(8) X(9) X(10)
#define KOVA_ASAN_DECLARE(i) \
    extern uintptr_t __asan_stack_malloc_always_##i(size_t); \
    extern void __asan_stack_free_##i(uintptr_t, size_t);
KOVA_ASAN_CLASSES(KOVA_ASAN_DECLARE)
#undef KOVA_ASAN_DECLARE

__attribute__((no_sanitize("address", "undefined")))
KOVA_RT void *kova_asan_frame_enter(size_t payload, size_t alignment) {
    // compiler-rt aligns a frame to its class size, malloc to 16: the slots
    // start at most `alignment - 8` past the base pointer's word.
    size_t frame = 40 + (alignment - 8) + payload + 8;
    unsigned cls = 0;
    while (cls < 11 && (64u << cls) < frame) ++cls;
    uintptr_t base = 0;
    switch (cls) {
#define KOVA_ASAN_ALLOC(i) case i: base = __asan_stack_malloc_always_##i(frame); break;
        KOVA_ASAN_CLASSES(KOVA_ASAN_ALLOC)
#undef KOVA_ASAN_ALLOC
    }
    if (!base) {
        base = (uintptr_t)malloc(frame);
        if (!base) kova_panic("cannot allocate sanitizer frame", "native entry");
        cls = 11;
    }
    uintptr_t *header = (uintptr_t *)base;
    header[0] = 0x41B58AB3; // live frame magic in the compiler-rt ASan ABI
    header[1] = (uintptr_t)"1 32 8 5 slots";
    header[2] = (uintptr_t)__builtin_return_address(0);
    header[3] = cls;
    header[4] = frame;
    uintptr_t slots = (base + 40 + alignment - 1) & ~(uintptr_t)(alignment - 1);
    ((uintptr_t *)slots)[-1] = base;
    __asan_poison_memory_region((void *)slots, payload);
    return (void *)slots;
}

__attribute__((no_sanitize("address", "undefined")))
KOVA_RT void kova_asan_frame_leave(void *slots) {
    uintptr_t base = ((uintptr_t *)slots)[-1];
    uintptr_t *header = (uintptr_t *)base;
    unsigned cls = (unsigned)header[3];
    size_t frame = header[4];
    header[0] = 0x45E0360E; // retired frame magic
    switch (cls) {
#define KOVA_ASAN_FREE(i) case i: __asan_stack_free_##i(base, frame); break;
        KOVA_ASAN_CLASSES(KOVA_ASAN_FREE)
#undef KOVA_ASAN_FREE
        default: free((void *)base); break;
    }
}
#undef KOVA_ASAN_CLASSES

KOVA_RT void kova_asan_lifetime(void *slot, size_t size, bool live) {
    if (live) __asan_unpoison_memory_region(slot, size);
    else __asan_poison_memory_region(slot, size);
}

// Most native accesses fit in one eight-byte granule. A zero shadow byte clears the
// entire granule. Use compiler-rt's mapping, including on systems that relocate it;
// before this constructor runs (e.g. a C host's constructor), use the full check. An
// address outside the program's memory, as a garbage pointer's, can have no readable
// shadow byte: the read here then faults, and AddressSanitizer reports a SEGV at the
// shadow's address in this function, its caller the access, where the full check would
// report the access itself.
extern void __asan_get_shadow_mapping(size_t *, size_t *);
static uintptr_t kova_asan_offset;

__attribute__((constructor)) static void kova_asan_mapping(void) {
    size_t scale, offset;
    __asan_get_shadow_mapping(&scale, &offset);
    if (scale == 3) __atomic_store_n(&kova_asan_offset, offset, __ATOMIC_RELAXED);
}

__attribute__((no_sanitize("address", "undefined")))
static inline bool kova_asan_clear(const void *p, size_t size) {
    uintptr_t addr = (uintptr_t)p;
    if (size > 8 - (addr & 7)) return false;
    uintptr_t offset = __atomic_load_n(&kova_asan_offset, __ATOMIC_RELAXED);
    return offset && *(const unsigned char *)(offset + (addr >> 3)) == 0;
}

// Keep the register saves for calling compiler-rt off the common path. It checks
// partial granules and all crossing ranges (unaligned, vector and block accesses).
extern void __asan_loadN(const void *, size_t);
extern void __asan_storeN(const void *, size_t);

__attribute__((noinline, preserve_all, no_sanitize("address", "undefined")))
static void kova_asan_read_range(const void *p, size_t size) {
    __asan_loadN(p, size);
}

__attribute__((noinline, preserve_all, no_sanitize("address", "undefined")))
static void kova_asan_write_range(const void *p, size_t size) {
    __asan_storeN(p, size);
}

__attribute__((preserve_all, no_sanitize("address", "undefined")))
KOVA_EXPORT void kova_asan_read(const void *p, size_t size) {
    if (size && !kova_asan_clear(p, size)) kova_asan_read_range(p, size);
}

__attribute__((preserve_all, no_sanitize("address", "undefined")))
KOVA_EXPORT void kova_asan_write(const void *p, size_t size) {
    if (size && !kova_asan_clear(p, size)) kova_asan_write_range(p, size);
}
