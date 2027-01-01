// A channel's state (used by `std::os`'s `chan_` functions): the ends left of each
// kind, and the queued values' slots in a ring of `room`, which `std` holds. Real waits
// park on a subscription; simulated waits keep their turns in `waiting` and notify
// them in list order. Either wait can end when its capability stops.
struct kova_chan_waiter {
    struct kova_waiter *parked;
    struct kova_chan_waiter *prev, *next;
};

// Only one outstanding notification per predicate. The head stays
// selected until it locks the channel again, even if another task uses the slot first.
struct kova_chan_queue {
    struct kova_chan_waiter *first, *last;
    bool notified;
};

struct kova_chan {
    struct kova_word_lock lock;
    bool queued; // separate FIFO queues instead of a shared subscription list
    size_t cap;
    size_t room;
    size_t head;
    size_t count;
    size_t senders;
    size_t receivers;
    // The receive sequence; a zero-capacity send succeeds once its slot is
    // taken. Retracting an untaken value does not advance this sequence.
    uint64_t taken;
    struct kova_turn **waiting;
    size_t waiting_count;
    size_t waiting_capacity;
    struct kova_subscription *parked; // parallel buffered channels
    struct kova_chan_queue space, ready; // free slots, posted values
    struct kova_waiter **receipt; // the current post's private subscription, until taken or retracted
};

// `os::chan_new(cap)`.
KOVA_RT void *kova_os_chan_new(size_t cap, const char *at) {
    struct kova_chan *c = kova_alloc(sizeof *c, at);
    *c = (struct kova_chan){0};
    // A rendezvous enables only one peer. On one CPU even buffered peers
    // cannot run in parallel. Keep the choice fixed for the channel's life.
    c->queued = cap == 0 || kova_usable_cpus() == 1;
    c->cap = cap;
    c->room = cap == 0 ? 1 : cap;
    c->senders = 1;
    c->receivers = 1;
    return c;
}

// All channel notifications hold `c->lock`. Keep the simulated wake order
// independent of the real queues; each simulated turn still sees every change.
static void kova_chan_wake_buffered(struct kova_chan *c) {
    kova_notify_subscribed(c->parked, NULL);
    kova_sim_wake_all(c->waiting, &c->waiting_count);
}

static void kova_chan_wake_one(struct kova_chan_queue *q) {
    if (q->first == NULL || q->notified) return;
    q->notified = true;
    kova_notify(q->first->parked);
}

// Close ends every wait on this predicate, not just one.
static void kova_chan_wake_queue(struct kova_chan_queue *q) {
    for (struct kova_chan_waiter *n = q->first; n != NULL; n = n->next) kova_notify(n->parked);
}

static void kova_chan_wake_receipt(struct kova_chan *c) {
    if (c->receipt != NULL && *c->receipt != NULL) kova_notify(*c->receipt);
}

static void kova_chan_wait_queued(struct kova_chan *c, struct kova_chan_queue *q, const struct kova_stop *stop, const char *at) {
    struct kova_chan_waiter n = {.prev = q->last};
    if (n.prev != NULL) n.prev->next = &n;
    else q->first = &n;
    q->last = &n;
    // Publishes n.parked before dropping c->lock; on return the lock keeps
    // notifiers out until this stack entry has been unlinked.
    kova_park_notified(&c->lock, &n.parked, stop, at);
    if (n.prev != NULL) n.prev->next = n.next;
    else {
        q->first = n.next;
        q->notified = false;
    }
    if (n.next != NULL) n.next->prev = n.prev;
    else q->last = n.prev;
}

// Appends `x` to the list `*list` of `*count` items and `*capacity` room.
static void kova_chan_keep(void ***list, size_t *count, size_t *capacity, void *x, const char *at) {
    if (*count == *capacity) {
        *capacity = *capacity == 0 ? 4 : *capacity * 2;
        *list = kova_resize(*list, *capacity, sizeof **list, at);
    }
    (*list)[(*count)++] = x;
}

