// The heap of a program with no C library: `malloc` and its kin over `memory.grow`, for one thread.
// Small, as every visitor of a page downloads it, and freed memory serves blocks of any size again, as an
// instance's memory never shrinks.
//
// Memory is runs of 64 KiB pages, each with a header in its first 32 bytes. A run of one page holds blocks
// of one size, up to `KOVA_HEAP_SMALL`; a larger block has a run of its own. A page whose blocks are all
// free goes back to the free runs, and a free run joins its neighbours. Only this file may grow the
// memory: the heap finds a run's neighbours by its length.

#define KOVA_RUN_BYTES ((size_t)65536)
// The most pages in all: the address where the last one ends still fits a pointer.
#define KOVA_RUN_LIMIT 65535
#define KOVA_RUN_HEADER 32
#define KOVA_HEAP_SMALL 28672
#define KOVA_HEAP_SIZES 40

struct kova_run {
    // The first free block, which holds the address of the next; NULL in a run not of small blocks.
    void *free;
    // The blocks in use, and `KOVA_RUN_FULL` while the run is off its size's list.
    uint32_t used;
    // The bytes of each block, or `KOVA_RUN_LARGE` or `KOVA_RUN_FREE`.
    uint32_t size;
    // Its neighbours on its size's list, or on a list of free runs.
    struct kova_run *next, *prev;
    uint32_t pages;
    // The pages of the free run just before this one; 0 where the run before is in use.
    uint32_t before;
    // Of small blocks: how far into the run some were handed out. A free run: whether every byte after
    // its header is zero, as the engine gave it.
    uint32_t mark;
};
_Static_assert(sizeof(struct kova_run) == KOVA_RUN_HEADER, "a run's header");

#define KOVA_RUN_FREE 0
#define KOVA_RUN_LARGE 1
#define KOVA_RUN_FULL 0x80000000u

// The head of each size's list serves the next block. Every other run on a list has a free block, and one
// that has none is on no list. This one stands for an empty list, and has none either.
static struct kova_run kova_run_none;
#define KOVA_FOUR(x) x, x, x, x
static struct kova_run *kova_heap_heads[KOVA_HEAP_SIZES] = {
    KOVA_FOUR(KOVA_FOUR(&kova_run_none)), KOVA_FOUR(KOVA_FOUR(&kova_run_none)), KOVA_FOUR(&kova_run_none), KOVA_FOUR(&kova_run_none),
};
// The free runs, by the power of two of their pages, and which lists aren't empty.
static struct kova_run *kova_heap_runs[16];
static uint32_t kova_heap_run_lists;
// Where the last run ends, 0 before the first, and the pages of the run there if it is free.
static uintptr_t kova_heap_end;
static uint32_t kova_heap_end_free;
extern uint8_t __heap_base[];

// 8, then every 16 bytes to 128, then four sizes to each power of two.
static inline uint32_t kova_heap_size_index(size_t n) {
    if (n <= 128) return n <= 8 ? 0 : (uint32_t)(n + 15) >> 4;
    const uint32_t log = 31 - (uint32_t)__builtin_clz((uint32_t)n - 1);
    return 9 + (log - 7) * 4 + (((uint32_t)n - 1) >> (log - 2) & 3);
}

static uint32_t kova_heap_index_size(uint32_t i) {
    if (i <= 8) return i == 0 ? 8 : i * 16;
    return (5 + ((i - 9) & 3)) << (5 + (i - 9) / 4);
}

// The run of a block: a small one lies inside its page, and a large one in its run's first page or, where
// it is aligned to a whole page, at the start of the second.
static inline struct kova_run *kova_run_of(const void *p) {
    return (struct kova_run *)(((uintptr_t)p - 1) & ~(KOVA_RUN_BYTES - 1));
}

static struct kova_run *kova_run_after(const struct kova_run *r, uint32_t pages) {
    return (struct kova_run *)((uintptr_t)r + pages * KOVA_RUN_BYTES);
}

static void kova_run_unlink(struct kova_run **head, struct kova_run *r) {
    if (r->next != NULL) r->next->prev = r->prev;
    if (r->prev != NULL) r->prev->next = r->next;
    else *head = r->next;
}

static void kova_run_link(struct kova_run **head, struct kova_run *r) {
    r->prev = NULL;
    r->next = *head;
    if (r->next != NULL) r->next->prev = r;
    *head = r;
}

