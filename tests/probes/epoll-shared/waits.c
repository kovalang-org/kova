// Exercise the real runtime in this translation unit so assertions can
// inspect private scheduler state without a test API in the shipped ABI.
struct kova_word_lock;
static void dropped(struct kova_word_lock *lock);
#define KOVA_WORD_LOCK_DROP(l) dropped(l)
#include "runtime/object.c"
#include <assert.h>

static const char site[] = "shared waits fixture";

static void start(void *self, void *task) {
    (void)self;
    kova_os_task_thread(task, site);
}

static void root_open(struct kova_group *g) {
    kova_group_open(g, NULL, start, NULL, true);
    kova_io_open(g, true, site);
}

struct job {
    struct kova_task task;
    void (*call)(void *);
    void *arg;
};

static void run(struct kova_task *t) {
    struct job *j = (struct job *)t;
    assert(kova_io_current != NULL);
    j->call(j->arg);
}

static void spawn(struct kova_group *g, void (*call)(void *), void *arg) {
    struct job *j = kova_alloc(sizeof *j, site);
    j->call = call;
    j->arg = arg;
    kova_spawn(g, &j->task, run, NULL, NULL, false, site);
}

struct source {
    struct kova_word_lock lock;
    struct kova_waiter *waiter;
    const struct kova_stop *stop;
    int value;
    int seen;
};

static void receive(void *arg) {
    struct source *s = arg;
    kova_word_lock_take(&s->lock);
    while (s->value == 0 && kova_stop_reason(s->stop) == 0)
        kova_park_notified(&s->lock, &s->waiter, s->stop, site);
    assert(s->waiter == NULL);
    s->seen = s->value != 0 ? s->value : -kova_stop_reason(s->stop);
    kova_word_lock_drop(&s->lock);
}

static void *publish(void *arg) {
    struct source *s = arg;
    kova_word_lock_take(&s->lock);
    assert(s->waiter != NULL);
    s->value = 42;
    kova_notify(s->waiter);
    kova_word_lock_drop(&s->lock);
    return NULL;
}

static void publish_native(struct source *s) {
    pthread_t thread;
    assert(pthread_create(&thread, NULL, publish, s) == 0);
    assert(pthread_join(thread, NULL) == 0);
}

static void open_gate(void *arg) {
    publish(arg);
}

static _Thread_local struct source *before_switch;
// Every unlock of a runtime lock, as a wrapped pthread_mutex_unlock.
static void dropped(struct kova_word_lock *lock) {
    kova_word_lock_release(lock);
    if (before_switch != NULL && lock == &before_switch->lock) {
        struct source *s = before_switch;
        before_switch = NULL;
        assert(kova_io_current != NULL && kova_io_current->owner->parked == NULL);
        publish_native(s);
    }
}

// A deadline can retire the wait, and the worker can finish, while the
// publisher still holds its outer lock. Keep only the transport alive.
static void *retire_worker(void *arg) {
    struct kova_waiter *w = arg;
    struct kova_wait_wake *owner = w->owner;
    kova_wait_retire(w);
    assert(owner->pending == NULL);
    free(w);
    kova_sys_wakeup_close(&owner->wakeup);
    assert(kova_sys_wakeup_open(&owner->wakeup) == 0);
    return NULL;
}

static void late_post(void) {
    for (int i = 0; i < 64; i++) {
        struct kova_wait_wake owner = {0};
        assert(kova_sys_wakeup_open(&owner.wakeup) == 0);
        struct kova_stop stop = {.until = UINT64_MAX};
        struct kova_waiter *w = malloc(sizeof *w);
        *w = (struct kova_waiter){.owner = &owner, .active = true};
        assert(kova_wait_begin(w, &stop) == 0);
        struct kova_word_lock outer = KOVA_WORD_LOCK_INIT;
        kova_word_lock_take(&outer);
        kova_stop_cancel(&stop, KOVA_CANCELLED, NULL);
        assert(owner.pending == w);
        pthread_t thread;
        assert(pthread_create(&thread, NULL, retire_worker, w) == 0);
        while (!(__atomic_load_n(&owner.wakeup.posts, __ATOMIC_RELAXED) & KOVA_CLOSING)) kova_spin();
        kova_word_lock_drop(&outer);
        assert(pthread_join(thread, NULL) == 0);
        uint64_t posts;
        assert(read(owner.wakeup.os[0], &posts, sizeof posts) == -1 && errno == EAGAIN);
        kova_sys_wakeup_close(&owner.wakeup);
    }
}

static void notified(void) {
    for (int early = 0; early < 2; early++) {
        struct source s = {.lock = KOVA_WORD_LOCK_INIT};
        struct kova_group g;
        root_open(&g);
        spawn(&g, receive, &s);
        if (early) before_switch = &s;
        kova_io_after_accept(site);
        if (early) assert(s.seen == 42 && before_switch == NULL);
        else {
            assert(g.io_worker->parked != NULL && s.seen == 0);
            publish_native(&s);
        }
        kova_group_end(&g);
        assert(s.seen == 42 && s.waiter == NULL);
    }
}

