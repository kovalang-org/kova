// The checking heap of native runs and executables (`--internal-checked-heap`): `object.c`
// routes the runtime's `malloc`, `calloc`, `realloc` and `free` through it.
// A system-cc executable fixes the mode at link time; the hosted helper and pure
// static entry may turn it on with `kova_heap_check_start` before any runtime code runs, never
// off again. Off, calls use libc. On, each block knows its size and the site that allocated
// it (the `at` of `kova_alloc`/`kova_resize`, else `kova_heap_runtime`), and each site counts
// the blocks it holds:
// - a free of no block, or of one already freed, panics, naming the block's site;
// - a resize always moves the block, so a view of the old one is a use of freed memory;
// - a freed block is held in a capped quarantine before the C library gets it back: a small
//   one filled with `KOVA_HEAP_POISON`, checked as it leaves (a write after the free panics);
//   a guarded one protected against access, so a later read or write faults, and the fault
//   names the block (`kova_heap_fault`);
// - `kova_heap_check_end`, after the test or `main` returns, reports each site whose blocks
//   are still held, and any write to a quarantined block.
// Guarded = its own pages: every block of `KOVA_HEAP_LARGE` bytes or more, and a sample of the
// rest (each site's first `KOVA_HEAP_FIRST` blocks, then one in `KOVA_HEAP_EVERY`), at most
// `KOVA_HEAP_GUARDED` small ones live at once: json allocates millions, and a page for each
// would cost gigabytes. Where the system can't deny memory (`KOVA_SYS_CAN_DENY`) none is guarded. A
// small block carries its header in front of it; a guarded one's is in a table, so a freed one
// needs no access. Under AddressSanitizer this mode stays off: its allocator does the same, for
// all C.
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define KOVA_CHECKED_HEAP 1

__attribute__((noreturn)) static void kova_panic_here(const char *reason, const char *at);
// The diagnostics use the runtime's site and signal-safe panic output.
static const char *kova_heap_line(void);
__attribute__((noreturn)) static void kova_heap_signal_panic(const char *reason);

#define KOVA_HEAP_POISON 0xdf
// A guarded block's mapping is whole pages of the system's size, which isn't 4 KiB everywhere
// (arm64 Linux may run 16 or 64 KiB pages): asked as each block is mapped. Every page size is a
// multiple of this one, so each guarded block starts on it: the guard lookup's quick test.
#define KOVA_HEAP_MIN_PAGE ((uintptr_t)4096)
#define KOVA_HEAP_LARGE ((size_t)16 << 10)
#define KOVA_HEAP_FIRST 32
#define KOVA_HEAP_EVERY 128
#define KOVA_HEAP_GUARDED 4096
// The quarantine: entries, poisoned bytes and guarded mappings it holds at most.
#define KOVA_HEAP_HELD ((size_t)1 << 16)
#define KOVA_HEAP_HELD_BYTES ((size_t)32 << 20)
#define KOVA_HEAP_HELD_GUARDED 8192
// A small block's header's tag: its address xor one of these, live or freed.
#define KOVA_HEAP_LIVE_TAG ((uintptr_t)0x6b6f76616c697665u)
#define KOVA_HEAP_FREED_TAG ((uintptr_t)0x6b6f766166726565u)

// The site of an allocation the runtime makes for itself, with no `at` of the program's.
static const char kova_heap_runtime[] = "the runtime";
// These blocks belong to process-lifetime services, not the program. Compare by identity.
static const char kova_heap_thread_site[] = "a runtime thread record";
static const char kova_heap_reaper_site[] = "the reaper of std::process";
// A directory read can stall after any allocation, even after its caller
// has left. Charge these to the program only when it accepts the listing.
static const char kova_heap_snapshot_site[] = "a directory snapshot";

// A site and what it holds; allocated once, so a block may point to it.
struct kova_heap_site {
    const char *site;
    size_t made, live, live_bytes;
    // Of the live ones, those the runtime keeps for the process's life (including abandoned jobs).
    size_t kept, kept_bytes;
};

// In front of each small block, keeping its alignment: the last of the `1 << front` bytes between the
// start of the heap's block and this one's.
struct kova_heap_header {
    uintptr_t tag;
    size_t size;
    struct kova_heap_site *site;
    bool kept;
    uint8_t front;
};
_Static_assert((sizeof(struct kova_heap_header) & (sizeof(struct kova_heap_header) - 1)) == 0 && sizeof(struct kova_heap_header) >= 16,
               "the least `front` is the header alone");

