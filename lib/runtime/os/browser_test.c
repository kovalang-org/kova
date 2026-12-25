// A browser's conformance suite: what `os/sys.h` promises, where one thread and JavaScript keep it, and the heap
// and the few C functions of `os/browser/`. `conformance_test.c` has the other systems' suite, which needs threads,
// processes and files. The harness runs each test here in an instance of its own, then each of
// `ends`, whose panic ends one.
#include "object.c"

#include <math.h>
#include <stdio.h>

static const char *const here = "the browser suite";
static int checks, failures;

#define CHECK(ok) check((ok), #ok, __LINE__)
static void check(bool ok, const char *what, int line) {
    checks++;
    if (ok) return;
    if (failures++ < 20) fprintf(stderr, "browser_test.c:%d: failed: %s\n", line, what);
}

#define MS UINT64_C(1000000)
#define PAGE ((size_t)65536)

static uint64_t state = UINT64_C(0x8afc34e562d19b07);
static uint64_t next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state * UINT64_C(0x9e3779b97f4a7c15);
}

// ── The system ──────────────────────────────────────────────────────────────────────────────
static void test_waits(void) {
    // What need not wait doesn't.
    uint32_t word = 1;
    kova_sys_address_wait(&word, 0);
    kova_sys_address_wait_until(&word, 0, UINT64_MAX);
    kova_sys_address_wait_until(&word, 1, kova_sys_monotonic());
    kova_sys_address_wake(&word, 1);
    struct kova_sys_wakeup w;
    CHECK(kova_sys_wakeup_open(&w) == 0);
    kova_sys_wakeup_post(&w);
    kova_sys_wait(&w, NULL, 0, 0);
    kova_sys_wakeup_close(&w);
    CHECK(kova_os_cpu_parallelism(NULL, here) == 1);
}

static void test_locks(void) {
    void *mutex = kova_os_mutex_new(here), *shared = kova_os_rwmutex_new(here);
    int item = 0;
    for (int i = 0; i < 1000; i++) {
        struct kova_native_hold a, b, c;
        CHECK(kova_native_lock_acquire(&a, mutex, &item, 0, here) == &item);
        kova_native_lock_acquire(&b, shared, &item, 1, here);
        kova_native_lock_release(&b);
        kova_native_lock_acquire(&c, shared, &item, 2, here);
        kova_native_lock_release(&c);
        kova_native_lock_release(&a);
    }
    kova_os_mutex_free(mutex, here);
    kova_os_rwmutex_free(shared, here);
}

static void test_clocks(void) {
    const uint64_t a = kova_sys_monotonic();
    uint64_t b = a, last = a;
    // The clock is as coarse as a page lets it be, but it runs, and never back.
    while (b - a < 5 * MS) {
        b = kova_sys_monotonic();
        CHECK(b >= last);
        last = b;
    }
    CHECK(kova_os_clock(NULL, here) >= b);
    int64_t seconds = 0;
    const uint32_t nanos = kova_os_wall(NULL, &seconds, here);
    CHECK(nanos < 1000000000u);
    CHECK(seconds > 1577836800 && seconds < 7258118400);
}

static void test_entropy(void) {
    // More than JavaScript gives at once, every piece of it filled.
    enum { N = 200001 };
    static uint8_t a[N];
    CHECK(kova_sys_entropy(a, 0) == 0);
    CHECK(kova_sys_entropy(a, N) == 0);
    for (size_t at = 0; at + 1000 <= N; at += 1000) {
        size_t zeros = 0;
        for (size_t i = 0; i < 1000; i++) zeros += a[at + i] == 0;
        CHECK(zeros < 100);
    }
    CHECK(memcmp(a, a + 65536, 32) != 0);
    CHECK(strlen(kova_sys_entropy_call()) > 0);
}

static uintptr_t deep(int n) {
    volatile char frame[4096];
    frame[n & 4095] = (char)n;
    if (kova_os_stack_low()) return kova_stack_pointer();
    const uintptr_t low = deep(n + 1);
    frame[(n + 1) & 4095] = 0;
    return low;
}