static uint64_t rings(int fd) {
    uint64_t n;
    if (read(fd, &n, sizeof n) == (ssize_t)sizeof n) return n;
    assert(errno == EAGAIN);
    return 0;
}

static struct kova_stop *request_at_park;

static void *request_stop(void *arg) {
    kova_stop_cancel(arg, KOVA_CANCELLED, NULL);
    return NULL;
}

int __real_poll(struct pollfd *, nfds_t, int);
int __wrap_poll(struct pollfd *fds, nfds_t count, int ms) {
    if (request_at_park != NULL) {
        pthread_t requester;
        assert(count == 1 && ms == -1);
        assert(pthread_create(&requester, NULL, request_stop, request_at_park) == 0);
        assert(pthread_join(requester, NULL) == 0);
        request_at_park = NULL;
        // By now the other thread's request must have rung this waiter.
        assert(__real_poll(fds, count, 0) == 1 && (fds[0].revents & POLLIN));
        return 1;
    }
    return __real_poll(fds, count, ms);
}

static void simulated_stop_set(void) {
    enum { count = 12 };
    struct kova_stop stops[count], narrowed[count];
    struct kova_turn slots[count], *all[count];
    struct kova_turns turns = {.all = all, .count = count};
    struct kova_world world = {.id = 1, .turns = &turns};
    for (size_t i = 0; i < count; i++) {
        stops[i] = (struct kova_stop){.until = UINT64_MAX};
        narrowed[i] = (struct kova_stop){.world = &world, .until = UINT64_MAX, .after = &stops[i], .due = KOVA_CANCELLED};
        slots[i] = (struct kova_turn){.stop = &narrowed[i]};
        all[i] = &slots[i];
    }
    request_at_park = &stops[count - 1]; // Not the first turn's stop, beyond the inline links.
    assert(kova_sim_await_request(&world, NULL) && request_at_park == NULL);
    assert(kova_stop_reason(slots[0].stop) == 0 && kova_stop_reason(slots[count - 1].stop) == KOVA_CANCELLED);
    for (size_t i = 0; i < count; i++) assert(stops[i].waits == NULL);
    // Already requested at registration: retry without parking, still unlink all entries.
    assert(kova_sim_await_request(&world, NULL));
    for (size_t i = 0; i < count; i++) assert(stops[i].waits == NULL);
    kova_waiter_close();
}

static void stop_batch(void) {
    struct kova_stop requested = {.until = UINT64_MAX}, unrelated = {.until = UINT64_MAX};
    struct kova_stop grace = {.after = &requested, .grace = 30000000, .due = KOVA_CANCELLED};
    struct kova_stop limit = {.until = UINT64_MAX, .due = KOVA_TIMED_OUT, .parent = &grace};
    struct source s[] = {{.lock = KOVA_WORD_LOCK_INIT, .stop = &requested},
                         {.lock = KOVA_WORD_LOCK_INIT, .stop = &requested},
                         {.lock = KOVA_WORD_LOCK_INIT, .stop = &grace},
                         {.lock = KOVA_WORD_LOCK_INIT, .stop = &unrelated},
                         {.lock = KOVA_WORD_LOCK_INIT, .stop = &limit}};
    struct kova_stop other_grace = {.after = &unrelated, .grace = grace.grace, .due = KOVA_CANCELLED};
    const struct kova_stop *native_stops[] = {&requested, &unrelated, &grace, &requested, &other_grace};
    struct kova_waiter native[sizeof native_stops / sizeof *native_stops] = {0};
    for (size_t i = 0; i < sizeof native / sizeof *native; i++) {
        assert(kova_sys_wakeup_open(&native[i].wakeup) == 0 && kova_wait_begin(&native[i], native_stops[i]) == 0);
    }
    struct kova_group g;
    root_open(&g);
    for (size_t i = 0; i < 5; i++) {
        spawn(&g, receive, &s[i]);
        kova_io_after_accept(site);
        assert(s[i].waiter != NULL && s[i].seen == 0);
    }
    assert(kova_stop_until(&grace) == UINT64_MAX);
    kova_stop_cancel(&requested, KOVA_CANCELLED, NULL);
    assert(rings(g.io_worker->wake.wakeup.os[0]) == 0); // These epoll waiters all belong to this worker.
    for (size_t i = 0; i < sizeof native / sizeof *native; i++) {
        assert(rings(native[i].wakeup.os[0]) == (i != 1 && i != 4));
        kova_wait_end(&native[i]);
        kova_sys_wakeup_close(&native[i].wakeup);
    }
    // The deadline at the exact grace cutoff must win the tie. No waiter
    // saw either date at registration. An unrelated arm still needs data.
    limit.until = kova_stop_until(&grace);
    assert(limit.until == requested.at + grace.grace);
    kova_io_after_accept(site);
    kova_io_after_accept(site);
    assert(s[0].seen == -KOVA_CANCELLED && s[1].seen == -KOVA_CANCELLED && s[3].seen == 0);
    publish_native(&s[3]);
    kova_group_end(&g);
    assert(s[2].seen == -KOVA_CANCELLED && s[3].seen == 42 && s[4].seen == -KOVA_TIMED_OUT);
    assert(requested.waits == NULL && unrelated.waits == NULL && grace.waits == NULL &&
           limit.waits == NULL && other_grace.waits == NULL && g.stop.waits == NULL);
}

