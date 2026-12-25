// Range hooks cover unaligned scalars, vectors and REP copies in bytes.
// Give compiler-rt the native access PC, not the thunk's own return from TSan.
extern void __tsan_read_range_pc(void *, size_t, void *);
extern void __tsan_write_range_pc(void *, size_t, void *);
extern void __tsan_func_entry(void *);
extern void __tsan_func_exit(void);

#define KOVA_TSAN_THUNK __attribute__((preserve_all, disable_sanitizer_instrumentation)) KOVA_EXPORT

KOVA_TSAN_THUNK void kova_tsan_read(void *p, size_t size) {
    if (size) __tsan_read_range_pc(p, size, __builtin_return_address(0));
}

KOVA_TSAN_THUNK void kova_tsan_write(void *p, size_t size) {
    if (size) __tsan_write_range_pc(p, size, __builtin_return_address(0));
}

// Calls past the depth TSan's call stack holds are a stack overflow (`kova_call_depth`).
KOVA_TSAN_THUNK void kova_tsan_enter(void *caller) {
    if (__builtin_expect(++kova_call_depth > KOVA_CALL_DEPTH_MAX, 0)) kova_panic_overflow();
    __tsan_func_entry(caller);
}

KOVA_TSAN_THUNK void kova_tsan_exit(void) {
    --kova_call_depth;
    __tsan_func_exit();
}

#undef KOVA_TSAN_THUNK