// A guarded block, or one the quarantine holds. `p` 0 is an empty slot of the table.
struct kova_heap_block {
    uintptr_t p;
    size_t size;
    struct kova_heap_site *site;
    // The length of its own mapping when it is guarded, else 0.
    size_t mapped;
    bool freed, kept;
    // A small one's, as in its header, which a write to the freed block may have changed.
    uint8_t front;
};

#ifdef KOVA_LINK_CHECKED_HEAP
// Initializers may allocate before main (glibc's, an INITFIRST library's before executable
// preinit; dyld's): all allocator state the first allocation needs is static, none set up.
static const bool kova_heap_on = true;
#elif defined(KOVA_PLAIN_HEAP) // A build without this mode, for its size.
static const bool kova_heap_on = false;
#else
static bool kova_heap_on;
#endif
// The heap's lock, a `kova_word_lock`, comes after the runtime's locks are defined
// (`checked_heap_roots.h`, which says who may take it).
static void kova_heap_lock_take(void);
static void kova_heap_lock_release(void);
// Guarded blocks, live and held: open addressing, linear probing, keyed by address.
static struct kova_heap_block *kova_heap_guards;
static size_t kova_heap_guards_mask, kova_heap_guards_used;
static struct kova_heap_site **kova_heap_sites;
static size_t kova_heap_sites_mask, kova_heap_sites_used;
static size_t kova_heap_guarded_live;
// The quarantine, oldest first, a ring, accessed under the heap lock.
#ifdef KOVA_LINK_CHECKED_HEAP
static struct kova_heap_block kova_heap_held[KOVA_HEAP_HELD];
#else
static struct kova_heap_block *kova_heap_held;
#endif
static size_t kova_heap_held_first, kova_heap_held_count, kova_heap_held_bytes, kova_heap_held_guarded;

// Only finite post-completion work, registered before the owner can observe completion
// (`checked_heap_roots.h`). Do not join service threads, in particular a DNS lookup cancelled by
// its caller.
static void kova_heap_finish_begin(void);
static void kova_heap_finish_end(void);
static void kova_heap_finish_wait(void);

// Separate atomic observations for the signal handler. Never read the mutable quarantine
// there, or lock/spin: the signal can interrupt the thread writing this very slot.
struct kova_heap_fault_range {
    uintptr_t version, p;
    size_t mapped, size;
    const char *site;
};
#ifdef KOVA_LINK_CHECKED_HEAP
static struct kova_heap_fault_range kova_heap_ranges[KOVA_HEAP_HELD];
#else
static struct kova_heap_fault_range *kova_heap_ranges;
#endif
#define KOVA_HEAP_LOAD(field) __atomic_load_n(&(field), __ATOMIC_SEQ_CST)
#define KOVA_HEAP_STORE(field, v) __atomic_store_n(&(field), (v), __ATOMIC_SEQ_CST)

static void kova_heap_publish_range(size_t k, const struct kova_heap_block *b) {
    struct kova_heap_fault_range *r = &kova_heap_ranges[k];
    const uintptr_t version = KOVA_HEAP_LOAD(r->version);
    KOVA_HEAP_STORE(r->version, version + 1);
    KOVA_HEAP_STORE(r->mapped, b == NULL ? 0 : b->mapped);
    if (b != NULL) {
        KOVA_HEAP_STORE(r->p, b->p);
        KOVA_HEAP_STORE(r->size, b->size);
        KOVA_HEAP_STORE(r->site, b->site->site);
    }
    KOVA_HEAP_STORE(r->version, version + 2);
}

static size_t kova_heap_hash(uintptr_t p, size_t mask) {
    uint64_t h = (uint64_t)p * 0x9e3779b97f4a7c15u;
    return (size_t)(h ^ (h >> 29)) & mask;
}

static struct kova_heap_block *kova_heap_guard(uintptr_t p) {
    if (kova_heap_guards == NULL || (p & (KOVA_HEAP_MIN_PAGE - 1)) != 0) return NULL;
    for (size_t i = kova_heap_hash(p, kova_heap_guards_mask);; i = (i + 1) & kova_heap_guards_mask) {
        if (kova_heap_guards[i].p == p) return &kova_heap_guards[i];
        if (kova_heap_guards[i].p == 0) return NULL;
    }
}

