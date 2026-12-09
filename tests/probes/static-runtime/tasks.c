#define KOVA_TRACE 1
#include "layout.h"

ENTRY(alloc);
ENTRY(group_open);
ENTRY(group_end);
ENTRY(spawn);
ENTRY(os_task_thread);
ENTRY(panic);

static void launch(void *self, void *task) {
    (void)self;
    rt_os_task_thread(task, SITE);
}

#ifdef CHILD_PANIC
// C has no row in a PC table: the child's trace names no frame of its own or the parent's.
static void child(struct kova_task *task) {
    (void)task;
    rt_panic("static child", SITE);
}

int main(void) {
    rt_start();
    struct kova_group group;
    rt_group_open(&group, NULL, launch, NULL, true);
    rt_spawn(&group, rt_alloc(sizeof(struct kova_task), SITE), child, NULL, NULL, false, SITE);
    rt_group_end(&group);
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
    struct kova_task task;
    void *channel;
    int *slots;
    int value;
};

static void task_send(struct kova_task *task) {
    struct sender *s = (struct sender *)task;
    size_t slot = rt_os_chan_send(s->channel, NULL, NULL, SITE);
    if (slot == 0) rt_panic("send failed", SITE);
    s->slots[slot - 1] = s->value;
    if (!rt_os_chan_sent(s->channel, NULL, NULL, SITE)) rt_panic("send cancelled", SITE);
}

int main(void) {
    rt_start();
    struct kova_group group;
    rt_group_open(&group, NULL, launch, NULL, true);
    void *channel = rt_os_chan_new(1, SITE);
    int slots[1];
    for (int i = 0; i < 2; i++) {
        struct sender *s = rt_alloc(sizeof *s, SITE);
        s->channel = channel;
        s->slots = slots;
        s->value = 20 + 2 * i;
        rt_spawn(&group, &s->task, task_send, NULL, NULL, false, SITE);
    }
    int sum = 0;
    for (int i = 0; i < 2; i++) {
        size_t slot = rt_os_chan_receive(channel, NULL, NULL, SITE);
        if (slot == 0) rt_panic("receive failed", SITE);
        sum += slots[slot - 1];
        rt_os_chan_received(channel, true, SITE);
    }
    rt_group_end(&group);
    rt_os_chan_free(channel, SITE);
    return sum == 42 ? 0 : 1;
}
#endif
