// Whose turn it is to read or write what only one call at a time can be made on, as a pipe that isn't open for overlapped
// I/O, whose second call no stop could end, or the console's keys. It is held over a wait, as no lock is, and a stop ends
// the wait for it.
struct kova_claim {
    struct kova_word_lock lock; // over the rest
    bool taken;
    uint32_t asking; // of those who wait for it, the ones it goes to first
    HANDLE asked; // that there are some: an event, made when it is needed
    struct kova_subscription *waiting;
};

static HANDLE kova_claim_event(bool set) {
    const HANDLE event = CreateEventW(NULL, TRUE, set, NULL);
    if (event == NULL) kova_panic("the system can't make another event for a wait", NULL);
    return event;
}

// Takes the turn: 0, or the reason of `stop`. One who `asks` has whoever holds it give it up soon, and is the next.
static uint8_t kova_claim_take(struct kova_claim *t, bool asks, const struct kova_stop *stop, const char *at) {
    int stopped = 0;
    kova_word_lock_take(&t->lock);
    if (asks && t->asking++ == 0 && t->asked != NULL) SetEvent(t->asked);
    while (stopped == 0 && (t->taken || (!asks && t->asking != 0))) {
        kova_park_subscribed(&t->lock, &t->waiting, NULL, stop, at);
        stopped = kova_stop_reason(stop);
    }
    if (asks) t->asking--;
    if (stopped == 0) t->taken = true;
    else kova_notify_subscribed(t->waiting, NULL); // one who asked may have been all that the others waited for
    kova_word_lock_drop(&t->lock);
    return (uint8_t)stopped;
}

// Takes the turn if nobody has it or waits to be the next.
static bool kova_claim_try(struct kova_claim *t) {
    kova_word_lock_take(&t->lock);
    const bool free = !t->taken && t->asking == 0;
    if (free) t->taken = true;
    kova_word_lock_drop(&t->lock);
    return free;
}

// What tells the one whose turn it is that another asks for it.
static HANDLE kova_claim_asked(struct kova_claim *t) {
    kova_word_lock_take(&t->lock);
    if (t->asked == NULL) t->asked = kova_claim_event(t->asking != 0);
    const HANDLE asked = t->asked;
    kova_word_lock_drop(&t->lock);
    return asked;
}

static void kova_claim_give(struct kova_claim *t) {
    kova_word_lock_take(&t->lock);
    t->taken = false;
    if (t->asked != NULL) {
        CloseHandle(t->asked);
        t->asked = NULL;
    }
    kova_notify_subscribed(t->waiting, NULL);
    kova_word_lock_drop(&t->lock);
}
