// Two fibers per worker pass a baton first locally, then to the next worker.
#include "runtime/object.c"
#include <assert.h>

static const char site[] = "epoll wake relay";
enum { workers = KOVA_INTERNAL_IO_WORKERS, count = 2 * workers, laps = 10000 };

struct relay {
    struct kova_word_lock lock;
    struct kova_waiter *waiter;
    unsigned passes;
};

struct job {
    struct kova_task task;
    struct relay *in, *out;
    size_t worker;
    int kick;
    bool first_in_pair;
};

static void start(void *self, void *task) {
    (void)self;
    kova_os_task_thread(task, site);
}

static void run(struct kova_task *t) {
    struct job *j = (struct job *)t;
    struct kova_io_worker *owner = &t->group->io_worker->pool->workers[j->worker];
    const long thread = syscall(SYS_gettid);
    assert(kova_io_owner == owner);
    for (unsigned lap = 0; lap < laps; lap++) {
        if (lap == 0 && j->kick >= 0) {
            // Start the chain after a blocking epoll poll delivers fd readiness.
            char byte;
            assert(kova_io_park(j->kick, EPOLLIN, NULL, NULL, site));
            assert(read(j->kick, &byte, 1) == 1 && byte == 'x');
        } else {
            const unsigned need = lap + (j->kick < 0);
            kova_word_lock_take(&j->in->lock);
            while (j->in->passes < need)
                kova_park_notified(&j->in->lock, &j->in->waiter, NULL, site);
            assert(j->in->passes == need);
            kova_word_lock_drop(&j->in->lock);
        }
        if (lap % 64 == 63 && j->first_in_pair) {
            // A timer resume can publish a local wake after the inbox was drained.
            kova_io_park_until(-1, 0, NULL, NULL, kova_sys_monotonic(), site);
        }
        assert(syscall(SYS_gettid) == thread && kova_io_owner == owner);
        kova_word_lock_take(&j->out->lock);
        j->out->passes++;
        if (j->out->waiter != NULL) kova_notify(j->out->waiter);
        kova_word_lock_drop(&j->out->lock);
    }
}

int main(void) {
    kova_start();
    struct kova_group g;
    kova_group_open(&g, NULL, start, NULL, true);
    kova_io_open(&g, true, site);
    assert(g.io_worker != NULL);
    int kick[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, kick) == 0);
    struct relay ring[count] = {0};
    // In submission order each worker gets one fiber before any gets two.
    // Ring order instead pairs fibers on the same worker.
    for (size_t i = 0; i < count; i++) {
        const size_t worker = i % workers, pos = 2 * worker + i / workers;
        struct job *j = kova_alloc(sizeof *j, site);
        *j = (struct job){.in = &ring[pos], .out = &ring[(pos + 1) % count],
                         .worker = worker, .kick = pos == 0 ? kick[0] : -1, .first_in_pair = i < workers};
        kova_spawn(&g, &j->task, run, NULL, NULL, false, site);
    }
    for (size_t pos = 1; pos < count; pos++) {
        for (;;) {
            kova_word_lock_take(&ring[pos].lock);
            const bool parked = ring[pos].waiter != NULL;
            kova_word_lock_drop(&ring[pos].lock);
            if (parked) break;
            kova_io_step(g.io_worker, false);
            sched_yield();
        }
    }
    assert(g.io_worker->parked != NULL);
    assert(write(kick[1], "x", 1) == 1);
    kova_group_end(&g);
    assert(kova_io_owner == NULL && g.stop.waits == NULL);
    for (size_t i = 0; i < count; i++)
        assert(ring[i].passes == laps && ring[i].waiter == NULL);
    assert(close(kick[0]) == 0 && close(kick[1]) == 0);
    printf("PASS %u batons across %u epoll workers\n", (unsigned)(laps * count), (unsigned)workers);
}
