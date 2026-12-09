// Channel traffic between native threads, buffered and rendezvous, ended by the last end's
// drop or by a stop, so that every path that decides a wake under the channel's lock, or
// under the stops' registry, runs many times. Run on one CPU, where those wakes are made
// after the lock's release: one that is never made hangs, one value lost or doubled fails
// the sums.
#include "runtime/object.c"
#include <assert.h>

static const char site[] = "native channel traffic";

struct ring {
    struct kova_chan *c;
    long *slots;
};

struct sender {
    struct ring *r;
    long first, count, sent;
    const struct kova_stop *stop;
    pthread_t thread;
};

struct receiver {
    struct ring *r;
    long got, sum;
    const struct kova_stop *stop;
    pthread_t thread;
};

static void *send_all(void *p) {
    struct sender *s = p;
    for (long i = 0; i < s->count; i++) {
        const size_t slot = kova_os_chan_send(s->r->c, NULL, (void *)s->stop, site);
        if (slot == 0) break;
        s->r->slots[slot - 1] = s->first + i;
        if (!kova_os_chan_sent(s->r->c, NULL, (void *)s->stop, site)) {
            // Stopped before a receive took it: take it back.
            kova_os_chan_received(s->r->c, false, site);
            break;
        }
        s->sent++;
    }
    kova_os_chan_drop(s->r->c, true, site);
    return NULL;
}

static void *receive_all(void *p) {
    struct receiver *r = p;
    for (;;) {
        const size_t slot = kova_os_chan_receive(r->r->c, NULL, (void *)r->stop, site);
        if (slot == 0) break;
        r->sum += r->r->slots[slot - 1];
        r->got++;
        kova_os_chan_received(r->r->c, true, site);
    }
    kova_os_chan_drop(r->r->c, false, site);
    return NULL;
}

// `senders` threads send `each` values each over a channel of `cap`, which `receivers`
// threads take; with `stopped`, a stop ends both sides while values still flow.
static void run(size_t cap, int senders, int receivers, long each, bool stopped) {
    struct ring ring = {kova_os_chan_new(cap, site), NULL};
    ring.slots = calloc(cap == 0 ? 1 : cap, sizeof *ring.slots);
    for (int i = 1; i < senders; i++) kova_os_chan_clone(ring.c, true, site);
    for (int i = 1; i < receivers; i++) kova_os_chan_clone(ring.c, false, site);
    struct kova_stop stop = {.until = UINT64_MAX};
    const struct kova_stop *s = stopped ? &stop : NULL;
    struct sender out[8];
    struct receiver in[8];
    for (int i = 0; i < senders; i++) {
        out[i] = (struct sender){.r = &ring, .first = i * each, .count = each, .stop = s};
        assert(pthread_create(&out[i].thread, NULL, send_all, &out[i]) == 0);
    }
    for (int i = 0; i < receivers; i++) {
        in[i] = (struct receiver){.r = &ring, .stop = s};
        assert(pthread_create(&in[i].thread, NULL, receive_all, &in[i]) == 0);
    }
    if (stopped) {
        const struct timespec a_while = {0, 200000};
        nanosleep(&a_while, NULL);
        kova_stop_cancel(&stop, KOVA_CANCELLED, NULL);
    }
    long sent = 0, got = 0, sum = 0;
    for (int i = 0; i < senders; i++) {
        assert(pthread_join(out[i].thread, NULL) == 0);
        sent += out[i].sent;
    }
    for (int i = 0; i < receivers; i++) {
        assert(pthread_join(in[i].thread, NULL) == 0);
        got += in[i].got;
        sum += in[i].sum;
    }
    if (!stopped) {
        const long n = senders * each;
        assert(sent == n && got == n && sum == n * (n - 1) / 2);
    } else {
        // A buffered channel keeps what no receive took; a rendezvous send counts only once taken.
        assert(cap == 0 ? got == sent : got <= sent);
    }
    free(ring.slots);
    kova_os_chan_free(ring.c, site);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    for (int round = atoi(argv[1]); round > 0; round--) {
        run(1, 3, 3, 2000, false);
        run(3, 4, 2, 2000, false);
        run(2, 6, 1, 1000, false);
        run(0, 3, 3, 1000, false);
        run(0, 1, 6, 1000, false);
        run(1, 3, 3, 1000000, true);
        run(0, 3, 3, 1000000, true);
    }
}