static void test_stack(void) {
    const struct kova_stack s = kova_sys_stack();
    char here_now;
    CHECK((uintptr_t)&here_now > s.lo && (uintptr_t)&here_now <= s.lo + s.size);
    CHECK(kova_stack_pointer() > s.lo && kova_stack_pointer() <= s.lo + s.size);
    // It lies first, and ends where the data starts: an overflow is a trap.
    CHECK(s.lo < 1024 && s.lo + s.size <= (uintptr_t)&__heap_base);
    CHECK(!kova_os_stack_low());
    CHECK(!kova_os_windows_paths());
    const uintptr_t low = deep(0);
    CHECK(low > s.lo && low < s.lo + s.size);
}

static void test_memory(void) {
    for (int round = 0; round < 3; round++) {
        // Of a small block's size, and more; at any address, and on a page.
        uint8_t *small = kova_sys_map(100, 1);
        for (size_t i = 0; i < 100; i++) CHECK(small[i] == 0);
        memset(small, 0xa5, 100);
        kova_sys_unmap(small, 100);
        uint8_t *p = kova_sys_map(3 * PAGE + 5, round == 0 ? 1 : PAGE);
        CHECK(p != NULL && (round == 0 || (uintptr_t)p % PAGE == 0));
        for (size_t i = 0; i < 3 * PAGE + 5; i++) CHECK(p[i] == 0);
        memset(p, 0xa5, 3 * PAGE + 5);
        kova_sys_drop_pages(p + PAGE, PAGE);
        CHECK(p[PAGE - 1] == 0xa5 && p[2 * PAGE] == 0xa5);
        kova_sys_unmap(p, 3 * PAGE + 5);
    }
    CHECK(kova_sys_page() == PAGE && !KOVA_SYS_CAN_DENY);
    CHECK(kova_sys_alloc_aligned((size_t)PTRDIFF_MAX + 1, 64) == NULL);
    CHECK(kova_sys_readable((uintptr_t)&failures) && !kova_sys_readable(__builtin_wasm_memory_size(0) * PAGE));
}

// ── The heap ────────────────────────────────────────────────────────────────────────────────
#undef malloc
#undef calloc
#undef realloc
#undef free
struct block {
    uint8_t *p;
    size_t n, alignment;
    uint8_t fill;
};

static bool holds(const uint8_t *p, size_t n, uint8_t fill) {
    if (n > 4096) return holds(p, 2048, fill) && holds(p + n - 2048, 2048, fill);
    for (size_t i = 0; i < n; i++)
        if (p[i] != fill) return false;
    return true;
}

static void put(uint8_t *p, size_t n, uint8_t fill) {
    if (n > 4096) {
        put(p, 2048, fill);
        put(p + n - 2048, 2048, fill);
        return;
    }
    memset(p, fill, n);
}

static void test_heap(void) {
    enum { BLOCKS = 600 };
    static struct block blocks[BLOCKS];
    size_t settled = 0;
    for (int turn = 0; turn < 600000; turn++) {
        struct block *b = &blocks[next() % BLOCKS];
        const uint64_t how = next();
        // Mostly small, as programs' are, with every size to 2 MiB.
        const size_t n = (size_t)(next() % (UINT64_C(1) << (how % 32 == 0 ? how >> 8 & 15 ? 17 : 21 : how % 8 == 0 ? 13 : 7)));
        if (b->p == NULL) {
            b->n = n;
            b->fill = (uint8_t)next();
            b->alignment = n <= 8 ? 8 : 16;
            if (how >> 16 & 7) {
                b->p = malloc(n);
            } else if (how >> 19 & 1) {
                b->p = calloc(n, 1);
                CHECK(b->p != NULL);
                for (size_t i = 0; i < n; i++)
                    if (b->p[i] != 0) CHECK(!"calloc gives zeroes"), i = n;
            } else {
                b->alignment = (size_t)1 << (3 + (how >> 20) % 14);
                CHECK(posix_memalign((void **)&b->p, b->alignment, n) == 0);
            }
            CHECK(b->p != NULL && ((uintptr_t)b->p & (b->alignment - 1)) == 0);
            CHECK(kova_sys_usable_size(b->p) >= n);
            put(b->p, n, b->fill);
        } else {
            CHECK(holds(b->p, b->n, b->fill));
            if (how >> 16 & 1) {
                uint8_t *p = realloc(b->p, n);
                CHECK(p != NULL && ((uintptr_t)p & (n <= 8 ? 7 : 15)) == 0 && kova_sys_usable_size(p) >= n);
                const size_t kept = n < b->n ? n : b->n;
                CHECK(holds(p, kept > 2048 && b->n > 4096 ? 2048 : kept, b->fill));
                b->p = p;
                b->n = n;
                put(p, n, b->fill);
            } else {
                free(b->p);
                b->p = NULL;
            }
        }
        // The same load needs little more memory for ever.
        if (turn == 200000) settled = __builtin_wasm_memory_size(0);
    }
    CHECK(__builtin_wasm_memory_size(0) <= settled + settled / 2);
    for (size_t i = 0; i < BLOCKS; i++) free(blocks[i].p);
    // All of it is free again, but one page for each size, as one block shows.
    const size_t pages = __builtin_wasm_memory_size(0);
    void *whole = malloc((pages / 2) * PAGE);
    CHECK(whole != NULL && __builtin_wasm_memory_size(0) == pages);
    free(whole);
}