static _Thread_local bool precise_poll;
static _Thread_local struct kova_stop *stop_before_poll;
int __real_epoll_wait(int, struct epoll_event *, int, int);
int __wrap_epoll_wait(int fd, struct epoll_event *events, int count, int ms) {
    assert(!precise_poll); // A finite deadline on a kernel with epoll_pwait2.
    if (stop_before_poll != NULL && ms != 0) {
        // The dispatcher didn't know the cutoff when it decided to sleep.
        // Request it off-worker, as a stop arriving during a kernel wait would.
        pthread_t requester;
        assert(ms == -1);
        assert(pthread_create(&requester, NULL, request_stop, stop_before_poll) == 0);
        assert(pthread_join(requester, NULL) == 0);
        stop_before_poll = NULL;
    }
    return __real_epoll_wait(fd, events, count, ms);
}

// Check which wait handles a timer without relying on how promptly the OS
// schedules us. An event already in the queue must beat the deadline.
static void timer_poll(void) {
    struct kova_io_worker w;
    kova_io_init_worker(&w, NULL, 4096, site);
#ifdef SYS_epoll_pwait2
    const struct timespec zero = {0};
    precise_poll = syscall(SYS_epoll_pwait2, w.epoll, w.events, 1, &zero, NULL, sizeof(uint64_t)) == 0;
#endif
    kova_sys_wakeup_post(&w.wake.wakeup);
    kova_io_poll(&w, kova_sys_monotonic() + 1000000001);
    precise_poll = false;
    assert(w.event_count == 1 && w.events[0].data.u64 == 0);
    kova_sys_wakeup_take(&w.wake.wakeup);
    kova_io_poll(&w, 1); // Already past, no unsigned wrap to a long delay.
    assert(w.event_count == 0);
    kova_sys_wakeup_close(&w.wake.wakeup);
    assert(close(w.epoll) == 0);
}

static void late_grace(void) {
    struct kova_stop requested = {.until = UINT64_MAX};
    struct kova_stop grace = {.after = &requested, .grace = 20000000, .due = KOVA_CANCELLED};
    struct source s = {.lock = KOVA_WORD_LOCK_INIT, .stop = &grace};
    struct kova_group g;
    root_open(&g);
    spawn(&g, receive, &s);
    kova_io_after_accept(site);
    assert(s.waiter != NULL && s.seen == 0 && kova_stop_until(&grace) == UINT64_MAX);
    stop_before_poll = &requested;
    kova_group_end(&g);
    assert(stop_before_poll == NULL && s.seen == -KOVA_CANCELLED && s.waiter == NULL);
}

struct relay {
    struct kova_group *group;
    struct source source;
    int fd, turns;
    bool read;
};

static void relay_wait(void *arg) {
    struct relay *r = arg;
    for (int i = 0; i < 4; i++) {
        kova_word_lock_take(&r->source.lock);
        r->source.value = 0;
        kova_word_lock_drop(&r->source.lock);
        spawn(r->group, open_gate, &r->source);
        receive(&r->source);
        r->turns++;
    }
    assert(r->read); // The socket may not wait for the notification chain to drain.
}

static void socket_wait(void *arg) {
    struct relay *r = arg;
    assert(kova_io_park(r->fd, EPOLLIN, NULL, NULL, site));
    char ch;
    assert(read(r->fd, &ch, 1) == 1 && ch == 'x');
    r->read = true;
}

static void ready_work(void) {
    int pair[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, pair) == 0);
    struct kova_group g;
    root_open(&g);
    struct relay r = {.group = &g, .source.lock = KOVA_WORD_LOCK_INIT, .fd = pair[0]};
    spawn(&g, socket_wait, &r);
    kova_io_after_accept(site);
    assert(g.io_worker->parked->arms[0].fd != NULL && !r.read);
    spawn(&g, relay_wait, &r);
    kova_io_after_accept(site);
    assert(r.source.waiter != NULL && r.turns == 0);
    assert(write(pair[1], "x", 1) == 1);
    kova_group_end(&g);
    assert(r.turns == 4 && r.read);
    assert(close(pair[0]) == 0 && close(pair[1]) == 0);
}

struct channel {
    struct kova_chan *state;
    int slot;
};

struct channel_call {
    struct channel *ch;
    struct kova_stop *stop;
    int value;
    int outcome;
};

static void send_value(void *arg) {
    struct channel_call *s = arg;
    struct channel *c = s->ch;
    if (kova_os_chan_send(c->state, NULL, s->stop, site) == 0) {
        s->outcome = -1;
        return;
    }
    assert(c->slot == 0);
    c->slot = s->value;
    if (kova_os_chan_sent(c->state, NULL, s->stop, site)) {
        s->outcome = 1;
        return;
    }
    assert(c->slot == s->value); // Retraction still owns the slot and value.
    c->slot = 0;
    kova_os_chan_received(c->state, false, site);
    s->outcome = -1;
}

