// Deliver a value and close the sender after subscription, before the receiver parks.
struct kova_word_lock;
static void dropped(struct kova_word_lock *lock);
#define KOVA_WORD_LOCK_DROP(l) dropped(l)
#include "runtime/object.c"
#include <assert.h>
#include <sys/resource.h>

static struct kova_chan *publish;
static const char site[] = "native channel wake before park";

static void dropped(struct kova_word_lock *lock) {
    kova_word_lock_release(lock);
    if (publish == NULL || lock != &publish->lock) return;
    struct kova_chan *c = publish;
    publish = NULL;
    assert(kova_os_chan_send(c, NULL, NULL, site) == 1);
    assert(kova_os_chan_sent(c, NULL, NULL, site));
    assert(!kova_os_chan_drop(c, true, site));
}

struct queued_cpu {
    struct kova_cpu_slots slots;
    struct kova_cpu_wake next;
};

static void *take_slot(void *arg) {
    struct queued_cpu *cpu = arg;
    kova_cpu_await(&cpu->next);
    kova_word_lock_take(&cpu->slots.lock);
    struct kova_cpu_ready *next = kova_cpu_handoff(&cpu->slots);
    kova_word_lock_drop(&cpu->slots.lock);
    // The channel's stack, if it waits for its slot again by now.
    assert(next == NULL || next->task == NULL);
    kova_cpu_dispatch(next);
    return NULL;
}

int main(void) {
    struct kova_chan *c = kova_os_chan_new(1, site);
    // Even when the wake is already pending, a wait that subscribed must
    // hand its CPU slot to work queued behind it before taking it back.
    struct queued_cpu cpu = {.slots = {.lock = KOVA_WORD_LOCK_INIT, .limit = 1, .running = 1}};
    kova_cpu_slot = &cpu.slots;
    kova_cpu_push(&cpu.slots, &cpu.slots.woken, &cpu.next.ready);
    pthread_t next;
    assert(pthread_create(&next, NULL, take_slot, &cpu) == 0);
    struct rlimit limit;
    assert(getrlimit(RLIMIT_NOFILE, &limit) == 0);
    const struct rlimit no_fds = {.rlim_cur = 0, .rlim_max = limit.rlim_max};
    assert(setrlimit(RLIMIT_NOFILE, &no_fds) == 0);
    publish = c;
    assert(kova_os_chan_receive(c, NULL, NULL, site) == 1);
    kova_word_lock_take(&cpu.slots.lock);
    assert(cpu.slots.woken.first == NULL && "pre-notified wait skipped the CPU handoff");
    kova_word_lock_drop(&cpu.slots.lock);
    assert(pthread_join(next, NULL) == 0);
    assert(kova_cpu_slot == &cpu.slots && cpu.slots.running == 1);
    kova_cpu_slot = NULL;
    kova_os_chan_received(c, true, site);
    assert(kova_os_chan_receive(c, NULL, NULL, site) == 0);
    assert(kova_os_chan_drop(c, false, site));
    kova_os_chan_free(c, site);
    assert(setrlimit(RLIMIT_NOFILE, &limit) == 0);

    // The same thread can still route a stop to the fd transport.
    struct kova_stop stop = {.until = UINT64_MAX};
    struct kova_waiter *me = kova_waiter_mine(site);
    assert(kova_wait_begin(me, &stop) == 0);
    kova_stop_cancel(&stop, KOVA_CANCELLED, NULL);
    struct pollfd ready = {me->wakeup.os[0], POLLIN, 0};
    assert(poll(&ready, 1, 0) == 1 && (ready.revents & POLLIN));
    kova_wait_end(me);
    kova_waiter_close();
}