static void test_heap_limits(void) {
    CHECK(malloc(SIZE_MAX) == NULL && malloc((size_t)PTRDIFF_MAX + 1) == NULL && malloc(SIZE_MAX - PAGE) == NULL);
    CHECK(calloc(PAGE, PAGE) == NULL && calloc(SIZE_MAX, 2) == NULL);
    void *q = malloc(100);
    CHECK(realloc(q, SIZE_MAX) == NULL && realloc(q, (size_t)PTRDIFF_MAX) != NULL);
    // None, aligned to a whole page, still has a byte of its own run.
    void *aligned;
    CHECK(posix_memalign(&aligned, PAGE, 0) == 0 && kova_sys_usable_size(aligned) > 0);
    free(aligned);
    CHECK(posix_memalign(&aligned, 2 * PAGE, 1) != 0);
    void *zero = malloc(0);
    CHECK(zero != NULL);
    free(zero);
    free(NULL);
}

// Most of what 32 bits can name: addresses past the middle, and a grow that the engine refuses.
static void test_heap_whole(void) {
    const size_t big = (size_t)1 << 30;
    uint8_t *blocks[4];
    int n = 0;
    while (n < 4 && (blocks[n] = malloc(big)) != NULL) {
        blocks[n][0] = blocks[n][big - 1] = (uint8_t)(n + 1);
        n++;
    }
    CHECK(n == 3);
    for (int i = 0; i < n; i++) CHECK(blocks[i][0] == i + 1 && blocks[i][big - 1] == i + 1);
    CHECK(n == 3 && (uintptr_t)blocks[2] > (uintptr_t)PTRDIFF_MAX);
    // Little by little, to the last page.
    size_t held = 0;
    void **last = NULL;
    for (void **p; (p = malloc(1 << 20)) != NULL; held++) {
        *p = last;
        last = p;
    }
    CHECK(held > 900 && __builtin_wasm_memory_size(0) >= 65535 - 16);
    CHECK(malloc(1 << 20) == NULL);
    // A copy, a search and a string there.
    uint8_t *high = (uint8_t *)last;
    CHECK((uintptr_t)high > (uintptr_t)3 << 30);
    memset(high, 'x', 5000);
    memmove(high + 7, high, 4000);
    high[4500] = 'y';
    CHECK(kova_os_find_byte(high, 5000, 'y', here) == 4500);
    kova_string s = KOVA_STRING(high + 4498, 5);
    CHECK(memcmp(s.ptr, "xxyxx", 5) == 0);
    for (int i = 0; i < n; i++) free(blocks[i]);
    CHECK(malloc(100) != NULL && malloc(big) != NULL);
}

// ── C's functions ───────────────────────────────────────────────────────────────────────────
static int by_byte(const void *a, const void *b) {
    return *(const uint8_t *)a - *(const uint8_t *)b;
}