static bool kova_heap_guard_insert(struct kova_heap_block b) {
    if (kova_heap_guards == NULL || (kova_heap_guards_used + 1) * 2 > kova_heap_guards_mask + 1) {
        const size_t cap = kova_heap_guards == NULL ? 1024 : 2 * (kova_heap_guards_mask + 1);
        struct kova_heap_block *grown = calloc(cap, sizeof *grown);
        if (grown == NULL) return false;
        if (kova_heap_guards != NULL)
            for (size_t i = 0; i <= kova_heap_guards_mask; i++) {
                if (kova_heap_guards[i].p == 0) continue;
                size_t k = kova_heap_hash(kova_heap_guards[i].p, cap - 1);
                while (grown[k].p != 0) k = (k + 1) & (cap - 1);
                grown[k] = kova_heap_guards[i];
            }
        free(kova_heap_guards);
        kova_heap_guards = grown;
        kova_heap_guards_mask = cap - 1;
    }
    size_t i = kova_heap_hash(b.p, kova_heap_guards_mask);
    while (kova_heap_guards[i].p != 0) i = (i + 1) & kova_heap_guards_mask;
    kova_heap_guards[i] = b;
    kova_heap_guards_used++;
    return true;
}

// Removes the block at `slot`, moving back each later one its probe may pass.
static void kova_heap_guard_remove(struct kova_heap_block *slot) {
    size_t i = (size_t)(slot - kova_heap_guards);
    const size_t mask = kova_heap_guards_mask;
    kova_heap_guards[i].p = 0;
    kova_heap_guards_used--;
    for (size_t j = (i + 1) & mask; kova_heap_guards[j].p != 0; j = (j + 1) & mask) {
        const size_t home = kova_heap_hash(kova_heap_guards[j].p, mask);
        // Whether `home` lies cyclically in (i, j]: then the block stays.
        const bool stays = i <= j ? (i < home && home <= j) : (i < home || home <= j);
        if (stays) continue;
        kova_heap_guards[i] = kova_heap_guards[j];
        kova_heap_guards[j].p = 0;
        i = j;
    }
}

// The record of `site`, made on its first block; NULL out of memory.
static struct kova_heap_site *kova_heap_site_of(const char *site) {
    // The heap's first block: from now on a fork finds the heap whole.
    if (kova_heap_sites == NULL) kova_sys_at_fork(kova_heap_lock_take, kova_heap_lock_release);
    if (kova_heap_sites == NULL || (kova_heap_sites_used + 1) * 2 > kova_heap_sites_mask + 1) {
        const size_t cap = kova_heap_sites == NULL ? 256 : 2 * (kova_heap_sites_mask + 1);
        struct kova_heap_site **grown = calloc(cap, sizeof *grown);
        if (grown == NULL) return NULL;
        if (kova_heap_sites != NULL)
            for (size_t i = 0; i <= kova_heap_sites_mask; i++) {
                if (kova_heap_sites[i] == NULL) continue;
                size_t k = kova_heap_hash((uintptr_t)kova_heap_sites[i]->site, cap - 1);
                while (grown[k] != NULL) k = (k + 1) & (cap - 1);
                grown[k] = kova_heap_sites[i];
            }
        free(kova_heap_sites);
        kova_heap_sites = grown;
        kova_heap_sites_mask = cap - 1;
    }
    size_t i = kova_heap_hash((uintptr_t)site, kova_heap_sites_mask);
    while (kova_heap_sites[i] != NULL && kova_heap_sites[i]->site != site) i = (i + 1) & kova_heap_sites_mask;
    if (kova_heap_sites[i] == NULL) {
        struct kova_heap_site *s = calloc(1, sizeof *s);
        if (s == NULL) return NULL;
        s->site = site;
        kova_heap_sites[i] = s;
        kova_heap_sites_used++;
    }
    return kova_heap_sites[i];
}

// A report about a block: printed as a panic, after the lock is let go.
__attribute__((noreturn, cold, noinline)) static void kova_heap_fail(const char *what, size_t size, const struct kova_heap_site *site) {
    char reason[512];
    kova_heap_lock_release();
    if (site != NULL)
        snprintf(reason, sizeof reason, "%s (a block of %zu byte%s allocated at %s)", what, size, size == 1 ? "" : "s", site->site);
    else
        snprintf(reason, sizeof reason, "%s", what);
    kova_panic_here(reason, kova_heap_line());
}

