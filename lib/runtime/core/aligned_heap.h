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
    if (p == NULL) {
        p = kova_sys_alloc_aligned(bytes, alignment);
        if (p == NULL) kova_panic("out of memory", at);
        return p;
    }
    // Every heap's realloc accepts a block of kova_sys_alloc_aligned's, but
    // need not preserve its extended alignment. Repair using exactly the new
    // extent, without knowing the allocator's old extent or changing the
    // representation of a pointer. A large block moved by `kova_heap_grow`
    // is aligned already.
    p = kova_heap_grow(p, bytes, alignment);
    if (p == NULL) kova_panic("out of memory", at);
    if (((uintptr_t)p & (alignment - 1)) == 0) return p;
    void *q = kova_sys_alloc_aligned(bytes, alignment);
    if (q == NULL) kova_panic("out of memory", at);
    memcpy(q, p, bytes);
    free(p);
    return q;
}
