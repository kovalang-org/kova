// Tasks on a page (`os/browser/tasks.h`): the patterns of every transport, and what is a page's own: its turns, calls it
// makes while the program waits, and as many stacks as it may hold. JavaScript calls `test_tick` every few
// milliseconds meanwhile, where the page has its thread.
#define KOVA_TEST_NO_PIPES 1
#define KOVA_TEST_NO_ERRNO 1
#define atof atoi
// To a stream that only `runtime_browser.mjs` has.
#define KOVA_TEST_BEGIN(name) kova_js_write(5, name, strlen(name))
#include "os/suspend_patterns_test.c"

#define MS UINT64_C(1000000)

// ── The page's calls ────────────────────────────────────────────────────────────────────────
static size_t ticks;
static void *tick_stop, *tick_mutex; // Something for a call by the page to do.

// Blocks within each other, which a call that can't wait runs on its own stack, however many they are.
static bool pair(struct job *j) {
    if (j->index == 0) return false;
    struct kova_group *g = open_group(false);
    for (int i = 0; i < 2; i++) spawn(g, pair, NULL, j->index - 1);
    CHECK(!end_group(g));
    return false;
}

__attribute__((export_name("test_tick"))) void test_tick(void) {
    volatile char frame[2000];
    for (size_t i = 0; i < sizeof frame; i++) frame[i] = (char)ticks;
    ticks++;
    CHECK(kova_page_now == NULL && kova_task_now == NULL && kova_rw_holds == NULL);
    CHECK(!kova_os_stack_low());
    if (tick_mutex != NULL) {
        kova_mutex_lock(tick_mutex, here);
        kova_mutex_unlock(tick_mutex);
    }
    if (ticks % 16 == 1) {
        struct kova_group *g = open_group(false);
        spawn(g, pair, NULL, 6);
        for (int i = 0; i < 100; i++) spawn(g, pair, NULL, 0);
        CHECK(!end_group(g));
    }
    CHECK(kova_page_now == NULL && kova_task_now == NULL);
    if (tick_stop != NULL) kova_os_stop_request(tick_stop, here);
}

// A stop that only the page requests ends a wait, whose stack is as it was.
static void test_page_wakes(void) {
    for (int k = 0; k < 5; k++) {
        volatile char frame[3000];
        for (size_t i = 0; i < sizeof frame; i++) frame[i] = (char)k;
        void *stop = kova_os_stop_new(here), *mutex = kova_os_mutex_new(here), *until = kova_os_until(NULL, NULL, stop, here);
        tick_mutex = mutex;
        tick_stop = stop;
        CHECK(kova_os_sleep(NULL, until, UINT64_C(3600000000000), here) == KOVA_CANCELLED);
        tick_stop = tick_mutex = NULL;
        kova_os_stop_drop(until, here);
        kova_os_stop_drop(stop, here);
        kova_os_mutex_free(mutex, here);
        bool same = true;
        for (size_t i = 0; i < sizeof frame; i++) same = same && frame[i] == (char)k;
        CHECK(same);
    }
}

// Tasks that always have work, by waits and without: the page has its turns, and a sleep ends in time.
static bool busy;

static bool bounce(struct job *j) {
    struct rec *r = &rally.ball[0];
    if (j->index == 0) CHECK(send_rec(rally.there, rally.ring_there, r, NULL));
    for (;;) {
        r = j->index == 0 ? receive_rec(rally.back, rally.ring_back, NULL) : receive_rec(rally.there, rally.ring_there, NULL);
        if (r == NULL || !busy) break;
        if (!(j->index == 0 ? send_rec(rally.there, rally.ring_there, r, NULL) : send_rec(rally.back, rally.ring_back, r, NULL))) break;
    }
    drop_end(rally.there, j->index == 0);
    drop_end(rally.back, j->index != 0);
    return false;
}

static bool compute(struct job *j) {
    (void)j;
    const uint64_t until = kova_sys_monotonic() + 2 * MS;
    while (kova_sys_monotonic() < until) {
    }
    return false;
}

static bool stop_busy(struct job *j) {
    (void)j;
    const uint64_t from = kova_sys_monotonic();
    kova_os_sleep(NULL, NULL, 200 * MS, here);
    const uint64_t took = kova_sys_monotonic() - from;
    CHECK(took >= 200 * MS && took < 2000 * MS);
    busy = false;
    return false;
}

// It waits for what only another task does, without a wait.
static void *asked;

static bool asks(struct job *j) {
    if (j->index != 0) {
        kova_os_sleep(NULL, NULL, 20 * MS, here);
        kova_os_stop_request(asked, here);
        return false;
    }
    while (kova_os_stopped(asked, here) == 0) {
    }
    return false;
}

static void test_turns(void) {
    size_t before = ticks;
    asked = kova_os_stop_new(here);
    struct kova_group *both = open_group(true);
    spawn(both, asks, NULL, 0);
    spawn(both, asks, NULL, 1);
    while (!kova_os_stop_requested(asked, here)) {
    }
    CHECK(!end_group(both));
    kova_os_stop_drop(asked, here);
    CHECK(ticks != before);
    before = ticks;
    busy = true;
    rally.there = kova_os_chan_new(0, here);
    rally.back = kova_os_chan_new(0, here);
    struct kova_group *g = open_group(true);
    spawn(g, bounce, NULL, 0);
    spawn(g, bounce, NULL, 1);
    spawn(g, stop_busy, NULL, 0);
    CHECK(!end_group(g));
    CHECK(ticks - before >= 5);
    before = ticks;
    g = open_group(false);
    for (size_t i = 0; i < 100; i++) spawn(g, compute, NULL, i);
    CHECK(!end_group(g));
    CHECK(ticks - before >= 5);
}

