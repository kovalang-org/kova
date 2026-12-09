// Extended alignment for typed storage. The pointer is still an ordinary
// allocation of the active heap: it uses the same free and leak accounting.
#ifdef KOVA_CHECKED_HEAP
KOVA_RT
#else
static __attribute__((unused))
#endif
void *kova_resize_aligned(void *p, size_t n, size_t stride, const char *at, size_t alignment) {
    if (stride != 0 && n > SIZE_MAX / stride) kova_panic("out of memory", at);
    size_t bytes = n * stride;
    if (bytes == 0) bytes = 1;
#ifdef KOVA_CHECKED_HEAP
    if (kova_heap_on) {
        void *q = kova_heap_checked_resize(p, bytes, at, alignment);
        if (q == NULL) kova_panic("out of memory", at);
        return q;
    }
#endif
    // In the static bundle mimalloc provides both posix_memalign and
    // realloc: it accepts its own aligned pointers but need not preserve
    // extended alignment. The system allocator has the same contract. Repair
    // using exactly the new extent, without knowing the allocator's old
    // extent or changing the representation of a pointer. A large block
    // moved by `kova_heap_grow` is aligned already.
    if (p != NULL) {
        p = kova_heap_grow(p, bytes, alignment);
        if (p == NULL) kova_panic("out of memory", at);
        if (((uintptr_t)p & (alignment - 1)) == 0) return p;
    }
    void *q;
    if (posix_memalign(&q, alignment, bytes) != 0) kova_panic("out of memory", at);
    if (p != NULL) {
        memcpy(q, p, bytes);
        free(p);
    }
    return q;
}
