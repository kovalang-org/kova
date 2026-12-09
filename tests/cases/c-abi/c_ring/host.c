// Drives both rings through ring.h: the host registers its callback and its context, and
// gets back its bytes a buffer at a time, from a list the library owns, then from the
// host's own buffer; then a callback that writes to the ring it is called from, and one given
// a handle the header declares for it alone.
#include <stdio.h>
#include <string.h>

#include "ring.h"

// The context the host owns and registers beside its callback.
struct counter {
    size_t calls;
    size_t bytes;
};

static void on_full(void *ctx, const uint8_t *data, size_t len) {
    struct counter *c = ctx;
    c->calls += 1;
    c->bytes += len;
    printf("[%.*s]", (int)len, (const char *)data);
}

// A callback that writes to the ring it is called from, once.
struct echo {
    Ring *r;
    int left;
};

static void echo_once(void *ctx, const uint8_t *data, size_t len) {
    struct echo *e = ctx;
    printf("<%.*s>", (int)len, (const char *)data);
    if (e->left > 0) {
        e->left -= 1;
        ring_write(e->r, (const uint8_t *)"!!", 2);
    }
}

// Given a tick, a type the header declares for this callback alone.
static void count_tick(Tick *t, void *ctx) {
    (void)t;
    *(int *)ctx += 1;
}

// Mixed float/integer fields exercise both register classes on x86-64.
static Reading adjust_reading(Reading r) {
    r.level.volts *= 2;
    r.sample += 5;
    return r;
}

int main(void) {
    const char *msg = "hello, ring";
    struct counter owned = {0, 0};
    Ring *r = ring_new(4);
    if (ring_write(r, (const uint8_t *)msg, strlen(msg)) != RING_NO_CALLBACK) return 1;
    ring_set_callback(r, on_full, &owned);
    if (ring_write(r, (const uint8_t *)msg, strlen(msg)) != RING_OK) return 1;
    struct counter drained = {0, 0};
    ring_drain(r, on_full, &drained);
    if (drained.bytes != 3) return 1;
    if (ring_flush(r) != RING_OK) return 1;
    ring_free(r);
    printf(" %zu calls, %zu bytes\n", owned.calls, owned.bytes);

    struct counter kept = {0, 0};
    uint8_t buf[4];  // the host's: the ring fills it until the next buffer or ring_kept_free
    Kept *k = ring_kept_new();
    ring_kept_set_callback(k, on_full, &kept);
    if (ring_kept_write(k, (const uint8_t *)msg, strlen(msg)) != RING_NO_BUFFER) return 1;
    if (ring_kept_set_buffer(k, buf, sizeof buf) != RING_OK) return 1;
    if (ring_kept_write(k, (const uint8_t *)msg, strlen(msg)) != RING_OK) return 1;
    if (ring_kept_flush(k) != RING_OK) return 1;
    ring_kept_free(k);
    printf(" %zu calls, %zu bytes\n", kept.calls, kept.bytes);

    struct echo e = {ring_new(2), 1};
    ring_set_callback(e.r, echo_once, &e);
    if (ring_write(e.r, (const uint8_t *)"ab", 2) != RING_OK) return 1;
    if (ring_flush(e.r) != RING_OK) return 1;
    ring_free(e.r);
    printf("\n");

    int ticks = 0;
    if (ring_tick(count_tick, &ticks) != 0 || ticks != 1) return 1;
    Reading reading = ring_read(adjust_reading);
    if (reading.level.volts != 3.0 || reading.sample != 12) return 1;
    return 0;
}