static void test_bytes(void) {
    // Copies either way over themselves, and fills, across the length where the engine's own take over.
    static uint8_t a[2000], b[2000];
    for (size_t n = 0; n < 700; n = n < 40 ? n + 1 : n + 37) {
        for (size_t from = 600; from < 616; from += 5) {
            for (size_t to = 0; to < 1300; to += 13) {
                for (size_t i = 0; i < sizeof a; i++) a[i] = b[i] = (uint8_t)(i * 31 + n);
                for (size_t i = 0; i < n; i++) b[to + i] = (uint8_t)((from + i) * 31 + n);
                memmove(a + to, a + from, n);
                CHECK(memcmp(a, b, sizeof a) == 0);
            }
        }
        memset(a, 1, sizeof a);
        memset(a + 100, 0x1fe, n);
        CHECK(a[99] == 1 && a[100 + n] == 1 && holds(a + 100, n, 0xfe));
    }
    for (size_t n = 0; n < 300; n++) {
        for (size_t i = 0; i < n; i++) a[i] = (uint8_t)next();
        qsort(a, n, 1, by_byte);
        bool sorted = true;
        for (size_t i = 1; i < n; i++) sorted = sorted && a[i - 1] <= a[i];
        CHECK(sorted);
    }
    CHECK(memchr("abc", 'c', 3) != NULL && memchr("abc", 'd', 3) == NULL && strlen("four") == 4);
    CHECK(strcmp("a", "b") < 0 && strcmp("\xff", "a") > 0 && strcmp("a", "a") == 0 && *strchr("abc", 'b') == 'b' && strchr("a", 'z') == NULL);
}

static double of_bits(uint64_t bits) {
    double v;
    memcpy(&v, &bits, 8);
    return v;
}

static uint64_t digest;
static void add(double v) {
    uint64_t bits;
    memcpy(&bits, &v, 8);
    digest = (digest ^ (v != v ? 1 : bits)) * UINT64_C(0x100000001b3);
    digest ^= digest >> 29;
}

static void add_wide(unsigned __int128 v) {
    digest = (digest ^ (uint64_t)v) * UINT64_C(0x100000001b3) ^ (uint64_t)(v >> 64);
}

// The same calls gave this digest with glibc on x86-64.
static void test_numbers(void) {
    digest = 0;
    for (int i = 0; i < 300000; i++) {
        // Exponents near 1, or any; a third number near the product.
        const uint64_t mask = i % 2 ? UINT64_C(0x800fffffffffffff) : UINT64_MAX, middle = i % 2 ? UINT64_C(0x3f0) + i % 32 : 0;
        const double x = of_bits((next() & mask) | middle << 52), y = of_bits((next() & mask) | middle << 52);
        const double z = i % 3 ? -x * y * (1 + (double)(next() % 5) * 0x1p-52) : of_bits(next());
        add(fma(x, y, z));
        add(fmaf((float)x, (float)y, (float)z));
        add(fmod(x, y));
        add(fmodf((float)x, (float)y));
        add(round(x * 16) + roundf((float)y * 16));
        add(floor(x * 16) + ceilf((float)y * 16));
        add(rint(x * 16) + truncf((float)y * 16));
        const unsigned __int128 a = ((unsigned __int128)next() << 64 | next()) >> next() % 128, b = ((unsigned __int128)next() << 64 | next()) >> next() % 127 | 1;
        const __int128 c = (__int128)a, d = (__int128)(b >> 1 | 1);
        add_wide(a * b);
        add_wide(a / b);
        add_wide(a % b);
        add_wide((unsigned __int128)(c / d));
        add_wide((unsigned __int128)(c % d));
        add_wide(a << i % 128 ^ (unsigned __int128)(c >> i % 128));
    }
    CHECK(digest == UINT64_C(0x286581a214587a3a));
}

