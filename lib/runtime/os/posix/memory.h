// The memory calls of `os/sys.h` that the POSIX systems share. After the heap of the runtime's own
// (`os/posix/heap.h`), whose `posix_memalign` an aligned block takes where there is one.

KOVA_SYS size_t kova_sys_page(void) {
    return (size_t)sysconf(_SC_PAGESIZE);
}

// `posix_memalign` leaves `p` alone when it fails (POSIX.1-2008 TC2), so the caller's test for NULL
// is the only one.
KOVA_SYS void *kova_sys_alloc_aligned(size_t n, size_t alignment) {
    void *p = NULL;
    (void)!posix_memalign(&p, alignment, n);
    return p;
}

// A mapping starts on a page and no more, so a larger alignment maps the slack too, then unmaps it
// at both ends: `n` is whole pages there, so each end is on a page.
KOVA_SYS void *kova_sys_map(size_t n, size_t alignment) {
    const size_t page = kova_sys_page(), extra = alignment > page ? alignment - page : 0;
    if (n > SIZE_MAX - extra) return NULL;
    uint8_t *p = mmap(NULL, n + extra, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (p == MAP_FAILED) return NULL;
    if (extra != 0) {
        const size_t skip = (0 - (uintptr_t)p) & (alignment - 1);
        if (skip != 0) (void)munmap(p, skip);
        p += skip;
        if (skip != extra) (void)munmap(p + n, extra - skip);
    }
#ifdef MADV_NOHUGEPAGE
    (void)madvise(p, n, MADV_NOHUGEPAGE);
#endif
    return p;
}

KOVA_SYS void kova_sys_unmap(void *p, size_t n) {
    (void)munmap(p, n);
}
