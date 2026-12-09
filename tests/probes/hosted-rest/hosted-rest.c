// Rename local definitions so calls under test resolve to the installed runtime.
#define kova_os_sim_process_arg fixture_sim_process_arg
#define kova_os_chan_new fixture_chan_new
#define kova_os_chan_received fixture_chan_received
#define kova_os_limited fixture_limited
#define kova_os_until fixture_until
#define kova_os_tty_open fixture_tty_open
// Keep the simulator, its signal registrations and its scheduler in the
// same runtime, including the thread-local state used by the waiter.
#define kova_os_sim_new fixture_sim_new
#define kova_os_sim_drop fixture_sim_drop
#define kova_os_sim_start fixture_sim_start
#define kova_os_sim_signal fixture_sim_signal
#define kova_os_stop_on fixture_stop_on
#define kova_os_stop_drop fixture_stop_drop
#define kova_os_sleep fixture_sleep
#define kova_group_open fixture_group_open
#define kova_group_wait fixture_group_wait
#define kova_group_end fixture_group_end
#define kova_spawn fixture_spawn
#include "../static-runtime/layout.h"
#include <assert.h>

#define RUNTIME_ENTRY(fn, prefix) extern __typeof__(fixture_##fn) rt_##fn __asm__(prefix #fn)
#define HOSTED_ENTRY(fn) RUNTIME_ENTRY(fn, "kova_os_")
HOSTED_ENTRY(sim_process_arg);
HOSTED_ENTRY(chan_new);
HOSTED_ENTRY(chan_received);
HOSTED_ENTRY(limited);
HOSTED_ENTRY(until);
HOSTED_ENTRY(tty_open);
HOSTED_ENTRY(sim_new);
HOSTED_ENTRY(sim_drop);
HOSTED_ENTRY(sim_start);
HOSTED_ENTRY(sim_signal);
HOSTED_ENTRY(stop_on);
HOSTED_ENTRY(stop_drop);
HOSTED_ENTRY(sleep);
RUNTIME_ENTRY(group_open, "kova_");
RUNTIME_ENTRY(group_wait, "kova_");
RUNTIME_ENTRY(group_end, "kova_");
RUNTIME_ENTRY(spawn, "kova_");
#define OS(fn) rt_##fn
#define RT(fn) rt_##fn

static void sim_arguments(void) {
    kova_string args[] = {TEXT("test-program"), TEXT("one argument")};
    struct kova_sim_child child = {.args = args, .arg_count = 2};
    kova_string out = {0};
    assert(OS(sim_process_arg)(&child, 0, &out, SITE));
    assert(out.cap >= out.len + 1 && kova_eq_string(out, args[0]));
    assert(OS(sim_process_arg)(&child, 1, &out, SITE));
    assert(out.cap >= out.len + 1 && kova_eq_string(out, args[1]));
    assert(!OS(sim_process_arg)(&child, 2, &out, SITE));
    assert(kova_eq_string(out, args[1]));
    kova_drop_string(&out);
}

// No call left the channel's lock held.
static bool unlocked(struct kova_word_lock *l) {
    return __atomic_load_n(&l->state, __ATOMIC_ACQUIRE) == 0;
}

static void channel_slot(size_t capacity) {
    struct kova_chan *channel = OS(chan_new)(capacity, SITE);
    const size_t room = capacity == 0 ? 1 : capacity;
    assert(channel->cap == capacity && channel->room == room);
    assert(channel->count == 0 && channel->senders == 1 && channel->receivers == 1);

    // Empty with a stopped receiver: no slot or lock to hand to chan_received.
    void *stopped = kova_os_stop_new(SITE);
    kova_os_stop_request(stopped, SITE);
    assert(kova_os_chan_receive(channel, NULL, stopped, SITE) == 0);
    assert(unlocked(&channel->lock));

    assert(kova_os_chan_send(channel, NULL, NULL, SITE) == 1);
    if (capacity == 0) {
        // Cancellation retracts a posted rendezvous without counting a transfer.
        assert(!kova_os_chan_sent(channel, NULL, stopped, SITE));
        OS(chan_received)(channel, false, SITE);
        assert(!kova_os_chan_drop(channel, true, SITE));
    } else {
        assert(kova_os_chan_sent(channel, NULL, NULL, SITE));
        assert(!kova_os_chan_drop(channel, true, SITE));
        // A queued slot still transfers after the last sender closes.
        assert(kova_os_chan_receive(channel, NULL, NULL, SITE) == 1);
        OS(chan_received)(channel, true, SITE);
    }
    assert(unlocked(&channel->lock));
    const size_t transferred = capacity != 0;
    assert(channel->count == 0 && channel->head == transferred % room);
    assert(channel->taken == transferred);
    // Closed and drained also returns without a completion call.
    assert(kova_os_chan_receive(channel, NULL, NULL, SITE) == 0);
    assert(unlocked(&channel->lock));
    assert(kova_os_chan_drop(channel, false, SITE));
    kova_os_chan_free(channel, SITE);
    kova_os_stop_drop(stopped, SITE);
}

