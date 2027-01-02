// The bundled heap's Kova patch (vendor/mimalloc/README.kova.md): emptied segments kept per thread,
// touched spans first, released at thread exit. Each mode runs in its own process and aborts on a wrong
// byte; run against the shipped archive and against the same tree built with MI_DEBUG=3.
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <unistd.h>

static int scale = 1;          // `small`: a smaller workload for the MI_DEBUG=3 build
static const char *mode = "";  // argv[1], named in a failure

static void *alloc(size_t n) {
    void *p = malloc(n);
    if (!p) abort();
    return p;
}

static void expect(int ok, const char *what) {
    if (!ok) {
        fprintf(stderr, "heap_kept %s: %s\n", mode, what);
        abort();
    }
}

// A true answer must cover the link word too. Check before writing anything,
// then dirty the entire run, not just the words the free lists overwrite.
extern _Bool kova__mi_fresh_zero(void *);
extern void mi_collect(_Bool);

static void *release_batch(void *data) {
    void **blocks = data;
    for (unsigned i = 0; i < 16; i++) free(blocks[(i * 5) % 16]);
    return NULL;
}

// A new block, zeroed if the heap doesn't say it is, checked and left dirty. Counts the answer.
static unsigned char *zeroed(size_t n, unsigned *yes, unsigned *no) {
    unsigned char *p = alloc(n);
    if (kova__mi_fresh_zero(p)) ++*yes;
    else {
        ++*no;
        memset(p, 0, n);
    }
    for (size_t j = 0; j < n; j++) expect(!p[j], "dirty byte after zero fill");
    memset(p, 0xa5, n);
    return p;
}

// Each freed block's page keeps a live one, so the page isn't initialized again: only collecting
// its freed blocks can take back its answer. 64 KiB, as a larger block has a page to itself. On a
// thread of its own, whose segment is new.
static void *held_pages(void *arg) {
    void *blocks[16];
    unsigned yes = 0, no = 0;
    for (unsigned round = 0; round < 4; round++) {
        for (unsigned i = 0; i < 16; i++)
            if (!round || i % 4) blocks[i] = zeroed(65536, &yes, &no);
        for (unsigned i = 0; i < 16; i++)
            if (i % 4) free(blocks[i]);
    }
    for (unsigned i = 0; i < 16; i += 4) free(blocks[i]);
    expect(scale == 1 ? yes && no : !yes, "unexpected heap zero answers in held pages");
    return arg;
}

static void fresh(void) {
    static const size_t sizes[] = {
        65536, 65537, 70000, 81920, 98303, 131071, 131072, 131073,
        196608, 262144, 300000, 524289, 1048576, 2097153, 8388609, 33554433,
    };
    void *blocks[16];
    unsigned yes = 0, no = 0;
    pthread_t t;
    expect(!pthread_create(&t, NULL, held_pages, NULL), "spawn");
    expect(!pthread_join(t, NULL), "join");
    for (unsigned round = 0; round < 8; round++) {
        for (unsigned i = 0; i < 16; i++) blocks[i] = zeroed(sizes[(i + round) % 16], &yes, &no);
        if (round % 2) {
            expect(!pthread_create(&t, NULL, release_batch, blocks), "spawn");
            expect(!pthread_join(t, NULL), "join");
        } else {
            for (unsigned i = 16; i; i--) free(blocks[i - 1]);
        }
        if (round % 3 == 2) mi_collect(1);
    }
    expect(scale == 1 ? yes && no : !yes, "unexpected heap zero answers");
}

static long status_kib(const char *key) {
    FILE *f = fopen("/proc/self/status", "r");
    expect(f != NULL, "open /proc/self/status");
    char line[256];
    long v = -1;
    size_t n = strlen(key);
    while (fgets(line, sizeof line, f))
        if (!strncmp(line, key, n) && line[n] == ':') v = atol(line + n + 1);
    fclose(f);
    expect(v >= 0, key);
    return v;
}

static void fill(unsigned char *p, size_t n, unsigned seed) {
    p[0] = (unsigned char)seed;
    p[n / 2] = (unsigned char)(seed >> 8);
    p[n - 1] = (unsigned char)(seed >> 16);
}

static void check(const unsigned char *p, size_t n, unsigned seed) {
    expect(p[0] == (unsigned char)seed && p[n / 2] == (unsigned char)(seed >> 8) &&
               p[n - 1] == (unsigned char)(seed >> 16),
           "block contents changed");
}

// One size class over and over: the emptied segment is taken again, not a fresh one.
static void churn(void) {
    static const size_t sizes[] = {48 << 10, 100 << 10, 1 << 20};
    for (size_t s = 0; s < sizeof sizes / sizeof *sizes; s++)
        for (int i = 0; i < 20000 / scale; i++) {
            unsigned char *p = alloc(sizes[s]);
            fill(p, sizes[s], (unsigned)i);
            check(p, sizes[s], (unsigned)i);
            free(p);
        }
    expect(status_kib("VmHWM") < 32 * 1024, "churn peak RSS over 32 MiB");
}