// Tells the run after `r` how many free pages end where it starts.
static void kova_run_tell(const struct kova_run *r, uint32_t free) {
    struct kova_run *next = kova_run_after(r, r->pages);
    if ((uintptr_t)next == kova_heap_end) kova_heap_end_free = free;
    else next->before = free;
}

static uint32_t kova_run_list(uint32_t pages) {
    return 31 - (uint32_t)__builtin_clz(pages);
}

// Takes a free run off its list.
static void kova_run_take(struct kova_run *r) {
    const uint32_t i = kova_run_list(r->pages);
    kova_run_unlink(&kova_heap_runs[i], r);
    if (kova_heap_runs[i] == NULL) kova_heap_run_lists &= ~(1u << i);
}

// Makes `r` a free run, joined with those on either side; `zero`: every byte after its header is.
static void kova_run_give(struct kova_run *r, bool zero) {
    struct kova_run *const next = kova_run_after(r, r->pages);
    if ((uintptr_t)next != kova_heap_end && next->size == KOVA_RUN_FREE) {
        kova_run_take(next);
        r->pages += next->pages;
        zero = zero && next->mark;
        if (zero) *next = (struct kova_run){0};
    }
    if (r->before != 0) {
        struct kova_run *const prev = (struct kova_run *)((uintptr_t)r - r->before * KOVA_RUN_BYTES);
        kova_run_take(prev);
        prev->pages += r->pages;
        zero = zero && prev->mark;
        if (zero) *r = (struct kova_run){0};
        r = prev;
    }
    r->free = NULL;
    r->size = KOVA_RUN_FREE;
    r->mark = zero;
    const uint32_t i = kova_run_list(r->pages);
    kova_run_link(&kova_heap_runs[i], r);
    kova_heap_run_lists |= 1u << i;
    kova_run_tell(r, r->pages);
}

// Keeps the first `pages` of `r`, which is on no list, and frees the rest.
static void kova_run_cut(struct kova_run *r, uint32_t pages, bool zero) {
    if (r->pages == pages) {
        kova_run_tell(r, 0);
        return;
    }
    struct kova_run *const rest = kova_run_after(r, pages);
    rest->pages = r->pages - pages;
    rest->before = 0;
    r->pages = pages;
    kova_run_give(rest, zero);
}

// Makes the memory larger by a free run at its end that, with the one there now, has `pages` or more.
// False where the engine gives no more.
static bool kova_heap_more(uint32_t pages) {
    // What the instance starts with beyond its data is the first run.
    if (kova_heap_end == 0) kova_heap_end = ((uintptr_t)__heap_base + KOVA_RUN_BYTES - 1) & ~(KOVA_RUN_BYTES - 1);
    const uint32_t end = (uint32_t)(kova_heap_end / KOVA_RUN_BYTES), want = end - kova_heap_end_free;
    uint32_t have = (uint32_t)__builtin_wasm_memory_size(0);
    if (pages > KOVA_RUN_LIMIT - want) return false;
    if (have < want + pages) {
        // An eighth more than now, at least 1 MiB, so that a program that grows asks seldom: a page is backed
        // only once it is touched. Where that is refused, no more than it needs.
        const uint32_t need = want + pages - have, spare = KOVA_RUN_LIMIT - have, eighth = have / 8 < 16 ? 16 : have / 8;
        const uint32_t ask = eighth < need ? need : eighth > spare ? spare : eighth;
        if (__builtin_wasm_memory_grow(0, ask) != SIZE_MAX) have += ask;
        else if (ask > need && __builtin_wasm_memory_grow(0, need) != SIZE_MAX) have += need;
        else return false;
    }
    struct kova_run *const r = (struct kova_run *)kova_heap_end;
    r->pages = have - end;
    r->before = kova_heap_end_free;
    kova_heap_end = have * KOVA_RUN_BYTES;
    kova_run_give(r, true);
    return true;
}

// A free run of at least `pages`, or NULL.
static struct kova_run *kova_run_find(uint32_t pages) {
    const uint32_t i = kova_run_list(pages);
    for (struct kova_run *r = kova_heap_runs[i]; r != NULL; r = r->next)
        if (r->pages >= pages) return r;
    const uint32_t longer = kova_heap_run_lists & ~((2u << i) - 1);
    return longer == 0 ? NULL : kova_heap_runs[__builtin_ctz(longer)];
}