static void receive_value(void *arg) {
    struct channel_call *r = arg;
    struct channel *c = r->ch;
    if (kova_os_chan_receive(c->state, NULL, r->stop, site) == 0) {
        r->outcome = -1;
        return;
    }
    assert(c->slot != 0);
    r->outcome = c->slot;
    c->slot = 0;
    kova_os_chan_received(c->state, true, site);
}

static void *native_receive(void *arg) {
    assert(kova_io_group == NULL);
    receive_value(arg);
    kova_waiter_close();
    return NULL;
}

static void receive_local(void *arg) {
    receive_value(arg);
    // Check before returning to the dispatcher, which could drain an eventfd.
    assert(rings(kova_io_owner->wake.wakeup.os[0]) == 0);
}

static void local_handoff(void) {
    struct channel c = {.state = kova_os_chan_new(0, site)};
    struct channel_call sent = {.ch = &c, .value = 42}, got = {.ch = &c};
    struct kova_group g;
    root_open(&g);
    spawn(&g, send_value, &sent);
    kova_io_after_accept(site);
    assert(sent.outcome == 0 && c.slot == 42 && c.state->receipt != NULL && *c.state->receipt != NULL);
    spawn(&g, receive_local, &got);
    kova_group_end(&g);
    assert(sent.outcome == 1 && got.outcome == 42);
    assert(!kova_os_chan_drop(c.state, true, site));
    assert(kova_os_chan_drop(c.state, false, site));
    kova_os_chan_free(c.state, site);
}

static void handoff(void) {
    struct channel c = {.state = kova_os_chan_new(0, site)};
    struct kova_stop cancel[] = {{.until = UINT64_MAX}, {.until = UINT64_MAX}};
    struct channel_call a = {.ch = &c, .value = 41, .stop = &cancel[0]};
    struct channel_call b = {.ch = &c, .value = 42, .stop = &cancel[1]};
    struct channel_call got = {.ch = &c};
    struct kova_group g;
    root_open(&g);
    spawn(&g, send_value, &a);
    kova_io_after_accept(site);
    assert(c.slot == a.value && a.outcome == 0 && c.state->receipt != NULL && *c.state->receipt != NULL);
    spawn(&g, send_value, &b);
    kova_io_after_accept(site);
    assert(c.slot == a.value && b.outcome == 0 && c.state->receipt != NULL && *c.state->receipt != NULL
           && c.state->space.first != NULL && c.state->space.first->parked != NULL);
    kova_stop_cancel(&cancel[0], KOVA_CANCELLED, NULL);
    kova_io_after_accept(site);
    assert(a.outcome == -1 && b.outcome == 0 && c.slot == 0);
    kova_io_after_accept(site);
    assert(b.outcome == 0 && c.slot == b.value);
    pthread_t thread;
    assert(pthread_create(&thread, NULL, native_receive, &got) == 0);
    assert(pthread_join(thread, NULL) == 0);
    assert(got.outcome == b.value && b.outcome == 0);
    kova_stop_cancel(&cancel[1], KOVA_CANCELLED, NULL);
    assert(!kova_os_chan_drop(c.state, false, site));
    kova_group_end(&g);
    assert(b.outcome == 1 && c.state->receipt == NULL && c.state->space.first == NULL);
    assert(kova_os_chan_drop(c.state, true, site));
    kova_os_chan_free(c.state, site);
}

static void close_rendezvous(void) {
    struct channel c = {.state = kova_os_chan_new(0, site)};
    struct channel_call pending = {.ch = &c, .value = 17};
    struct kova_group g;
    root_open(&g);
    spawn(&g, send_value, &pending);
    kova_io_after_accept(site);
    assert(c.slot == 17 && pending.outcome == 0 && c.state->receipt != NULL && *c.state->receipt != NULL);
    assert(!kova_os_chan_drop(c.state, false, site));
    kova_group_end(&g);
    assert(pending.outcome == -1 && c.slot == 0 && c.state->taken == 0 && c.state->receipt == NULL);
    assert(kova_os_chan_drop(c.state, true, site));
    kova_os_chan_free(c.state, site);
}

static bool native_subscribed(struct kova_chan *c) {
    bool found = false;
    kova_word_lock_take(&c->lock);
    for (struct kova_chan_waiter *p = c->ready.first; p != NULL; p = p->next)
        if (p->parked->owner == NULL) found = true;
    kova_word_lock_drop(&c->lock);
    return found;
}