// Waits, under `c->lock`, for a change or for `stop` to stop, in world `w` (NULL for a real
// `io` or `cpu`); `why` and `fix` phrase a deadlock
// under a simulated world. A world whose turns haven't begun has no other task to end the
// wait: only a deadline does, as its clock moves to it at once, or a request outside the
// world (`kova_sim_await_request`).
static void kova_chan_wait(struct kova_chan *c, struct kova_world *w, const struct kova_stop *stop, const char *why, const char *fix, const char *at) {
    if (w == NULL) {
        kova_park_subscribed(&c->lock, &c->parked, NULL, stop, at);
        return;
    }
    if (w->turns == NULL) {
        const uint64_t deadline = kova_stop_until(stop);
        if (deadline != UINT64_MAX) {
            if (deadline > w->clock) w->clock = deadline;
            return;
        }
        kova_word_lock_drop(&c->lock);
        if (kova_sim_await_request(w, stop)) {
            kova_word_lock_take(&c->lock);
            return;
        }
        char reason[512];
        snprintf(reason, sizeof reason, "a deadlock: the task %s, and no task is left on the testing::World to end the wait: %s", why, fix);
        kova_panic(reason, at);
    }
    struct kova_turn *turn = kova_sim_me(w);
    kova_chan_keep((void ***)&c->waiting, &c->waiting_count, &c->waiting_capacity, turn, at);
    kova_word_lock_drop(&c->lock);
    kova_sim_wait(w, stop, why, fix, at);
    kova_word_lock_take(&c->lock);
    kova_sim_forget(c->waiting, &c->waiting_count, turn);
}

// The world of a channel call through `world`, which is a switch point there: NULL for a
// real `io` or `cpu`.
static struct kova_world *kova_chan_world(void *world, const char *at) {
    return world == NULL ? NULL : kova_sim_here(world, at);
}

static const char kova_chan_send_why[] = "waits to send on a channel that no task receives from";
static const char kova_chan_send_fix[] = "receive in a task that runs beside the sender, give the channel room for every value sent before the first receive, `std::Channel<T>.new(n)`, or drop each receiver no task reads from";
static const char kova_chan_receive_why[] = "waits to receive from a channel that no task sends to";
static const char kova_chan_receive_fix[] = "close each sender once its values are sent, `sender.close()`, so that the receive gives null, or give a task its sender with `own`, so that it closes as the task ends";

// `os::chan_send(state, world, stop)`: the slot to move the value into, from 1, with the
// lock held until `chan_sent`; 0 when it can't be sent, every receiver gone or the stop
// stopped (`std::os`'s `stopped` tells which). A stopped capability sends nothing.
KOVA_RT size_t kova_os_chan_send(void *state, void *world, void *stop, const char *at) {
    struct kova_chan *c = state;
    struct kova_world *w = kova_chan_world(world, at);
    kova_word_lock_take(&c->lock);
    while (c->receivers > 0 && c->count == c->room && kova_stop_reason(stop) == 0) {
        if (c->queued && w == NULL) kova_chan_wait_queued(c, &c->space, stop, at);
        else kova_chan_wait(c, w, stop, kova_chan_send_why, kova_chan_send_fix, at);
    }
    if (c->receivers == 0 || kova_stop_reason(stop) != 0) {
        // A stopped sender may have taken the notification but not the slot.
        if (c->queued && w == NULL && c->receivers > 0 && c->count < c->room) kova_chan_wake_one(&c->space);
        kova_word_lock_drop(&c->lock);
        return 0;
    }
    return (c->head + c->count) % c->room + 1;
}

// `os::chan_sent(state, world, stop)`: the value is queued; with `cap` 0 the send waits
// until a receive takes it. False returns still holding the internal lock, so the caller
// can move the untaken value out before `chan_received` frees the slot to another sender.
KOVA_RT bool kova_os_chan_sent(void *state, void *world, void *stop, const char *at) {
    struct kova_chan *c = state;
    // chan_send already took the simulated turn, before locking the channel.
    struct kova_world *w = world;
    c->count++;
    if (c->queued) {
        kova_chan_wake_one(&c->ready);
        if (c->count < c->room) kova_chan_wake_one(&c->space);
        kova_sim_wake_all(c->waiting, &c->waiting_count);
        if (c->cap == 0) {
            const uint64_t mine = c->taken;
            struct kova_waiter *receipt = NULL;
            if (w == NULL) c->receipt = &receipt;
            while (c->receivers > 0 && c->taken == mine && kova_stop_reason(stop) == 0) {
                if (w == NULL) kova_park_notified(&c->lock, &receipt, stop, at);
                else kova_chan_wait(c, w, stop, kova_chan_send_why, kova_chan_send_fix, at);
            }
            if (c->taken == mine) {
                c->receipt = NULL;
                return false;
            }
            // The receive cleared our subscription. A later sender may already
            // have installed its own, so a successful sender must not clear it.
        }
    } else if (c->count == 1 || c->waiting_count != 0) {
        // A buffered send only enables progress on empty -> nonempty.
        kova_chan_wake_buffered(c);
    }
    kova_word_lock_drop(&c->lock);
    return true;
}