// Frees the page each size keeps for its next block, where all of its blocks are free.
static void kova_heap_collect(void) {
    for (uint32_t i = 0; i < KOVA_HEAP_SIZES; i++) {
        struct kova_run *const r = kova_heap_heads[i];
        if (r == &kova_run_none || r->used != 0) continue;
        kova_heap_heads[i] = r->next != NULL ? r->next : &kova_run_none;
        if (r->next != NULL) r->next->prev = NULL;
        kova_run_give(r, false);
    }
}

// A run of `pages`, its `mark` still a free run's, or NULL when out of memory.
static struct kova_run *kova_run_new(uint32_t pages) {
    struct kova_run *r = kova_run_find(pages);
    if (r == NULL) {
        kova_heap_collect();
        r = kova_run_find(pages);
    }
    if (r == NULL) {
        if (!kova_heap_more(pages)) return NULL;
        r = kova_run_find(pages);
    }
    kova_run_take(r);
    kova_run_cut(r, pages, r->mark);
    return r;
}

// The pages of a run with `n` bytes from `offset`; `n` is at most `PTRDIFF_MAX`.
static uint32_t kova_run_pages(size_t n, size_t offset) {
    return (uint32_t)((n + offset + KOVA_RUN_BYTES - 1) / KOVA_RUN_BYTES);
}

// A block with a run of its own, `offset` bytes into it.
static void *kova_heap_large(size_t n, size_t offset) {
    if (n > PTRDIFF_MAX) return NULL;
    struct kova_run *const r = kova_run_new(kova_run_pages(n, offset));
    if (r == NULL) return NULL;
    // One block in use, so that `free` finds its last.
    r->used = 1;
    r->size = KOVA_RUN_LARGE;
    return (uint8_t *)r + offset;
}

// A block of the size numbered `i`, whose list's head has none free.
__attribute__((noinline)) static void *kova_heap_refill(uint32_t i) {
    const uint32_t size = kova_heap_index_size(i);
    struct kova_run *r = kova_heap_heads[i];
    if (r != &kova_run_none && r->mark + size > KOVA_RUN_BYTES) {
        // Full: the next one's turn.
        r->used |= KOVA_RUN_FULL;
        r = r->next;
        if (r != NULL) r->prev = NULL;
        kova_heap_heads[i] = r != NULL ? r : &kova_run_none;
    }
    if (r == NULL || r == &kova_run_none) {
        r = kova_run_new(1);
        if (r == NULL) return NULL;
        r->used = 0;
        r->size = size;
        r->next = r->prev = NULL;
        // A power of two's blocks are aligned to it (`posix_memalign`).
        r->mark = (size & (size - 1)) == 0 && size > KOVA_RUN_HEADER ? size : KOVA_RUN_HEADER;
        kova_heap_heads[i] = r;
    }
    if (r->free == NULL) {
        // About 4 KiB of blocks at a time, so that a page is touched as it is used.
        void **last = &r->free;
        const uint32_t stop = r->mark + 4096;
        do {
            void **const block = (void **)((uintptr_t)r + r->mark);
            *last = block;
            last = block;
            r->mark += size;
        } while (r->mark < stop && r->mark + size <= KOVA_RUN_BYTES);
        *last = NULL;
    }
    void **const p = r->free;
    r->free = *p;
    r->used++;
    return p;
}

#ifdef KOVA_PLAIN_HEAP
// At -Os Clang folds large allocations and the size lookup into malloc. Without them,
// both calls with known sizes in the binary trees benchmark fit V8's inlining budget.
__attribute__((minsize))
#endif
void *malloc(size_t n) {
    if (n > KOVA_HEAP_SMALL) return kova_heap_large(n, KOVA_RUN_HEADER);
    const uint32_t i = kova_heap_size_index(n);
    struct kova_run *const r = kova_heap_heads[i];
    void **const p = r->free;
    if (__builtin_expect(p == NULL, 0)) return kova_heap_refill(i);
    r->free = *p;
    r->used++;
    return p;
}