// Whether a byte of the `n` at `p` isn't poison.
static bool kova_heap_written(const uint8_t *p, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (p[i] != KOVA_HEAP_POISON) return true;
    return false;
}

// Gives the oldest block of the quarantine back, checking that nothing wrote to it.
static void kova_heap_release_oldest(void) {
    const struct kova_heap_block b = kova_heap_held[kova_heap_held_first];
    // The fault handler must not take a later mapping at this address for the block.
    if (b.mapped != 0) kova_heap_publish_range(kova_heap_held_first, NULL);
    kova_heap_held_first = (kova_heap_held_first + 1) % KOVA_HEAP_HELD;
    kova_heap_held_count--;
    if (b.mapped != 0) {
        kova_heap_held_guarded--;
        struct kova_heap_block *slot = kova_heap_guard(b.p);
        if (slot != NULL) kova_heap_guard_remove(slot);
        kova_sys_unmap((void *)b.p, b.mapped);
        return;
    }
    kova_heap_held_bytes -= b.size;
    if (kova_heap_written((const uint8_t *)b.p, b.size))
        kova_heap_fail("write to freed memory, found as it left the quarantine", b.size, b.site);
    free((uint8_t *)b.p - ((size_t)1 << b.front));
}

static void *kova_heap_checked_alloc(size_t n, const char *site_text, size_t alignment) {
    if (n == 0) n = 1;
    kova_heap_lock_take();
    struct kova_heap_site *site = kova_heap_site_of(site_text != NULL ? site_text : kova_heap_runtime);
    // C can't index a larger object; under it, a header or rounding up to a page can't overflow.
    if (site == NULL || n > (size_t)PTRDIFF_MAX) {
        kova_heap_lock_release();
        return NULL;
    }
    const bool kept = site_text == kova_heap_snapshot_site;
    const bool large = n >= KOVA_HEAP_LARGE;
    const size_t made = site->made++;
    const bool sampled = made < KOVA_HEAP_FIRST || made % KOVA_HEAP_EVERY == 0;
    void *p = NULL;
    // An extended alignment takes room in front of a small block, so such a block is guarded even
    // between samples.
    if (KOVA_SYS_CAN_DENY && (alignment > 16 || large || (sampled && kova_heap_guarded_live < KOVA_HEAP_GUARDED))) {
        const size_t page = kova_sys_page();
        const size_t len = (n + page - 1) & ~(page - 1);
        void *m = kova_sys_map(len, alignment);
        if (m != NULL && kova_heap_guard_insert((struct kova_heap_block){(uintptr_t)m, n, site, len, false, kept, 0})) {
            p = m;
            if (!large) kova_heap_guarded_live++;
        } else if (m != NULL) {
            kova_sys_unmap(m, len);
        }
    }
    if (p == NULL) {
        const size_t front = alignment > sizeof(struct kova_heap_header) ? alignment : sizeof(struct kova_heap_header);
        // What a C heap gives a block of any size: 16 is for one of a multiple of 16 where a pointer has 4 bytes.
        uint8_t *base = alignment <= 2 * sizeof(void *) ? malloc(front + n) : kova_sys_alloc_aligned(front + n, alignment);
        if (base != NULL) {
            p = base + front;
            ((struct kova_heap_header *)p)[-1] = (struct kova_heap_header){
                (uintptr_t)p ^ KOVA_HEAP_LIVE_TAG, n, site, kept, (uint8_t)__builtin_ctzll(front)};
        }
    }
    if (p != NULL) {
        site->live++;
        site->live_bytes += n;
        if (kept) {
            site->kept++;
            site->kept_bytes += n;
        }
    }
    kova_heap_lock_release();
    return p;
}

// Looking at a foreign pointer's tag can fault before we know it isn't ours. Record just
// that load so the signal handler can diagnose it instead of mistaking it for stack overflow.
KOVA_LOCAL(uintptr_t, kova_heap_reading_tag)
#define kova_heap_reading_tag (*kova_heap_reading_tag_here())
KOVA_LOCAL(const char *, kova_heap_tag_op)
#define kova_heap_tag_op (*kova_heap_tag_op_here())

__attribute__((noreturn)) static void kova_heap_bad_block(const char *what, void *p) {
    char text[160];
    snprintf(text, sizeof text, "%s of %p, which is no block the heap gave out", what, p);
    kova_heap_fail(text, 0, NULL);
}

