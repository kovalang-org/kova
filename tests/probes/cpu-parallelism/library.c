#define _GNU_SOURCE
#include <assert.h>
#include <sched.h>

#include "runtime/object.c"

struct narrowed {
    cpu_set_t *mask;
    size_t bytes;
    size_t expected;
};

static void narrow(const struct narrowed *n) {
    assert(sched_setaffinity(0, n->bytes, n->mask) == 0);
}

static size_t parallelism(void) {
    const size_t n = kova_os_cpu_parallelism(NULL, "CPU parallelism probe");
    struct kova_chan *c = kova_os_chan_new(1, "buffered channel");
    assert(c->queued == (n == 1));
    kova_os_chan_free(c, "buffered channel");
    return n;
}

static void worker(void *arg) {
    const struct narrowed *n = arg;
    narrow(n);
    kova_library_enter();
    assert(parallelism() == n->expected);  // first use is on this worker
    kova_library_leave();
}

int main(int argc, char **argv) {
    assert(argc == 3);
    const size_t expected = strtoul(argv[1], NULL, 10);
    const int first = atoi(argv[2]);
    const int bits = first + 1;
    struct narrowed n = {CPU_ALLOC(bits), CPU_ALLOC_SIZE(bits), expected};
    assert(n.mask != NULL);
    CPU_ZERO_S(n.bytes, n.mask);
    CPU_SET_S(first, n.bytes, n.mask);

    kova_library_enter();
    kova_thread_go(worker, &n, "CPU parallelism probe");
    kova_library_leave();

    kova_library_enter();
    assert(parallelism() == expected);
    narrow(&n);
    kova_library_enter();
    assert(parallelism() == expected);  // nested export keeps the snapshot
    kova_library_leave();
    kova_library_leave();

    kova_library_enter();
    assert(parallelism() == 1);  // next outer export takes a fresh snapshot
    kova_library_leave();
    CPU_FREE(n.mask);
    puts("library: worker first use, nested reuse, and outer-call reset passed");
}