// `os::chan_receive(state, world, stop)`: the slot of the next value, from 1, with the lock
// held until `chan_received`; 0 for none, every sender gone, or the stop stopped, values
// still queued or not: a stopped capability takes nothing.
KOVA_RT size_t kova_os_chan_receive(void *state, void *world, void *stop, const char *at) {
    struct kova_chan *c = state;
    struct kova_world *w = kova_chan_world(world, at);
    kova_word_lock_take(&c->lock);
    while (c->senders > 0 && c->count == 0 && kova_stop_reason(stop) == 0) {
        if (c->queued && w == NULL) kova_chan_wait_queued(c, &c->ready, stop, at);
        else kova_chan_wait(c, w, stop, kova_chan_receive_why, kova_chan_receive_fix, at);
    }
    if (c->count == 0 || kova_stop_reason(stop) != 0) {
        // A stopped receiver may have taken the notification but not the value.
        if (c->queued && w == NULL && c->count != 0) kova_chan_wake_one(&c->ready);
        kova_word_lock_drop(&c->lock);
        return 0;
    }
    return c->head + 1;
}

// Free the slot after a receive or a retraction. Only a receive completed
// the transfer, which still wins if the sender's stop is now requested.
KOVA_RT void kova_os_chan_received(void *state, bool taken, const char *at) {
    (void)at;
    struct kova_chan *c = state;
    if (taken) {
        c->head = (c->head + 1) % c->room;
        c->taken++;
    }
    const bool full = c->count == c->room;
    c->count--;
    if (c->queued) {
        if (c->cap == 0 && taken) {
            kova_chan_wake_receipt(c);
            c->receipt = NULL;
        }
        if (c->count != 0) kova_chan_wake_one(&c->ready);
        if (c->receivers > 0) kova_chan_wake_one(&c->space);
        kova_sim_wake_all(c->waiting, &c->waiting_count);
    } else if (full || c->waiting_count != 0) {
        // Buffered senders only wait while full.
        kova_chan_wake_buffered(c);
    }
    kova_word_lock_drop(&c->lock);
}

// `os::chan_clone(state, sender)`.
KOVA_RT void kova_os_chan_clone(void *state, bool sender, const char *at) {
    (void)at;
    struct kova_chan *c = state;
    kova_word_lock_take(&c->lock);
    if (sender) c->senders++;
    else c->receivers++;
    kova_word_lock_drop(&c->lock);
}

// `os::chan_drop(state, sender)`.
KOVA_RT bool kova_os_chan_drop(void *state, bool sender, const char *at) {
    (void)at;
    struct kova_chan *c = state;
    kova_word_lock_take(&c->lock);
    if (sender) c->senders--;
    else c->receivers--;
    if (c->queued) {
        if (sender && c->senders == 0) kova_chan_wake_queue(&c->ready);
        if (!sender && c->receivers == 0) {
            kova_chan_wake_queue(&c->space);
            kova_chan_wake_receipt(c);
        }
        kova_sim_wake_all(c->waiting, &c->waiting_count);
    } else kova_chan_wake_buffered(c);
    const bool last = c->senders == 0 && c->receivers == 0;
    kova_word_lock_drop(&c->lock);
    return last;
}

// `os::chan_queued(state)`.
KOVA_RT size_t kova_os_chan_queued(void *state, const char *at) {
    (void)at;
    return ((struct kova_chan *)state)->count;
}

// `os::chan_slot(state, k)`.
KOVA_RT size_t kova_os_chan_slot(void *state, size_t k, const char *at) {
    (void)at;
    const struct kova_chan *c = state;
    return (c->head + k) % c->room;
}

// `os::chan_free(state)`.
KOVA_RT void kova_os_chan_free(void *state, const char *at) {
    (void)at;
    struct kova_chan *c = state;
    free(c->waiting);
    free(c);
}