// Purging discards the physical pages, not the request for huge pages. Give the block a
// request even on a host with none free, then reuse it for a few blocks of each size.
static void sparse_reuse(void) {
    if (getpagesize() != 4096) return;
    enum { huge = 2 << 20 };
    void *pin = alloc(64);  // keep this segment
    void *large = alloc(3 * huge);
    uintptr_t block = ((uintptr_t)large + huge - 1) & ~(uintptr_t)(huge - 1);
    int supported = madvise((void *)block, huge, MADV_HUGEPAGE) == 0;
    free(large);  // immediate purge
    void *p[6];
    for (int i = 0; i < 6; i++) p[i] = alloc(10000 + 4000 * i);
    expect((uintptr_t)p[5] >= block && (uintptr_t)p[5] < block + huge, "did not reuse the block");
    if (supported) {
        FILE *f = fopen("/proc/self/smaps", "r");
        expect(f != NULL, "open /proc/self/smaps");
        char line[512];
        unsigned long lo, hi;
        int here = 0, cleared = 0;
        while (fgets(line, sizeof line, f)) {
            if (sscanf(line, "%lx-%lx", &lo, &hi) == 2) here = lo <= block && block < hi;
            if (here && !strncmp(line, "VmFlags:", 8)) {
                cleared = !strstr(line, " hg ");
                break;
            }
        }
        fclose(f);
        expect(cleared, "sparse reuse kept an old huge-page request");
    }
    for (int i = 0; i < 6; i++) free(p[i]);
    free(pin);
}

// Exceed the per-thread reserve, then reuse it. The later allocations must notice
// the arena deadline even though they need no new segment or full heap collection.
static void purge(void) {
    enum { blocks = 1536, bytes = 128 << 10 };
    void *p[blocks];
    for (int i = 0; i < blocks; i++) {
        p[i] = alloc(bytes);
        memset(p[i], 1, bytes);
    }
    expect(status_kib("RssAnon") > 160 * 1024, "192 MiB not resident");
    for (int i = 0; i < blocks; i++) free(p[i]);
    usleep(300000);  // default arena delay: 10 ms times 10
    for (int i = 0; i < 200; i++) {
        unsigned char *q = alloc(1 << 20);
        fill(q, 1 << 20, (unsigned)i);
        free(q);
    }
    expect(status_kib("RssAnon") < 96 * 1024, "freed arenas still resident");
}

// Blocks of mixed sizes cross from producer to consumer threads through a ring; the owners keep
// allocating while their pages and segments empty under remote frees.
enum { ring = 256 };
static struct {
    pthread_mutex_t lock;
    pthread_cond_t moved;
    unsigned char *slot[ring];
    size_t size[ring];
    unsigned seed[ring];
    unsigned head, tail, producers;
} q = {.lock = PTHREAD_MUTEX_INITIALIZER, .moved = PTHREAD_COND_INITIALIZER};

static size_t size_of(unsigned i) {
    static const size_t sizes[] = {16, 24, 100, 1000, 9000, 70000, 300000, 600000};
    return sizes[i % 8] + i % 13;
}

static void *producer(void *arg) {
    unsigned base = (unsigned)(uintptr_t)arg << 24;
    for (unsigned i = 0; i < 200000u / (unsigned)scale; i++) {
        size_t n = size_of(i);
        unsigned char *p = alloc(n);
        fill(p, n, base + i);
        if (i % 3 == 0) {  // some stay local
            check(p, n, base + i);
            free(p);
            continue;
        }
        pthread_mutex_lock(&q.lock);
        while (q.head - q.tail == ring) pthread_cond_wait(&q.moved, &q.lock);
        q.slot[q.head % ring] = p, q.size[q.head % ring] = n, q.seed[q.head % ring] = base + i;
        q.head++;
        pthread_cond_broadcast(&q.moved);
        pthread_mutex_unlock(&q.lock);
    }
    pthread_mutex_lock(&q.lock);
    q.producers--;
    pthread_cond_broadcast(&q.moved);
    pthread_mutex_unlock(&q.lock);
    return NULL;
}

static void *consumer(void *arg) {
    (void)arg;
    for (;;) {
        pthread_mutex_lock(&q.lock);
        while (q.head == q.tail && q.producers) pthread_cond_wait(&q.moved, &q.lock);
        if (q.head == q.tail) {
            pthread_mutex_unlock(&q.lock);
            return NULL;
        }
        unsigned k = q.tail++ % ring;
        unsigned char *p = q.slot[k];
        size_t n = q.size[k];
        unsigned seed = q.seed[k];
        pthread_cond_broadcast(&q.moved);
        pthread_mutex_unlock(&q.lock);
        check(p, n, seed);
        free(p);
    }
}

static void remote(void) {
    enum { producers = 3, consumers = 2 };
    pthread_t t[producers + consumers];
    q.producers = producers;
    for (int i = 0; i < producers; i++) expect(!pthread_create(&t[i], NULL, producer, (void *)(uintptr_t)(i + 1)), "spawn");
    for (int i = 0; i < consumers; i++) expect(!pthread_create(&t[producers + i], NULL, consumer, NULL), "spawn");
    for (int i = 0; i < producers + consumers; i++) expect(!pthread_join(t[i], NULL), "join");
    expect(q.head == q.tail, "ring not drained");
}