// The last block of `r` was freed, or the first since it was full.
__attribute__((noinline)) static void kova_heap_freed(struct kova_run *r) {
    if (r->size == KOVA_RUN_LARGE) {
        kova_run_give(r, false);
        return;
    }
    struct kova_run **const head = &kova_heap_heads[kova_heap_size_index(r->size)];
    if (r->used & KOVA_RUN_FULL) {
        // After the head, which goes on serving.
        r->used &= ~KOVA_RUN_FULL;
        struct kova_run *const first = *head;
        if (first == &kova_run_none) {
            r->next = r->prev = NULL;
            *head = r;
        } else {
            kova_run_link(&first->next, r);
            r->prev = first;
        }
    } else if (r != *head) {
        // The head stays, for a program that frees its one block and asks again.
        kova_run_unlink(head, r);
        kova_run_give(r, false);
    }
}

void free(void *p) {
    if (p == NULL) return;
    struct kova_run *const r = kova_run_of(p);
    *(void **)p = r->free;
    r->free = p;
    // 0, or `KOVA_RUN_FULL` and at least 1, as a full run has two blocks or more.
    if (__builtin_expect((int32_t)(--r->used - 1) < 0, 0)) kova_heap_freed(r);
}

KOVA_SYS size_t kova_sys_usable_size(void *p) {
    const struct kova_run *r = kova_run_of(p);
    return r->size == KOVA_RUN_LARGE ? (uintptr_t)r + r->pages * KOVA_RUN_BYTES - (uintptr_t)p : r->size;
}

void *calloc(size_t n, size_t size) {
    if (size != 0 && n > SIZE_MAX / size) return NULL;
    n *= size;
    void *p = malloc(n);
    // A large block of memory the engine has just given is zero, and stays untouched.
    if (p != NULL && !(n > KOVA_HEAP_SMALL && kova_run_of(p)->mark)) memset(p, 0, n);
    return p;
}

// Makes the run `r` of a large block `pages` long where it lies, or returns false.
static bool kova_run_stretch(struct kova_run *r, uint32_t pages) {
    if (pages <= r->pages) {
        kova_run_cut(r, pages, false);
        return true;
    }
    const struct kova_run *next = kova_run_after(r, r->pages);
    // The last run, but for a free one, grows with the memory.
    const bool last = (uintptr_t)next + kova_heap_end_free * KOVA_RUN_BYTES == kova_heap_end;
    if (last && kova_heap_end_free < pages - r->pages && !kova_heap_more(pages - r->pages)) return false;
    if ((uintptr_t)next == kova_heap_end || next->size != KOVA_RUN_FREE || next->pages < pages - r->pages) return false;
    kova_run_take((struct kova_run *)next);
    r->pages += next->pages;
    kova_run_cut(r, pages, next->mark);
    return true;
}

void *realloc(void *p, size_t n) {
    if (p == NULL) return malloc(n);
    const size_t old = kova_sys_usable_size(p);
    struct kova_run *const r = kova_run_of(p);
    if (r->size == KOVA_RUN_LARGE) {
        if (n > PTRDIFF_MAX) return NULL;
        if (n > KOVA_HEAP_SMALL && kova_run_stretch(r, kova_run_pages(n, (uintptr_t)p - (uintptr_t)r))) return p;
    } else if (n <= old && n >= old / 2) {
        return p;
    }
    void *q = malloc(n);
    if (q == NULL) return NULL;
    memcpy(q, p, old < n ? old : n);
    free(p);
    return q;
}

// `alignment`: a power of two, to 64 KiB. Resizing the block keeps only an ordinary block's.
int posix_memalign(void **p, size_t alignment, size_t n) {
    if (alignment > KOVA_RUN_BYTES) return 22; // EINVAL
    void *q;
    if (alignment <= 16) {
        q = malloc(n < alignment ? alignment : n);
    } else if (n <= KOVA_HEAP_SMALL / 2 && alignment <= KOVA_HEAP_SMALL / 2) {
        // The next power of two, whose blocks are aligned to it.
        if (n < alignment) n = alignment;
        q = malloc((size_t)1 << (32 - __builtin_clz((uint32_t)n - 1)));
    } else {
        // A byte at least: at a whole page into its run, a block of none would be the next run's header.
        q = kova_heap_large(n == 0 ? 1 : n, alignment);
    }
    if (q == NULL) return 12; // ENOMEM
    *p = q;
    return 0;
}