static void test_text(void) {
    char got[64], want[400];
    CHECK(snprintf(got, sizeof got, "%d %05d|%-4s|%3u|%x|%zu|%%%c", -12, 34, "ab", 7u, 0xbeefu, sizeof got, 'z') == 29 &&
          strcmp(got, "-12 00034|ab  |  7|beef|64|%z") == 0);
    CHECK(snprintf(got, sizeof got, "%p", (void *)0xfffe0010) == 10 && strcmp(got, "0xfffe0010") == 0);
    CHECK(snprintf(got, 4, "%s", "longer") == 6 && strcmp(got, "lon") == 0);
    CHECK(snprintf(got, sizeof got, "%.*f %.*e", 2, 0.125, 3, 123456.0) == 14 && strcmp(got, "0.12 1.235e+05") == 0);
    CHECK(strtoull("18446744073709551615", NULL, 10) == UINT64_MAX && atoi("-15x") == -15);
    // The runtime's own digits, against `snprintf`'s, which come from exact ones.
    kova_string out = {0};
    for (int i = 0; i < 100000; i++) {
        const double v = of_bits(i % 2 ? next() : (next() & UINT64_C(0x800fffffffffffff)) | (943 + next() % 256) << 52);
        const int places = (int)(next() % 24);
        if (v != v || __builtin_isinf(v)) continue;
        const int n = snprintf(want, sizeof want, "%.*f", places, v);
        out.len = 0;
        kova_native_fmt_fixed(&out, v, places);
        CHECK(out.len == (size_t)n && memcmp(out.ptr, want, out.len) == 0);
    }
    kova_drop_string(&out);
}

// Whole lines or not, and in order: the harness has the text this gives.
static void test_print(void) {
    const uint8_t text[] = "one\ntwo, \xc3\xa9 and";
    CHECK(kova_os_print_write(NULL, false, text, 13, here) == 0);
    CHECK(kova_os_print_write(NULL, true, (const uint8_t *)"apart\xff\n", 7, here) == 0);
    // From the middle of a character; above, a byte that is none.
    CHECK(kova_os_print_write(NULL, false, text + 13, sizeof text - 14, here) == 0);
    CHECK(kova_os_print_write(NULL, false, NULL, 0, here) == 0);
}

#ifdef KOVA_LINK_CHECKED_HEAP
static void test_checked(void) {
    // A stale write is found when the program ends, and what it still holds.
    CHECK(kova_heap_check_end());
    uint8_t *p = kova_resize(NULL, 100, 1, "a.kova:1");
    kova_heap_free(p);
    CHECK(kova_heap_check_end());
    p[3] = 1;
    CHECK(!kova_heap_check_end());
    p[3] = KOVA_HEAP_POISON;
    p = kova_resize(NULL, (size_t)1 << 20, 1, "b.kova:2");
    uint8_t *q = kova_resize(p, (size_t)2 << 20, 1, "b.kova:2");
    CHECK(q != p && p[0] == KOVA_HEAP_POISON && !kova_heap_check_end());
    kova_heap_free(q);
    CHECK(kova_heap_check_end());
}
#endif

// ── What ends an instance ───────────────────────────────────────────────────────────────────
static void end_panic(void) {
    kova_panic("the reason", "c.kova:3");
}

static void end_deadlock(void) {
    void *chan = kova_os_chan_new(0, here);
    kova_os_chan_receive(chan, NULL, NULL, "d.kova:4");
}

// Nothing is left to wake them as the last task ends, off `main`'s stack.
static bool waits(void *chan, void *result, const char *at) {
    (void)result;
    (void)at;
    kova_os_sleep(NULL, NULL, MS, here);
    if (*(void **)chan != NULL) kova_os_chan_receive(*(void **)chan, NULL, NULL, here);
    return false;
}

static void *no_cap[2];

static void spawn_waits(struct kova_group *g, void *chan, const char *at) {
    void *task = kova_native_task_prepare(g, &chan, sizeof chan, NULL, 0, at, 0, 0, 16, 0);
    kova_native_task_enqueue(g, task, waits, at, NULL, NULL, NULL, NULL, 0, 0);
}

static void end_deadlock_later(void) {
    void *chan = kova_os_chan_new(0, here);
    struct kova_group *g = kova_core_group_open(no_cap, SIZE_MAX, true, here);
    spawn_waits(g, chan, here);
    spawn_waits(g, NULL, here);
    kova_os_chan_receive(chan, NULL, NULL, "e.kova:5");
}

// As in a call by the page, or in a library's, which no browser suspends.
static void end_page_waits(void) {
    kova_page_leave();
    kova_os_chan_receive(kova_os_chan_new(0, here), NULL, NULL, "j.kova:3");
}

