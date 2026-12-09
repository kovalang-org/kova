#define KOVA_TRACE 1
#include "layout.h"

ENTRY(panic);

// An `Io` capability of the real world: each task on a thread of its own.
static void *io[2];

#ifdef CHILD_PANIC
// C has no row in a PC table: the child's trace names no frame of its own or the parent's.
static bool child(void *captures, void *result, const char *at) {
    (void)captures, (void)result, (void)at;
    rt_panic("static child", SITE);
}

int main(void) {
    rt_start();
    struct kova_group *group = rt_core_group_open(io, SIZE_MAX, true, SITE);
    standin_spawn(group, child, io, 0);
    rt_native_group_close(group);
    return 1;  // the child must abort the whole program
}
#else
ENTRY(os_chan_new);
ENTRY(os_chan_send);
ENTRY(os_chan_sent);
ENTRY(os_chan_receive);
ENTRY(os_chan_received);
ENTRY(os_chan_free);

struct sender {
    void *channel;
    int *slots;
    int value;
};

static bool task_send(void *captures, void *result, const char *at) {
    (void)result, (void)at;
    const struct sender *s = captures;
    size_t slot = rt_os_chan_send(s->channel, NULL, NULL, SITE);
    if (slot == 0) rt_panic("send failed", SITE);
    s->slots[slot - 1] = s->value;
    if (!rt_os_chan_sent(s->channel, NULL, NULL, SITE)) rt_panic("send cancelled", SITE);
    return false;
}

int main(void) {
    rt_start();
    struct kova_group *group = rt_core_group_open(io, SIZE_MAX, true, SITE);
    void *channel = rt_os_chan_new(1, SITE);
    int slots[1];
    for (int i = 0; i < 2; i++) {
        const struct sender s = {.channel = channel, .slots = slots, .value = 20 + 2 * i};
        standin_spawn(group, task_send, &s, sizeof s);
    }
    int sum = 0;
    for (int i = 0; i < 2; i++) {
        size_t slot = rt_os_chan_receive(channel, NULL, NULL, SITE);
        if (slot == 0) rt_panic("receive failed", SITE);
        sum += slots[slot - 1];
        rt_os_chan_received(channel, true, SITE);
    }
    rt_native_group_close(group);
    rt_os_chan_free(channel, SITE);
    return sum == 42 ? 0 : 1;
}
#endif