// The exact live block at `p`, with the lock held; panics for anything else.
static struct kova_heap_block kova_heap_live(void *p, const char *what) {
    struct kova_heap_block *g = kova_heap_guard((uintptr_t)p);
    if (g != NULL) {
        if (g->freed) kova_heap_fail(strcmp(what, "free") == 0 ? "double free" : "resize of freed memory", g->size, g->site);
        return *g;
    }
    if (((uintptr_t)p & 15) != 0 || (uintptr_t)p <= sizeof(struct kova_heap_header)) kova_heap_bad_block(what, p);
    const struct kova_heap_header *h = (const void *)((uintptr_t)p - sizeof *h);
    KOVA_HEAP_STORE(kova_heap_tag_op, what);
    KOVA_HEAP_STORE(kova_heap_reading_tag, (uintptr_t)h);
    const uintptr_t tag = __atomic_load_n(&h->tag, __ATOMIC_RELAXED);
    KOVA_HEAP_STORE(kova_heap_reading_tag, 0);
    if (tag == ((uintptr_t)p ^ KOVA_HEAP_FREED_TAG))
        kova_heap_fail(strcmp(what, "free") == 0 ? "double free" : "resize of freed memory", h->size, h->site);
    if (tag != ((uintptr_t)p ^ KOVA_HEAP_LIVE_TAG)) kova_heap_bad_block(what, p);
    return (struct kova_heap_block){(uintptr_t)p, h->size, h->site, 0, false, h->kept, h->front};
}

// A cancelled job may still be in libc at program exit. Its eventual free
// is still checked. A snapshot moves the other way when the caller takes it.
static void kova_heap_job_block(void *p, bool kept) {
    if (!kova_heap_on || p == NULL) return;
    kova_heap_lock_take();
    struct kova_heap_block b = kova_heap_live(p, "keep");
    if (b.mapped != 0) kova_heap_guard(b.p)->kept = kept;
    else ((struct kova_heap_header *)p - 1)->kept = kept;
    if (kept) {
        b.site->kept++;
        b.site->kept_bytes += b.size;
    } else {
        b.site->kept--;
        b.site->kept_bytes -= b.size;
    }
    kova_heap_lock_release();
}

static void kova_heap_checked_free(void *p) {
    kova_heap_lock_take();
    struct kova_heap_block b = kova_heap_live(p, "free");
    while (kova_heap_held_count > 0 &&
           (kova_heap_held_count == KOVA_HEAP_HELD ||
            kova_heap_held_bytes + (b.mapped == 0 ? b.size : 0) > KOVA_HEAP_HELD_BYTES ||
            (b.mapped != 0 && kova_heap_held_guarded == KOVA_HEAP_HELD_GUARDED)))
        kova_heap_release_oldest();
    b.freed = true;
    b.site->live--;
    b.site->live_bytes -= b.size;
    if (b.kept) {
        b.site->kept--;
        b.site->kept_bytes -= b.size;
    }
    const size_t k = (kova_heap_held_first + kova_heap_held_count) % KOVA_HEAP_HELD;
    if (b.mapped != 0) {
        kova_heap_guard(b.p)->freed = true;
        if (b.size < KOVA_HEAP_LARGE) kova_heap_guarded_live--;
        // Publish before making access fault, not after it.
        kova_heap_publish_range(k, &b);
        if (!kova_sys_deny(p, b.mapped)) kova_heap_fail("can't protect a freed block", b.size, b.site);
        kova_heap_held_guarded++;
    } else if (b.size > KOVA_HEAP_HELD_BYTES) {
        // The system can't deny memory, or gave none to guard, and this block alone would exceed the
        // whole poison budget.
        free((uint8_t *)p - ((size_t)1 << b.front));
        kova_heap_lock_release();
        return;
    } else {
        ((struct kova_heap_header *)p - 1)->tag = (uintptr_t)p ^ KOVA_HEAP_FREED_TAG;
        memset(p, KOVA_HEAP_POISON, b.size);
        kova_heap_held_bytes += b.size;
    }
    kova_heap_held[k] = b;
    kova_heap_held_count++;
    kova_heap_lock_release();
}