// ── Stacks ──────────────────────────────────────────────────────────────────────────────────
static size_t most_stacks;

static bool hold_stack(struct job *j) {
    volatile char frame[1000];
    for (size_t i = 0; i < sizeof frame; i++) frame[i] = (char)(j->index % 251);
    if (kova_page.stacks > most_stacks) most_stacks = kova_page.stacks;
    CHECK(receive_rec(halt.chan, halt.ring, stop_of(j)) == NULL);
    bool same = true;
    for (size_t i = 0; i < sizeof frame; i++) same = same && frame[i] == (char)(j->index % 251);
    CHECK(same);
    return false;
}

static bool let_go(struct job *j) {
    (void)j;
    kova_os_sleep(NULL, NULL, 20 * MS, here);
    return true;
}

// As many as may wait, but one that `main`'s `}` has: again and again, as what they held is given back.
static void test_many(void) {
    size_t pages = 0;
    for (int k = 0; k < 3; k++) {
        halt.chan = kova_os_chan_new(0, here);
        struct kova_group *g = open_group(true);
        most_stacks = 0;
        for (size_t i = 0; i < KOVA_PAGE_STACKS - 1; i++) spawn(g, hold_stack, NULL, i);
        spawn(g, let_go, NULL, 0);
        CHECK(end_group(g));
        CHECK(most_stacks >= KOVA_PAGE_STACKS - 2 && kova_page.stacks <= KOVA_PAGE_IDLE);
        kova_os_chan_drop(halt.chan, false, here);
        drop_end(halt.chan, true);
        if (k == 0) pages = __builtin_wasm_memory_size(0);
    }
    CHECK(__builtin_wasm_memory_size(0) == pages);
}

// A merge sort whose halves are tasks, to runs of 16: 131,071 blocks, few of them with a stack of their own.
enum { ITEMS = 1 << 20 };
static uint32_t items[ITEMS], merged[ITEMS];

struct span {
    size_t from, to;
};

static bool sort_span(struct job *j) {
    const struct span s = *(struct span *)j->test;
    if (kova_page.stacks > most_stacks) most_stacks = kova_page.stacks;
    if (s.to - s.from <= 16) {
        for (size_t i = s.from + 1; i < s.to; i++) {
            const uint32_t v = items[i];
            size_t k = i;
            for (; k > s.from && items[k - 1] > v; k--) items[k] = items[k - 1];
            items[k] = v;
        }
        return false;
    }
    const size_t middle = s.from + (s.to - s.from) / 2;
    struct span halves[2] = {{s.from, middle}, {middle, s.to}};
    struct kova_group *g = open_group(false);
    spawn(g, sort_span, &halves[0], 0);
    spawn(g, sort_span, &halves[1], 1);
    CHECK(!end_group(g));
    for (size_t i = s.from, a = s.from, b = middle; i < s.to; i++)
        merged[i] = b == s.to || (a < middle && items[a] <= items[b]) ? items[a++] : items[b++];
    memcpy(items + s.from, merged + s.from, (s.to - s.from) * sizeof *items);
    return false;
}

static void test_sort(void) {
    uint32_t v = 1;
    for (size_t i = 0; i < ITEMS; i++) items[i] = v = v * 1664525 + 1013904223;
    struct span all = {0, ITEMS};
    most_stacks = 0;
    struct kova_group *g = open_group(false);
    spawn(g, sort_span, &all, 0);
    CHECK(!end_group(g));
    bool sorted = true;
    for (size_t i = 1; i < ITEMS; i++) sorted = sorted && items[i - 1] <= items[i];
    CHECK(sorted);
    CHECK(most_stacks < 100);
}

// Blocks within each other, each with one task: too deep for one stack, and far from a stack for each.
static bool chain(struct job *j) {
    // What a task can count on, whichever stack it runs on, but for the frames down to here.
    CHECK(kova_stack_left(kova_stack_pointer()) >= KOVA_PAGE_HELP - 8192);
    if (kova_page.stacks > most_stacks) most_stacks = kova_page.stacks;
    if (j->index == 0) return false;
    struct kova_group *g = open_group(false);
    spawn(g, chain, NULL, j->index - 1);
    CHECK(!end_group(g));
    return false;
}

static void test_chain(void) {
    most_stacks = 0;
    struct kova_group *g = open_group(false);
    spawn(g, chain, NULL, 20000);
    CHECK(!end_group(g));
    CHECK(most_stacks > 100 && most_stacks < 1000);
}

int main(void) {
    kova_start();
    const size_t one = 1;
    test_patterns(&one);
    KOVA_TEST_BEGIN("stop by the page");
    test_page_wakes();
    KOVA_TEST_BEGIN("turns");
    test_turns();
    KOVA_TEST_BEGIN("many stacks");
    test_many();
    KOVA_TEST_BEGIN("sort");
    test_sort();
    KOVA_TEST_BEGIN("chain");
    test_chain();
    if (failures != 0) return 1;
    printf("browser tasks: every pattern passed\n");
    return 0;
}