static void end_too_many(void) {
    void *chan = kova_os_chan_new(0, here);
    struct kova_group *g = kova_core_group_open(no_cap, SIZE_MAX, true, here);
    for (int i = 0; i < KOVA_PAGE_STACKS; i++) spawn_waits(g, chan, here);
    spawn_waits(g, chan, "i.kova:9");
    kova_os_chan_receive(chan, NULL, NULL, here);
}

static void end_memory(void) {
    kova_resize(NULL, (size_t)PTRDIFF_MAX, 2, "f.kova:6");
}

static void end_memory_full(void) {
    for (void *last = NULL;;) {
        void **p = kova_resize(NULL, 1 << 28, 1, "g.kova:7");
        *p = last;
        last = p;
    }
}

static void end_nested(void) {
    kova_panic_first = NULL;
    kova_panic("nested", "there");
}

static void end_twice(void) {
    kova_panic_first = end_nested;
    kova_panic("outer", "there");
}

static void end_abort(void) {
    kova_sys_abort();
}

__attribute__((noinline)) static int over(int n) {
    volatile char frame[16384];
    frame[n & 16383] = (char)n;
    return n < 0 ? 0 : over(n + 1) + frame[0];
}

static void end_stack(void) {
    over(0);
}

#ifdef KOVA_LINK_CHECKED_HEAP
static void end_double_free(void) {
    void *p = kova_resize(NULL, 24, 1, "h.kova:8");
    kova_heap_free(p);
    kova_heap_free(p);
}

static void end_foreign_free(void) {
    kova_heap_free((void *)8);
}
#endif

#define EXPORT(name) __attribute__((export_name(#name), used))

#define TEST(name) {#name, test_##name}
static const struct {
    const char *name;
    void (*run)(void);
} tests[] = {
    TEST(waits), TEST(locks), TEST(clocks), TEST(entropy), TEST(stack), TEST(memory), TEST(heap), TEST(heap_limits),
    TEST(heap_whole), TEST(bytes), TEST(numbers), TEST(text), TEST(print),
#ifdef KOVA_LINK_CHECKED_HEAP
    TEST(checked),
#endif
};

// `says`: the first line of what it leaves.
#define END(name, says) {#name, end_##name, says}
static const struct {
    const char *name;
    void (*run)(void);
    const char *says;
} ends[] = {
    END(panic, "panic: the reason at c.kova:3"),
    END(deadlock, "panic: a deadlock: every task waits for another, so none can go on at d.kova:4"),
    END(deadlock_later, "panic: a deadlock: every task waits for another, so none can go on at e.kova:5"),
    END(page_waits, "panic: this call has to wait, and it came from the page, which can't wait at j.kova:3"),
    END(too_many, "panic: 1,500 tasks wait already, the most that a page can hold: start fewer at once, as by `limit: n` on the `taskgroup` at i.kova:9"),
    END(memory, "panic: out of memory at f.kova:6"),
    END(memory_full, "panic: out of memory at g.kova:7"),
    END(twice, "panic: nested at there"),
    END(abort, ""),
    END(stack, ""),
#ifdef KOVA_LINK_CHECKED_HEAP
    END(double_free, "panic: double free (a block of 24 bytes allocated at h.kova:8) at (unknown)"),
    END(foreign_free, "panic: free of 0x8, which is no block the heap gave out at (unknown)"),
#endif
};

EXPORT(test_count) int test_count(void) {
    return sizeof tests / sizeof *tests;
}

EXPORT(test_name) const char *test_name(int i) {
    return tests[i].name;
}

// How many of its checks failed.
EXPORT(test_run) int test_run(int i) {
    kova_start();
    tests[i].run();
    return failures;
}

EXPORT(test_checks) int test_checks(void) {
    return checks;
}

EXPORT(end_count) int end_count(void) {
    return sizeof ends / sizeof *ends;
}

EXPORT(end_name) const char *end_name(int i) {
    return ends[i].name;
}

EXPORT(end_says) const char *end_says(int i) {
    return ends[i].says;
}

EXPORT(end_run) void end_run(int i) {
    kova_start();
    ends[i].run();
}