static void stop_limit(uint64_t duration) {
    void *world = OS(sim_new)(1, SITE);
    void *stop = kova_os_stop_new(SITE);
    void *deadline = kova_os_deadline(world, NULL, duration, SITE);
    void *until = OS(until)(world, deadline, stop, SITE);
    assert(!OS(limited)(NULL, SITE) && !OS(limited)(stop, SITE));
    assert(OS(limited)(until, SITE));
    if (duration != 0) {
        assert(OS(sleep)(world, until, duration - 1, SITE) == 0);
        assert(OS(limited)(until, SITE));
    }
    assert(OS(sleep)(world, until, 1, SITE) == KOVA_TIMED_OUT);
    // The limit is still present after expiry; another narrowing keeps it.
    assert(OS(limited)(until, SITE));
    void *expired = OS(until)(world, until, stop, SITE);
    assert(OS(limited)(expired, SITE));
    assert(OS(sleep)(world, expired, 0, SITE) == KOVA_TIMED_OUT);
    OS(stop_drop)(expired, SITE);
    OS(stop_drop)(until, SITE);
    OS(stop_drop)(deadline, SITE);
    OS(stop_drop)(stop, SITE);
    OS(sim_drop)(world, SITE);
}

struct signal_waiter {
    struct kova_task task;
    void *stop;
    bool finished;
};

static void wait_for_signal(struct kova_task *task) {
    struct signal_waiter *waiter = (struct signal_waiter *)task;
    assert(OS(sleep)(task->world, waiter->stop, 100, SITE) == KOVA_CANCELLED);
    waiter->finished = true;
}

static void start_waiter(void *world, void *task) {
    OS(sim_start)(world, task, SITE);
}

static void simulated_signal(void) {
    struct kova_world *world = OS(sim_new)(1, SITE);
    assert(OS(sim_signal)(world, SIGWINCH, SITE)); // ignored without a holder
    assert(!OS(sim_signal)(world, SIGTERM, SITE));
    void *stop = OS(stop_on)(world, UINT64_C(1) << (SIGTERM - 1), SITE);
    struct signal_waiter *waiter = calloc(1, sizeof *waiter);
    assert(waiter != NULL);
    waiter->stop = OS(until)(world, NULL, stop, SITE);
    struct kova_group group;
    RT(group_open)(&group, world, start_waiter, world, true);
    RT(spawn)(&group, &waiter->task, wait_for_signal, NULL, NULL, true, SITE);
    // The clock only advances while all runnable turns are parked.
    assert(OS(sleep)(world, NULL, 1, SITE) == 0 && !waiter->finished);
    assert(OS(sim_signal)(world, SIGTERM, SITE));
    RT(group_wait)(&group);
    assert(waiter->finished && world->clock == 1);
    assert(!OS(sim_signal)(world, SIGTERM, SITE));
    OS(stop_drop)(waiter->stop, SITE);
    RT(group_end)(&group);
    OS(stop_drop)(stop, SITE);
    OS(sim_drop)(world, SITE);
}

static void tty_descriptor(void) {
    void *world = kova_os_sim_new(1, SITE);
    int32_t fd = -1;
    assert(OS(tty_open)(world, &fd, SITE) == 5 && fd == -1);
    kova_os_sim_set_terminal(world, 80, 24, SITE);
    assert(OS(tty_open)(world, &fd, SITE) == 0 && fd >= 3);
    kova_os_tty_close(world, fd, SITE);
    kova_os_sim_drop(world, SITE);
}

int main(void) {
    sim_arguments();
    channel_slot(0);
    channel_slot(1);
    channel_slot(2);
    stop_limit(0);
    stop_limit(100);
    simulated_signal();
    tty_descriptor();
    return 0;
}