// Threads that empty their segments (kept), and threads that leave live blocks behind (abandoned), exit
// one after another: what a thread kept is released at its exit, so the peak stays at about one thread's.
enum { kept_blocks = 1 << 20, left_blocks = 1024 };
static unsigned char *left[left_blocks];

static size_t left_size(unsigned i) { return i % 64 ? 16 + i % 32 * 500 : 300000; }

static void *empties(void *arg) {
    unsigned round = (unsigned)(uintptr_t)arg;
    size_t count = kept_blocks / (size_t)scale;
    unsigned char **a = alloc(count * sizeof *a);
    for (size_t i = 0; i < count; i++) {
        a[i] = alloc(24);
        fill(a[i], 24, round + (unsigned)i);
    }
    for (size_t i = 0; i < count; i++) {
        check(a[i], 24, round + (unsigned)i);
        free(a[i]);
    }
    free(a);
    for (unsigned i = 0; i < left_blocks; i++) {  // left behind for the main thread
        left[i] = alloc(left_size(i));
        fill(left[i], left_size(i), round + i);
    }
    return NULL;
}

static void thread_exit(void) {
    long first = 0;
    for (unsigned round = 0; round < 40u / (unsigned)scale; round++) {
        pthread_t t;
        expect(!pthread_create(&t, NULL, empties, (void *)(uintptr_t)round), "spawn");
        expect(!pthread_join(t, NULL), "join");
        for (unsigned i = 0; i < left_blocks; i++) {
            check(left[i], left_size(i), round + i);
            free(left[i]);
        }
        if (round == 1) first = status_kib("VmHWM");
    }
    // Kept or abandoned segments leaked per thread would add ~24 MiB a round.
    expect(status_kib("VmHWM") < first + 64 * 1024, "peak RSS grows with exited threads");
}

// Drop a big tree, then build a long-lived tree while short-lived ones churn. The long-lived
// tree goes into the dropped tree's resident spans. Peak with the host's huge pages (THP `madvise`, mimalloc
// asks for them) / without (`trees-nothp`): stock 2.2.7 64 / 64 MiB, patched 34 / 32 MiB; the 48 MiB bar
// holds either way, so the probe passes or fails on the patch, not on the host's THP mode.
typedef struct tree {
    uint64_t tag;
    struct tree *l, *r;
} tree;

// Children are allocated after both subtrees are built and freed after each subtree.
static tree build(unsigned d) {
    if (!d) return (tree){0, NULL, NULL};
    tree a = build(d - 1), b = build(d - 1);
    tree *l = alloc(sizeof *l), *r = alloc(sizeof *r);
    *l = a, *r = b;
    return (tree){1, l, r};
}

static uint64_t count(const tree *t) { return t->tag ? 1 + count(t->l) + count(t->r) : 1; }

static void drop(tree *t) {
    if (!t->tag) return;
    drop(t->l);
    free(t->l);
    drop(t->r);
    free(t->r);
}

static void trees(void) {
    unsigned top = scale == 1 ? 19 : 15;
    tree big = build(top);
    expect(count(&big) == (2ull << top) - 1, "tree count");
    drop(&big);
    tree kept = build(top - 1);
    for (unsigned d = 4; d <= top - 1; d += 2)
        for (unsigned i = 0; i < 1u << (top + 3 - d); i++) {
            tree t = build(d);
            expect(count(&t) == (2ull << d) - 1, "tree count");
            drop(&t);
        }
    expect(count(&kept) == (1ull << top) - 1, "tree count");
    drop(&kept);
    if (scale == 1) expect(status_kib("VmHWM") < 48 * 1024, "trees peak RSS over 48 MiB");
}

// `trees` with transparent huge pages off, as on a host with THP `never` or none to give: set before exec, so
// the fresh process's every mapping has it from the start.
static void trees_nothp(int child) {
    if (child) {
        expect(prctl(PR_GET_THP_DISABLE, 0, 0, 0, 0) == 1, "THP still on after exec");
        trees();
        return;
    }
    expect(prctl(PR_SET_THP_DISABLE, 1, 0, 0, 0) == 0, "PR_SET_THP_DISABLE");
    execl("/proc/self/exe", "heap_kept", "trees-nothp", "child", (char *)NULL);
    expect(0, "exec /proc/self/exe");
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[2], "small")) scale = 8;
    const char *m = mode = argc > 1 ? argv[1] : "";
    if (!strcmp(m, "churn")) churn();
    else if (!strcmp(m, "fresh")) fresh();
    else if (!strcmp(m, "purge")) purge();
    else if (!strcmp(m, "sparse")) sparse_reuse();
    else if (!strcmp(m, "remote")) remote();
    else if (!strcmp(m, "exit")) thread_exit();
    else if (!strcmp(m, "trees")) trees();
    else if (!strcmp(m, "trees-nothp")) trees_nothp(argc == 3 && !strcmp(argv[2], "child"));
    else return 2;
    printf("%s ok\n", m);
    return 0;
}
