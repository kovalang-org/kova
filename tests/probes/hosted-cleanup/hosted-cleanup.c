// Check channel-ring cleanup and tty close through the runtime ABI.
#include "../static-runtime/layout.h"
#include <assert.h>

ENTRY(os_chan_new);
ENTRY(os_chan_send);
ENTRY(os_chan_sent);
ENTRY(os_chan_receive);
ENTRY(os_chan_received);
ENTRY(os_chan_clone);
ENTRY(os_chan_drop);
ENTRY(os_chan_queued);
ENTRY(os_chan_slot);
ENTRY(os_chan_free);
ENTRY(os_tty_close);
#define RUNTIME(name) rt_os_##name

static void enqueue(void *channel, size_t slot) {
    assert(RUNTIME(chan_send)(channel, NULL, NULL, SITE) == slot);
    assert(RUNTIME(chan_sent)(channel, NULL, NULL, SITE));
}

static void empty(void) {
    void *channel = RUNTIME(chan_new)(3, SITE);
    assert(RUNTIME(chan_queued)(channel, SITE) == 0);
    assert(!RUNTIME(chan_drop)(channel, false, SITE));
    assert(RUNTIME(chan_drop)(channel, true, SITE));
    assert(RUNTIME(chan_queued)(channel, SITE) == 0);
    RUNTIME(chan_free)(channel, SITE);
}

static void duplicate_drop(void) {
    // Raw-runtime misuse only: the checked endpoint cannot be dropped twice.
    void *channel = RUNTIME(chan_new)(3, SITE);
    assert(!RUNTIME(chan_drop)(channel, true, SITE));
    assert(!RUNTIME(chan_drop)(channel, true, SITE));
    assert(!RUNTIME(chan_drop)(channel, false, SITE));
    // The duplicate decremented an unsigned count below zero. Restore the
    // fixture to one sender so it can go through last-drop cleanup.
    RUNTIME(chan_clone)(channel, true, SITE);
    RUNTIME(chan_clone)(channel, true, SITE);
    assert(RUNTIME(chan_drop)(channel, true, SITE));
    RUNTIME(chan_free)(channel, SITE);
}

static void wrapped(void) {
    void *channel = RUNTIME(chan_new)(3, SITE);
    enqueue(channel, 1);
    enqueue(channel, 2);
    assert(RUNTIME(chan_receive)(channel, NULL, NULL, SITE) == 1);
    RUNTIME(chan_received)(channel, true, SITE);
    enqueue(channel, 3);
    enqueue(channel, 1);

    assert(!RUNTIME(chan_drop)(channel, true, SITE));
    assert(RUNTIME(chan_drop)(channel, false, SITE));
    assert(RUNTIME(chan_queued)(channel, SITE) == 3);
    assert(RUNTIME(chan_slot)(channel, 0, SITE) == 1);
    assert(RUNTIME(chan_slot)(channel, 1, SITE) == 2);
    assert(RUNTIME(chan_slot)(channel, 2, SITE) == 0);
    RUNTIME(chan_free)(channel, SITE);
}

static void tty_close(void) {
    int fds[2];
    assert(pipe(fds) == 0);
    assert(fds[0] >= 3 && fds[1] >= 3);
    RUNTIME(tty_close)(NULL, fds[0], SITE);
    assert(fcntl(fds[0], F_GETFD) == -1 && errno == EBADF);
    assert(fcntl(fds[1], F_GETFD) >= 0);
    RUNTIME(tty_close)(NULL, fds[1], SITE);
    assert(fcntl(fds[1], F_GETFD) == -1 && errno == EBADF);
}

int main(void) {
    tty_close();
    empty();
    wrapped();
    duplicate_drop();
    return 0;
}