static void *kova_heap_checked_resize(void *p, size_t n, const char *site, size_t alignment) {
    if (p == NULL) return kova_heap_checked_alloc(n, site, alignment);
    kova_heap_lock_take();
    const size_t old = kova_heap_live(p, "resize").size;
    kova_heap_lock_release();
    void *q = kova_heap_checked_alloc(n, site, alignment);
    if (q == NULL) return NULL;
    memcpy(q, p, old < n ? old : n);
    kova_heap_checked_free(p);
    return q;
}

__attribute__((unused)) static inline void *kova_heap_alloc(size_t n, const char *site) {
    if (__builtin_expect(kova_heap_on, 0)) return kova_heap_checked_alloc(n, site, 16);
    return malloc(n);
}

__attribute__((unused)) static inline void *kova_heap_calloc(size_t n, size_t size, const char *site) {
    if (!__builtin_expect(kova_heap_on, 0)) return calloc(n, size);
    if (size != 0 && n > SIZE_MAX / size) return NULL;
    void *p = kova_heap_checked_alloc(n * size, site, 16);
    if (p != NULL) memset(p, 0, n * size);
    return p;
}

__attribute__((unused)) static inline void *kova_heap_resize(void *p, size_t n, const char *site) {
    if (__builtin_expect(kova_heap_on, 0)) return kova_heap_checked_resize(p, n, site, 16);
    return kova_heap_grow(p, n, 16);
}

__attribute__((unused)) static inline void kova_heap_free(void *p) {
    if (p == NULL) return;
    if (__builtin_expect(kova_heap_on, 0)) kova_heap_checked_free(p);
    else free(p);
}

// Format a fault without stdio or allocator calls: the instruction may have faulted
// inside libc while it holds its own locks. Only the runtime's write-based panic path runs.
__attribute__((noreturn)) static void kova_heap_use_after_free(size_t size, const char *site) {
    char reason[512] = "read or write of freed memory (a block of ";
    char *p = reason + sizeof "read or write of freed memory (a block of " - 1;
    char digits[3 * sizeof(size_t)];
    size_t n = 0;
    const char *tail = size == 1 ? " byte allocated at " : " bytes allocated at ";
    do { digits[n++] = '0' + size % 10; } while ((size /= 10) != 0);
    while (n != 0) *p++ = digits[--n];
    while (*tail != 0) *p++ = *tail++;
    while (*site != 0 && p < reason + sizeof reason - 2) *p++ = *site++;
    *p++ = ')';
    *p = 0;
    kova_heap_signal_panic(reason);
}

// Called by the runtime handler before the stack-overflow check. An unrelated fault
// continues down the original runtime path, without dropping or reinstalling our handler.
static void kova_heap_fault(uintptr_t addr) {
    if (!kova_heap_on) return;
    const uintptr_t tag = KOVA_HEAP_LOAD(kova_heap_reading_tag);
    if (tag != 0 && addr - tag < sizeof(uintptr_t))
        kova_heap_signal_panic(strcmp(KOVA_HEAP_LOAD(kova_heap_tag_op), "free") == 0 ?
            "free of an address which is no block the heap gave out" :
            "resize of an address which is no block the heap gave out");
    for (size_t k = 0; k < KOVA_HEAP_HELD; k++) {
        const struct kova_heap_fault_range *r = &kova_heap_ranges[k];
        const uintptr_t version = KOVA_HEAP_LOAD(r->version);
        if ((version & 1) || addr - KOVA_HEAP_LOAD(r->p) >= KOVA_HEAP_LOAD(r->mapped)) continue;
        const size_t size = KOVA_HEAP_LOAD(r->size);
        const char *site = KOVA_HEAP_LOAD(r->site);
        if (KOVA_HEAP_LOAD(r->version) == version) kova_heap_use_after_free(size, site);
    }
}

#ifdef KOVA_PLAIN_HEAP
KOVA_RT bool kova_heap_check_start(void) {
    return false;
}
#elif !defined(KOVA_LINK_CHECKED_HEAP)
// Called once, before the runtime allocates: a libc block given out before this would
// not belong to the checking heap. The normal runtime startup installs the fault handler.
KOVA_RT bool kova_heap_check_start(void) {
    if (kova_heap_on) return false;
    kova_heap_held = calloc(KOVA_HEAP_HELD, sizeof *kova_heap_held);
    if (kova_heap_held == NULL) return false;
    kova_heap_ranges = calloc(KOVA_HEAP_HELD, sizeof *kova_heap_ranges);
    if (kova_heap_ranges == NULL) {
        free(kova_heap_held);
        return false;
    }
    kova_heap_on = true;
    return true;
}
#endif

