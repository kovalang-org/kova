// With one usable CPU, a native channel wake decided under the channel's lock is made
// after its release, so the woken thread doesn't find the lock still held; with more,
// it is made under the lock. More parked waiters than the pending wakes a thread keeps
// are all woken too.
struct kova_word_lock;
static void dropped(struct kova_word_lock *lock);
#define KOVA_WORD_LOCK_DROP(l) dropped(l)
#include "runtime/object.c"
#include <assert.h>

static const char site[] = "native channel wake after the lock's release";
static struct kova_chan *watched;
static uint32_t *sender_note;
static int checked;
static bool deferred;

static void dropped(struct kova_word_lock *lock) {
    const struct kova_chan *c = __atomic_load_n(&watched, __ATOMIC_ACQUIRE);
    uint32_t *note = __atomic_load_n(&sender_note, __ATOMIC_ACQUIRE);
    if (c != NULL && lock == &c->lock && note != NULL &&
        __atomic_load_n(note, __ATOMIC_RELAXED) == KOVA_NOTE_READY) {
        // The receive has notified the parked sender: woken after this release only on one CPU.
        if (deferred) assert(kova_wakes_due_count == 1 && kova_wakes_due[0] == note);
        else assert(kova_wakes_due_count == 0);
        assert(__atomic_load_n(&lock->state, __ATOMIC_RELAXED) != 0);
        __atomic_add_fetch(&checked, 1, __ATOMIC_RELAXED);
    }
    kova_word_lock_release(lock);
}

static void *sender(void *arg) {
    struct kova_chan *c = arg;
    __atomic_store_n(&sender_note, &kova_me.note, __ATOMIC_RELEASE);
    // The channel is full: this send parks until the receive below makes room.
    const size_t slot = kova_os_chan_send(c, NULL, NULL, site);
    assert(slot != 0);
    assert(kova_os_chan_sent(c, NULL, NULL, site));
    return NULL;
}

static void *receiver(void *arg) {
    struct kova_chan *c = arg;
    // Ends at the close; a receive of nothing releases the lock itself.
    assert(kova_os_chan_receive(c, NULL, NULL, site) == 0);
    return NULL;
}

static size_t subscribers(struct kova_chan *c) {
    size_t n = 0;
    kova_word_lock_take(&c->lock);
    for (struct kova_subscription *s = c->parked; s != NULL; s = s->next) {
        if (s->waiter != NULL && __atomic_load_n(&s->waiter->note, __ATOMIC_RELAXED) == KOVA_NOTE_PARKED) n++;
    }
    struct kova_chan_queue *q = c->count == 0 ? &c->ready : &c->space;
    for (struct kova_chan_waiter *s = q->first; s != NULL; s = s->next) {
        if (s->parked != NULL && __atomic_load_n(&s->parked->note, __ATOMIC_RELAXED) == KOVA_NOTE_PARKED) n++;
    }
    kova_word_lock_drop(&c->lock);
    return n;
}

int main(int argc, char **argv) {
    // `one` when run on a single CPU, `many` otherwise; the runtime reads the affinity.
    assert(argc == 2);
    deferred = kova_spins() == 0;
    assert(deferred == (strcmp(argv[1], "one") == 0));
    struct kova_chan *c = kova_os_chan_new(1, site);
    assert(kova_os_chan_send(c, NULL, NULL, site) == 1);
    assert(kova_os_chan_sent(c, NULL, NULL, site));
    pthread_t t;
    assert(pthread_create(&t, NULL, sender, c) == 0);
    while (subscribers(c) != 1) sched_yield();
    __atomic_store_n(&watched, c, __ATOMIC_RELEASE);
    assert(kova_os_chan_receive(c, NULL, NULL, site) == 1);
    kova_os_chan_received(c, true, site);
    __atomic_store_n(&watched, NULL, __ATOMIC_RELEASE);
    assert(__atomic_load_n(&checked, __ATOMIC_RELAXED) == 1 && kova_wakes_due_count == 0);
    assert(pthread_join(t, NULL) == 0);
    assert(kova_os_chan_receive(c, NULL, NULL, site) == 1);
    kova_os_chan_received(c, true, site);

    // Closing the last sender wakes every parked receiver, past the pending limit.
    enum { receivers = 6 };
    pthread_t r[receivers];
    for (int i = 0; i < receivers; i++) assert(pthread_create(&r[i], NULL, receiver, c) == 0);
    while (subscribers(c) != receivers) sched_yield();
    assert(!kova_os_chan_drop(c, true, site));
    assert(kova_wakes_due_count == 0);
    for (int i = 0; i < receivers; i++) assert(pthread_join(r[i], NULL) == 0);
    assert(kova_os_chan_drop(c, false, site));
    kova_os_chan_free(c, site);
}
