// Resizing a large block of the bundled heap (written static executables, and the macOS
// runtime's own heap, `os/darwin/heap.h`: mimalloc) without holding two copies of it.
// mimalloc's realloc moves a block it can't keep in place by allocating the new one, copying
// the whole old one and only then freeing it: for that moment
// both are resident, and the freed one stays resident until the heap purges it. glibc moves a
// large block with mremap and never holds both. To avoid the extra copy in memory, a move of
// `KOVA_HEAP_MOVE_MIN` bytes or more copies a chunk at a time and gives each copied page of
// the old block back to the system as it goes, then the rest of it: its contents are dead,
// and when the heap hands the block out again its pages fault back in, zeroed. The peak is the
// larger block plus a chunk. The cost: a program that grows such a block again and again
// faults its pages in each time, as glibc's own large blocks do. A smaller block, a resize to
// one, and a resize realloc keeps in place are realloc's. Only the old block's pages are given
// back: mimalloc keeps a block over 64 KiB alone in its page, its metadata outside the page.
// The pages go back by `kova_sys_drop_pages`, which on macOS maps fresh ones over them.
// Other routes link the host's allocator (glibc remaps) or a sanitizer's: plain realloc. A
// static link with the checking heap (Zig's backing allocator) resizes through it, never here.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(KOVA_BUNDLED_HEAP) || defined(KOVA_SYS_OWN_HEAP)
#define KOVA_HEAP_MOVE_MIN ((size_t)4 << 20)
#define KOVA_HEAP_MOVE_CHUNK ((size_t)1 << 20)

// Give back the pages wholly inside `[*from, to)`, `*from` page-aligned, and move `*from` up.
// `mask` is the page size less one: the system's, which isn't 4 KiB everywhere (arm64 Linux
// may run 16 or 64 KiB pages), and a range that doesn't start on a page is refused.
static __attribute__((unused)) void kova_heap_give_back(uintptr_t *from, uintptr_t to, uintptr_t mask) {
    to &= ~mask;
    if (to <= *from) return;
    kova_sys_drop_pages((void *)*from, to - *from);
    *from = to;
}

// A resize of the block at `p` (or none) to `n` bytes, over `KOVA_HEAP_MOVE_MIN`.
static __attribute__((noinline, unused)) void *kova_heap_grow_large(void *p, size_t n, size_t alignment) {
    const size_t old = p == NULL ? 0 : kova_sys_usable_size(p);
    // realloc keeps a block that still fits with at most half of it unused (mimalloc's rule).
    if (old < KOVA_HEAP_MOVE_MIN || (n <= old && n >= old / 2)) return realloc(p, n);
    void *q = NULL;
    if (alignment <= 16) q = malloc(n);
    else if (posix_memalign(&q, alignment, n) != 0) q = NULL;
    if (q == NULL) return NULL;
    const size_t keep = old < n ? old : n;
    const uintptr_t at = (uintptr_t)p;
    // Asked here, beside a copy of megabytes, never on the path of an ordinary resize.
    const uintptr_t mask = (uintptr_t)sysconf(_SC_PAGESIZE) - 1;
    uintptr_t given = (at + mask) & ~mask;
    for (size_t done = 0; done < keep;) {
        const size_t step = keep - done < KOVA_HEAP_MOVE_CHUNK ? keep - done : KOVA_HEAP_MOVE_CHUNK;
        memcpy((uint8_t *)q + done, (const uint8_t *)p + done, step);
        done += step;
        kova_heap_give_back(&given, at + done, mask);
    }
    kova_heap_give_back(&given, at + old, mask);
    free(p);
    return q;
}

// `p` (or none) resized to `n` bytes; a block it moves to is aligned to `alignment`, a power
// of two of at least 16. NULL when out of memory, `p` still live. Most resizes are small:
// they cost a compare, and never ask the heap for the old block's size. A shrink to a small
// block is realloc's too: its copy is small, and the freed block is the heap's to keep.
__attribute__((unused)) static inline void *kova_heap_grow(void *p, size_t n, size_t alignment) {
    if (__builtin_expect(n <= KOVA_HEAP_MOVE_MIN, 1)) return realloc(p, n);
    return kova_heap_grow_large(p, n, alignment);
}
#else
#define kova_heap_grow(p, n, alignment) realloc((p), (n))
#endif