static bool kova_heap_site_leaks(const struct kova_heap_site *s) {
    return s != NULL && s->live > s->kept && s->site != kova_heap_thread_site && s->site != kova_heap_reaper_site;
}

static int kova_heap_by_site(const void *a, const void *b) {
    return strcmp((*(struct kova_heap_site *const *)a)->site, (*(struct kova_heap_site *const *)b)->site);
}

static void kova_heap_report_leak(struct kova_diag *d, size_t blocks, size_t bytes, const char *site) {
    char block_digits[KOVA_DIAG_DIGITS], byte_digits[KOVA_DIAG_DIGITS];
    KOVA_DIAG_RECORD(d, kova_diag_text("heap check: leak: "), kova_diag_uint(block_digits, blocks),
                     kova_diag_text(blocks == 1 ? " block (" : " blocks ("), kova_diag_uint(byte_digits, bytes),
                     kova_diag_text(bytes == 1 ? " byte) allocated at " : " bytes) allocated at "),
                     kova_diag_text(site), kova_diag_text(", never freed\n"));
}

// Frees what the table of `fs::Lock`s keeps only for reuse (`core/locks.h`).
KOVA_SYS void kova_fslocks_release_idle(void);
#ifdef KOVA_CPU_FIBERS
static void kova_poll_release_idle(void);
#endif

// After the test or `main` returns: true when no block is held and nothing wrote to freed
// memory; else the report is on standard error, a line per site.
KOVA_RT bool kova_heap_check_end(void) {
    if (!kova_heap_on) return true;
    kova_fslocks_release_idle();
#ifdef KOVA_CPU_FIBERS
    kova_poll_release_idle();
#endif
    kova_heap_lock_take();
    kova_heap_finish_wait();
    bool clean = true;
    struct kova_diag d = {0};
    for (size_t k = 0; k < kova_heap_held_count; k++) {
        const struct kova_heap_block b = kova_heap_held[(kova_heap_held_first + k) % KOVA_HEAP_HELD];
        if (b.mapped != 0 || !kova_heap_written((const uint8_t *)b.p, b.size)) continue;
        char digits[KOVA_DIAG_DIGITS];
        KOVA_DIAG_RECORD(&d, kova_diag_text("heap check: write to freed memory (a block of "),
                         kova_diag_uint(digits, b.size),
                         kova_diag_text(b.size == 1 ? " byte allocated at " : " bytes allocated at "),
                         kova_diag_text(b.site->site), kova_diag_text(")\n"));
        clean = false;
    }
    size_t n = 0;
    struct kova_heap_site **held = kova_heap_sites_used == 0 ? NULL : malloc(kova_heap_sites_used * sizeof *held);
    for (size_t i = 0; kova_heap_sites != NULL && i <= kova_heap_sites_mask; i++) {
        struct kova_heap_site *s = kova_heap_sites[i];
        if (!kova_heap_site_leaks(s)) continue;
        if (held != NULL) held[n++] = s;
        else {
            kova_heap_report_leak(&d, s->live - s->kept, s->live_bytes - s->kept_bytes, s->site);
            clean = false;
        }
    }
    if (n > 1) qsort(held, n, sizeof *held, kova_heap_by_site);
    // One line per text: C may write one string literal twice.
    for (size_t i = 0; i < n;) {
        size_t j = i, blocks = 0, bytes = 0;
        for (; j < n && strcmp(held[j]->site, held[i]->site) == 0; j++) {
            blocks += held[j]->live - held[j]->kept;
            bytes += held[j]->live_bytes - held[j]->kept_bytes;
        }
        kova_heap_report_leak(&d, blocks, bytes, held[i]->site);
        clean = false;
        i = j;
    }
    free(held);
    kova_heap_lock_release();
    return clean;
}

// The runtime's C below allocates through this heap. A function with no `at` of its own
// names `kova_heap_runtime`'s, the one at file scope.
static const char *const at = kova_heap_runtime;
#undef malloc
#undef calloc
#undef realloc
#undef free
#define malloc(n) kova_heap_alloc((n), at)
#define calloc(n, size) kova_heap_calloc((n), (size), at)
#define realloc(p, n) kova_heap_resize((p), (n), at)
#define free(p) kova_heap_free(p)