// All three waits are on this worker, so none can retry until we yield.
static void buffered_handoff(void) {
    struct channel c = {.state = kova_os_chan_new(1, site)};
    struct kova_stop cancel = {.until = UINT64_MAX};
    struct channel_call a = {.ch = &c, .stop = &cancel}, b = {.ch = &c}, d = {.ch = &c};
    struct channel_call data = {.ch = &c, .value = 7};
    struct kova_group g;
    root_open(&g);
    spawn(&g, receive_value, &a);
    kova_io_after_accept(site);
    spawn(&g, receive_value, &b);
    kova_io_after_accept(site);
    spawn(&g, receive_value, &d);
    kova_io_after_accept(site);
    struct kova_chan_queue *q = &c.state->ready;
    struct kova_chan_waiter *second = q->first->next;
    assert(second != NULL && second != q->last);
    send_value(&data);
    assert(q->first->parked->notified);
    assert(!second->parked->notified);
    kova_stop_cancel(&cancel, KOVA_CANCELLED, NULL);
    kova_io_after_accept(site);
    assert(a.outcome == -1 && q->notified && q->first == second);
    assert(!kova_os_chan_drop(c.state, true, site));
    kova_group_end(&g);
    assert(a.outcome == -1 && ((b.outcome == 7 && d.outcome == -1) || (d.outcome == 7 && b.outcome == -1)));
    assert(kova_os_chan_drop(c.state, false, site));
    kova_os_chan_free(c.state, site);
}

static void mixed_channel(void) {
    struct channel c = {.state = kova_os_chan_new(1, site)};
    struct kova_stop cancel = {.until = UINT64_MAX};
    struct channel_call stopped = {.ch = &c, .stop = &cancel};
    struct channel_call got = {.ch = &c};
    struct channel_call data = {.ch = &c, .value = 7};
    struct channel_call closed = {.ch = &c};
    struct kova_group g;
    root_open(&g);
    spawn(&g, receive_value, &stopped);
    kova_io_after_accept(site);
    assert(c.state->ready.first && stopped.outcome == 0);
    pthread_t thread;
    assert(pthread_create(&thread, NULL, native_receive, &got) == 0);
    while (!native_subscribed(c.state)) sched_yield();
    kova_stop_cancel(&cancel, KOVA_CANCELLED, NULL);
    spawn(&g, send_value, &data);
    kova_io_after_accept(site); // Data can be available before the stopped arm retries.
    assert(data.outcome == 1 && stopped.outcome == -1);
    assert(pthread_join(thread, NULL) == 0);
    assert(got.outcome == 7 && c.slot == 0);

    // This time no native consumer can take the ready value first: the
    // stopped waiter must leave it queued for a later receiver.
    cancel = (struct kova_stop){.until = UINT64_MAX};
    stopped.outcome = 0;
    spawn(&g, receive_value, &stopped);
    kova_io_after_accept(site);
    assert(c.state->ready.first && stopped.outcome == 0);
    kova_stop_cancel(&cancel, KOVA_CANCELLED, NULL);
    spawn(&g, send_value, &data);
    kova_io_after_accept(site);
    assert(stopped.outcome == -1 && c.slot == 7);
    spawn(&g, receive_value, &got);
    kova_io_after_accept(site);
    assert(got.outcome == 7 && c.slot == 0);
    spawn(&g, receive_value, &closed);
    kova_io_after_accept(site);
    assert(c.state->ready.first && closed.outcome == 0);
    assert(!kova_os_chan_drop(c.state, true, site));
    kova_group_end(&g);
    assert(closed.outcome == -1 && !c.state->ready.first);
    assert(kova_os_chan_drop(c.state, false, site));
    kova_os_chan_free(c.state, site);
}

static bool waiting(struct source *s) {
    kova_word_lock_take(&s->lock);
    const bool ready = s->waiter != NULL;
    kova_word_lock_drop(&s->lock);
    return ready;
}

struct mutex_case {
    struct kova_mutex *m;
    struct source gate;
    int value;
    bool held, entered;
};

static void hold_mutex(void *arg) {
    struct mutex_case *p = arg;
    kova_mutex_lock(p->m, site);
    p->held = true;
    receive(&p->gate);
    p->value = 42;
    kova_mutex_unlock(p->m);
}

static void contend_mutex(void *arg) {
    struct mutex_case *p = arg;
    kova_mutex_lock(p->m, site);
    assert(p->value == 42);
    p->entered = true;
    kova_mutex_unlock(p->m);
}

static void progress(void *arg) {
    struct mutex_case *p = arg;
    assert(__atomic_load_n(&p->m->state, __ATOMIC_RELAXED) == 2);
    publish(&p->gate);
}

static void *native_hold_mutex(void *arg) {
    hold_mutex(arg);
    kova_waiter_close();
    return NULL;
}

static void *native_contend_mutex(void *arg) {
    contend_mutex(arg);
    return NULL;
}

static void mutex_progress(void) {
    for (int native_holder = 0; native_holder < 2; native_holder++) {
        struct mutex_case p = {.m = kova_os_mutex_new(site), .gate.lock = KOVA_WORD_LOCK_INIT};
        struct kova_group g;
        root_open(&g);
        pthread_t thread;
        if (native_holder) {
            assert(pthread_create(&thread, NULL, native_hold_mutex, &p) == 0);
            while (!waiting(&p.gate)) sched_yield();
        } else {
            spawn(&g, hold_mutex, &p);
            kova_io_after_accept(site);
            assert(waiting(&p.gate));
            assert(pthread_create(&thread, NULL, native_contend_mutex, &p) == 0);
            while (__atomic_load_n(&p.m->state, __ATOMIC_RELAXED) != 2) sched_yield();
        }
        spawn(&g, contend_mutex, &p);
        kova_io_after_accept(site);
        assert(p.held && !p.entered && p.gate.seen == 0);
        // The holder cannot release until a third task sharing this worker
        // runs. For a native holder that release also has to ring the worker.
        spawn(&g, progress, &p);
        kova_group_end(&g);
        assert(pthread_join(thread, NULL) == 0);
        assert(p.entered && p.gate.seen == 42);
        kova_os_mutex_free(p.m, site);
    }
}

