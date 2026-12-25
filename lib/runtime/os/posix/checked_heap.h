// The checking heap's part of the C library's `realpath`, after `core/checked_heap.h`, whose `malloc`
// and `free` every file after it calls.
// libc's `realpath` with no buffer gives memory of libc's, which the runtime hands on as an
// owned string: on, a copy of the heap's. A heap of the runtime's own (`KOVA_SYS_OWN_HEAP`)
// never takes libc's block: the path goes into a buffer here, then into a block of the heap.
static char *kova_heap_realpath(const char *path, char *buf) {
#ifdef KOVA_SYS_OWN_HEAP
    char resolved[PATH_MAX];
    if (buf == NULL) {
        if (realpath(path, resolved) == NULL) return NULL;
        const size_t size = strlen(resolved) + 1;
        char *block = kova_heap_alloc(size, "a path realpath gave");
        if (block != NULL) memcpy(block, resolved, size);
        else errno = ENOMEM;
        return block;
    }
#endif
    char *got = realpath(path, buf);
    if (got == NULL || buf != NULL || !kova_heap_on) return got;
    const size_t n = strlen(got) + 1;
    char *copy = kova_heap_checked_alloc(n, "a path realpath gave", 16);
    if (copy != NULL) memcpy(copy, got, n);
    else errno = ENOMEM;
    (free)(got); // The C library's, which gave it.
    return copy;
}
#define realpath(path, buf) kova_heap_realpath((path), (buf))