struct rw_call {
    struct kova_rwmutex *m;
    struct source *gate;
    int *value;
    int seen;
};

static void read_lock(void *arg) {
    struct rw_call *p = arg;
    struct kova_rw_hold h = {.state = p->m};
    assert(kova_rw_holds == NULL);
    kova_rwmutex_lock_shared(&h, site);
    assert(kova_rw_holds == &h && h.task == kova_lock_id(kova_task_now));
    p->seen = *p->value;
    if (p->gate != NULL) receive(p->gate);
    assert(kova_rw_holds == &h && h.task == kova_lock_id(kova_task_now) && p->seen == *p->value);
    kova_rwmutex_unlock_shared(&h);
    assert(kova_rw_holds == NULL);
}

static void write_lock(void *arg) {
    struct rw_call *p = arg;
    assert(kova_rw_holds == NULL);
    kova_rwmutex_lock(p->m, site);
    p->seen = ++*p->value;
    receive(p->gate);
    kova_rwmutex_unlock(p->m);
}

static void *native_write_lock(void *arg) {
    write_lock(arg);
    kova_waiter_close();
    return NULL;
}

static void native_roots(void) {
    // Unlike pool jobs, a native caller outside a group has no task record.
    // Neither does the dispatcher root. They must not look like one owner.
    struct kova_group g;
    root_open(&g);
    assert(kova_task_now == NULL);
    struct mutex_case p = {.m = kova_os_mutex_new(site), .gate.lock = KOVA_WORD_LOCK_INIT};
    pthread_t thread;
    assert(pthread_create(&thread, NULL, native_hold_mutex, &p) == 0);
    while (!waiting(&p.gate)) sched_yield();
    spawn(&g, progress, &p);
    contend_mutex(&p);
    assert(pthread_join(thread, NULL) == 0 && p.entered);
    kova_os_mutex_free(p.m, site);

    struct kova_rwmutex *m = kova_os_rwmutex_new(site);
    struct source gate = {.lock = KOVA_WORD_LOCK_INIT};
    int value = 10;
    struct rw_call writer = {.m = m, .gate = &gate, .value = &value};
    struct rw_call reader = {.m = m, .value = &value};
    assert(pthread_create(&thread, NULL, native_write_lock, &writer) == 0);
    while (!waiting(&gate)) sched_yield();
    spawn(&g, open_gate, &gate);
    read_lock(&reader);
    kova_group_end(&g);
    assert(pthread_join(thread, NULL) == 0 && reader.seen == 11);
    kova_os_rwmutex_free(m, site);
}

static void rw_phases(void) {
    struct kova_rwmutex *m = kova_os_rwmutex_new(site);
    struct source gates[] = {{.lock = KOVA_WORD_LOCK_INIT}, {.lock = KOVA_WORD_LOCK_INIT},
                             {.lock = KOVA_WORD_LOCK_INIT}, {.lock = KOVA_WORD_LOCK_INIT}};
    int value = 10;
    struct rw_call first = {.m = m, .gate = &gates[0], .value = &value};
    struct rw_call writer = {.m = m, .gate = &gates[1], .value = &value};
    struct rw_call batch = {.m = m, .gate = &gates[2], .value = &value};
    struct rw_call next = {.m = m, .gate = &gates[3], .value = &value};
    struct rw_call late = {.m = m, .value = &value};
    struct kova_group g;
    root_open(&g);
    spawn(&g, read_lock, &first);
    kova_io_after_accept(site);
    assert(first.seen == 10 && waiting(&gates[0]) && kova_rw_holds == NULL);
    spawn(&g, write_lock, &writer);
    kova_io_after_accept(site);
    assert(writer.seen == 0 && __atomic_load_n(&m->departing, __ATOMIC_RELAXED) == 1);
    spawn(&g, read_lock, &batch);
    kova_io_after_accept(site);
    assert(batch.seen == 0 && g.io_worker->parked != NULL);
    publish(&gates[0]);
    kova_io_after_accept(site);
    kova_io_after_accept(site);
    assert(writer.seen == 11 && batch.seen == 0 && waiting(&gates[1]));
    pthread_t thread;
    assert(pthread_create(&thread, NULL, native_write_lock, &next) == 0);
    while (__atomic_load_n(&m->writer, __ATOMIC_RELAXED) != 2) sched_yield();
    publish(&gates[1]);
    kova_io_after_accept(site); // First writer releases, but the reader has not run yet.
    assert(batch.seen == 0);
    while (__atomic_load_n(&m->departing, __ATOMIC_RELAXED) != 1) sched_yield();
    spawn(&g, read_lock, &late);
    kova_io_after_accept(site); // Starts the late reader before dispatching the released batch.
    assert(batch.seen == 11 && late.seen == 0 && waiting(&gates[2]));
    publish(&gates[2]);
    kova_io_after_accept(site);
    while (!waiting(&gates[3])) sched_yield();
    assert(next.seen == 12 && late.seen == 0);
    publish(&gates[3]);
    kova_group_end(&g);
    assert(pthread_join(thread, NULL) == 0);
    assert(late.seen == 12 && kova_rw_holds == NULL);
    kova_os_rwmutex_free(m, site);
}

struct join_case {
    struct kova_group *inner;
    struct source native_gate, owner_gate;
    bool early, fail, complete;
    int native_result, dropped;
};

static void native_result(struct kova_task *t) {
    struct job *j = (struct job *)t;
    struct join_case *p = j->arg;
    assert(kova_io_current == NULL && kova_task_now == t);
    p->native_result = 42;
}

static void start_cpu(void *self, void *task) {
    (void)self;
    kova_os_task_pool(task, site);
}

static void cpu_first(struct kova_task *t) {
    struct join_case *p = ((struct job *)t)->arg;
    assert(kova_io_group == NULL);
    receive(&p->native_gate);
    t->failed = p->fail;
}

static void cpu_second(struct kova_task *t) {
    struct join_case *p = ((struct job *)t)->arg;
    assert(kova_io_group == NULL && !p->fail);
    // A nested CPU group can finish with one slot. The real I/O group the
    // same task opens must instead use the native thread scheduler.
    struct kova_group g;
    kova_group_open(&g, NULL, start_cpu, NULL, false);
    struct job *j = kova_alloc(sizeof *j, site);
    j->arg = p;
    kova_spawn(&g, &j->task, native_result, NULL, NULL, false, site);
    kova_group_end(&g);
    assert(p->native_result == 42);
    p->native_result = 0;
    root_open(&g);
    assert(g.io_worker == NULL);
    j = kova_alloc(sizeof *j, site);
    j->arg = p;
    kova_spawn(&g, &j->task, native_result, NULL, NULL, false, site);
    kova_group_end(&g);
    assert(p->native_result == 42);
}

static void discard_pending(struct kova_task *t) {
    struct join_case *p = ((struct job *)t)->arg;
    assert(kova_io_group == NULL && p->fail);
    p->dropped++;
}

static void join_cpu(void *arg) {
    struct join_case *p = arg;
    struct kova_group g;
    kova_group_open(&g, NULL, start_cpu, NULL, false);
    kova_io_open(&g, false, site);
    kova_group_limit(&g, 1, site);
    struct job *first = kova_alloc(sizeof *first, site), *second = kova_alloc(sizeof *second, site);
    first->arg = second->arg = p;
    kova_spawn(&g, &first->task, cpu_first, NULL, NULL, true, site);
    kova_spawn(&g, &second->task, cpu_second, NULL, discard_pending, true, site);
    p->inner = &g;
    if (p->early) receive(&p->owner_gate);
    kova_group_wait(&g);
    assert(g.parked == NULL);
    assert(g.first == &first->task && g.first->next == &second->task && g.last == &second->task);
    if (p->fail) {
        assert(g.failed == &first->task && second->task.taken && p->dropped == 1 && p->native_result == 0);
        assert(kova_stop_reason(&g.stop) == KOVA_CANCELLED);
    } else assert(g.failed == NULL && p->dropped == 0 && p->native_result == 42);
    p->inner = NULL;
    p->complete = true;
    kova_group_end(&g);
}

static void joins(void) {
    // Use the real CPU scheduler with one slot regardless of the test host's mask.
    kova_program_cpu.limit = 1;
    for (int phase = 0; phase < 3; phase++) {
        struct join_case p = {.native_gate.lock = KOVA_WORD_LOCK_INIT, .owner_gate.lock = KOVA_WORD_LOCK_INIT,
                              .early = phase == 0, .fail = phase == 2};
        struct kova_group g;
        root_open(&g);
        spawn(&g, join_cpu, &p);
        kova_io_after_accept(site);
        assert(p.inner != NULL && !p.complete);
        if (p.early) assert(p.inner->parked == NULL && waiting(&p.owner_gate));
        else assert(p.inner->parked != NULL && p.inner->parked->owner == &g.io_worker->wake);
        while (!waiting(&p.native_gate)) sched_yield();
        if (p.early) {
            publish(&p.native_gate);
            // The owner is still gated, so it can't be the task that does this join.
            // Wait for the worker's completion under the group's publication lock.
            kova_word_lock_take(&p.inner->lock);
            while (p.inner->unfinished != 0) {
                kova_word_lock_drop(&p.inner->lock);
                sched_yield();
                kova_word_lock_take(&p.inner->lock);
            }
            assert(p.inner->parked == NULL && !p.complete);
            kova_word_lock_drop(&p.inner->lock);
            publish(&p.owner_gate);
        } else spawn(&g, open_gate, &p.native_gate);
        kova_group_end(&g);
        assert(p.complete && p.inner == NULL);
    }
    kova_word_lock_take(&kova_program_cpu.lock);
    assert(kova_program_cpu.ready.first == NULL && kova_program_cpu.woken.first == NULL);
    kova_word_lock_drop(&kova_program_cpu.lock);
}

// Each row is one expected getrandom on the current fill's buffer. A negative
// result injects errno. Only a sibling on the sole worker can release a wait.
static uint8_t draw[1024 * 1024], refused[2];
static int resume_fill[2];
static const struct draw_step {
    size_t offset, count;
    unsigned flags;
    ssize_t result;
    bool wait;
} draws[] = {
    {0, 1, GRND_NONBLOCK, -ENOSYS, false},
    {0, 2, GRND_NONBLOCK, -EPERM, false},
    {0, 3, GRND_NONBLOCK, 0, false},
    {0, 4, GRND_NONBLOCK, -EAGAIN, false},
    {0, 4, 0, -EFAULT, false},
    {0, 5, GRND_NONBLOCK, -EAGAIN, false},
    {0, 5, 0, -EAGAIN, false},
    {0, 255, GRND_NONBLOCK, 255, false},
    {0, 256, GRND_NONBLOCK, 256, false},
    {0, 257, 0, 1, false},
    {1, 256, 0, -EINTR, false},
    {1, 256, 0, 256, false},
    {0, 16, GRND_NONBLOCK, 3, false},
    {3, 13, GRND_NONBLOCK, -EINTR, false},
    {3, 13, GRND_NONBLOCK, -EAGAIN, false},
    {3, 13, 0, 13, true},
    {0, sizeof draw, 0, sizeof draw, true},
};
static size_t next_draw;
ssize_t __real_getrandom(void *, size_t, unsigned);
ssize_t __wrap_getrandom(void *p, size_t n, unsigned flags) {
    if (p == refused) {
        errno = n == 1 ? EINTR : 0;
        return -1;
    }
    if ((uintptr_t)p - (uintptr_t)draw >= sizeof draw) return __real_getrandom(p, n, flags);
    assert(next_draw < sizeof draws / sizeof *draws);
    const struct draw_step *s = &draws[next_draw++];
    assert(p == draw + s->offset && n == s->count && flags == s->flags);
    assert(flags ? kova_io_current != NULL : !kova_io_native_active());
    if (s->wait) {
        char c;
        assert(read(resume_fill[0], &c, 1) == 1);
    }
    if (s->result <= 0) {
        errno = s->result == 0 ? EINTR : (int)-s->result;
        return s->result == 0 ? 0 : -1;
    }
    memset(p, s->offset ? 2 : 1, s->result);
    return s->result;
}

static void fill(void *arg) {
    const size_t n = *(size_t *)arg;
    memset(draw, 0, n);
    assert(kova_sys_entropy(draw, n) == 0);
    const size_t prefix = n == 16 ? 3 : n == 257 ? 1 : n;
    for (size_t i = 0; i < n; i++) assert(draw[i] == (i < prefix ? 1 : 2));
}

static void resume(void *unused) {
    (void)unused;
    assert(write(resume_fill[1], "x", 1) == 1);
}

static void entropy_edges(void *unused) {
    (void)unused;
    assert(kova_sys_entropy(draw, 0) == 0);
    assert(kova_sys_entropy(draw, 1) == ENOSYS);
    assert(kova_sys_entropy(draw, 2) == EPERM);
    assert(kova_sys_entropy(draw, 3) == EIO);
    assert(kova_sys_entropy(draw, 4) == EFAULT);
    assert(kova_sys_entropy(draw, 5) == EAGAIN);
    assert(kova_sys_entropy(refused, 1) == EINTR); // Persistent interruption.
    assert(kova_sys_entropy(refused, 2) == EIO); // Failure without errno.
    for (size_t n = 255; n <= 257; n++) fill(&n);
}

static void entropy(void) {
    struct kova_group g;
    root_open(&g);
    spawn(&g, entropy_edges, NULL);
    kova_group_end(&g);

    assert(pipe(resume_fill) == 0);
    size_t sizes[] = {16, sizeof draw};
    for (size_t i = 0; i < 2; i++) {
        root_open(&g);
        spawn(&g, fill, &sizes[i]);
        kova_io_after_accept(site);
        assert(g.io_worker->parked != NULL);
        spawn(&g, resume, NULL);
        kova_group_end(&g);
    }
    close(resume_fill[0]);
    close(resume_fill[1]);
    assert(next_draw == sizeof draws / sizeof *draws);
}

int main(void) {
    late_post();
    entropy();
    notified();
    simulated_stop_set();
    stop_batch();
    timer_poll();
    late_grace();
    ready_work();
    local_handoff();
    handoff();
    close_rendezvous();
    buffered_handoff();
    mixed_channel();
    mutex_progress();
    native_roots();
    rw_phases();
    joins();
    return 0;
}
