// The stops `std::Stop.on` made that haven't happened, the real OS's and every simulated world's, and
// what they hold. The real OS holds a signal while a stop of its own lists it, and calls
// `kova_signals_request` once one came (`kova_real_signals_hold`). A stop of a simulated world, `made`
// its `id`, holds nothing of the OS: `testing::signal` requests it (`kova_os_sim_signal`), and a
// child's `child.signal`. A stop requested lets go of every signal it lists.
struct kova_held {
    struct kova_stop *stop;
    struct kova_held *next;
};

// How many signals a stop may list: bit `n - 1` of its `held` for the one numbered `n`.
#define KOVA_SIGNALS 64

KOVA_STATE struct {
    struct kova_word_lock lock;
    struct kova_held *first;
} kova_signals = {.lock = KOVA_WORD_LOCK_INIT};

// What a system answers for the signals of the real OS, both under `kova_signals.lock`. A system
// without signals: 0, as a stop that no signal ever requests, and nothing to let go of.
//
// From now on each signal `held` lists, bit `n - 1` for the one numbered `n`, is held once more, and
// one that comes requests the stops that list it. 0, or, with none held for this call, the number of
// the first that the OS lets no program hold. `at` names a panic where the OS has no room to start.
KOVA_SYS int kova_real_signals_hold(uint64_t held, const char *at);
// Each is held once less; one held no more does again what it did before the first hold.
KOVA_SYS void kova_real_signals_let_go(uint64_t held);

// How the system numbers signals, one of two ways, which it says itself (`os/sys.h`): BSD's, as macOS has, or
// Linux's, which a system with no numbers of its own gives too, as a simulated world needs them.
//
// `kova_signal_numbers`: the number of each variant of `std::Signal` but `Other`, in the order of its
// declaration: Interrupt, Terminate, Hangup, Quit, Kill, Abort, Alarm, BrokenPipe, User1, User2, Pause,
// Suspend, Continue, WindowChange, SegmentationFault, BusError, Arithmetic, IllegalInstruction.
//
// `kova_signals_ignored`: the signals a system ignores by default, which a simulated process ignores too
// where no stop of it holds them. They go by their numbers, as `std::Signal` has no variant for most.
//             Linux (signal(7))   macOS (signal(3))
// SIGCHLD     17                  20
// SIGCONT     18                  19
// SIGURG      23                  16
// SIGWINCH    28                  28
// SIGIO       ends the process    23
// SIGINFO     none                29
//
// `KOVA_SIGNAL_LAST`: the highest number of a signal that a stop can list.
#if defined(KOVA_SYS_BSD_SIGNALS)
static const uint8_t kova_signal_numbers[] = {2, 15, 1, 3, 9, 6, 14, 13, 30, 31, 17, 18, 19, 28, 11, 10, 8, 4};
static const uint8_t kova_signals_ignored[] = {20, 19, 16, 28, 23, 29};
#define KOVA_SIGNAL_LAST 31
#elif defined(KOVA_SYS_LINUX_SIGNALS)
static const uint8_t kova_signal_numbers[] = {2, 15, 1, 3, 9, 6, 14, 13, 10, 12, 19, 20, 18, 28, 11, 7, 8, 4};
static const uint8_t kova_signals_ignored[] = {17, 18, 23, 28};
#define KOVA_SIGNAL_LAST 64
#else
#error "the system doesn't say how it numbers signals"
#endif
_Static_assert(KOVA_SIGNAL_LAST <= KOVA_SIGNALS, "a stop can list every signal");

// `os::signal_number(variant)`: the number of the variant of `std::Signal` at `variant` in its
// declaration, `Other` excluded.
KOVA_RT uint8_t kova_os_signal_number(uint8_t variant, const char *at) {
    if (variant >= sizeof kova_signal_numbers) kova_panic("no std::Signal variant has that place", at);
    return kova_signal_numbers[variant];
}

// `os::signal_last()`.
KOVA_RT uint8_t kova_os_signal_last(const char *at) {
    (void)at;
    return KOVA_SIGNAL_LAST;
}

// Takes `h`, an entry of the list, out of it, and lets go of what a stop of the real OS holds. Under
// `kova_signals.lock`.
static void kova_signals_unhold(struct kova_held **at) {
    struct kova_held *h = *at;
    *at = h->next;
    if (h->stop->made == 0) kova_real_signals_let_go(h->stop->held);
    free(h);
}

// Signal `b + 1` came, on the real OS or a simulated world, the one numbered `world` (0 for
// the real OS's), to its process `proc` (NULL for the world's own): every stop of it that
// lists the signal lets go of what it holds and is requested, on `w`'s clock. Gives how
// many. Under `kova_signals.lock`, which keeps a stop from being dropped meanwhile.
static int kova_signals_request(int b, uint64_t world, const void *proc, struct kova_world *w) {
    int requested = 0;
    struct kova_held **at = &kova_signals.first;
    while (*at != NULL) {
        struct kova_stop *s = (*at)->stop;
        if (s->made != world || s->proc != proc || (s->held >> b & 1) == 0) {
            at = &(*at)->next;
            continue;
        }
        kova_signals_unhold(at);
        kova_stop_cancel(s, KOVA_CANCELLED, w);
        requested++;
    }
    return requested;
}

// `os::stop_on(world, held)`: a `std::Stop` that the signals `held` lists, bit `n - 1` for
// the one numbered `n`, request: the real OS's for a world that is nowhere, held from now on,
// else those `testing::signal` sends the simulated world, or, made by a child's task, those
// `child.signal` sends the child. One the OS won't let a handler catch, as one the C library
// keeps for itself, panics (`std::Signal`'s `refusal` has refused those no process can hold).
KOVA_RT void *kova_os_stop_on(void *world, uint64_t held, const char *at) {
    struct kova_world *w = world == NULL ? NULL : kova_sim_mine(world, at);
    const struct kova_sim_proc *p = w == NULL ? NULL : kova_sim_proc_now(w);
    struct kova_stop *s = kova_alloc(sizeof *s, at);
    *s = (struct kova_stop){.until = UINT64_MAX, .due = KOVA_CANCELLED, .refs = 1, .made = w == NULL ? 0 : w->id, .held = held, .proc = p == NULL || p == &w->root ? NULL : p};
    if (held == 0) return s;
    struct kova_held *h = kova_alloc(sizeof *h, at);
    kova_word_lock_take(&kova_signals.lock);
    *h = (struct kova_held){.stop = s, .next = kova_signals.first};
    kova_signals.first = h;
    const int refused = w == NULL ? kova_real_signals_hold(held, at) : 0;
    if (refused != 0) {
        // Out of the list again, with nothing of it held.
        kova_signals.first = h->next;
        kova_word_lock_drop(&kova_signals.lock);
        free(h);
        free(s);
        char reason[200];
        snprintf(reason, sizeof reason, "std::Stop.on can't hold std::Signal.Other{ number: %d } (signal %d): the OS lets no program catch it, as the C library keeps it for its own threads", refused, refused);
        kova_panic(reason, at);
    }
    kova_word_lock_drop(&kova_signals.lock);
    return s;
}

// A stop `on` made has happened, or is dropped: it holds no signal any more.
KOVA_SYS void kova_signals_let_go(struct kova_stop *s) {
    if (s == NULL || s->held == 0) return;
    kova_word_lock_take(&kova_signals.lock);
    for (struct kova_held **at = &kova_signals.first; *at != NULL; at = &(*at)->next) {
        if ((*at)->stop != s) continue;
        kova_signals_unhold(at);
        break;
    }
    kova_word_lock_drop(&kova_signals.lock);
}

KOVA_SYS int kova_signals_request_sim(struct kova_world *w, const void *proc, uint8_t number) {
    kova_word_lock_take(&kova_signals.lock);
    const int requested = kova_signals_request(number - 1, w->id, proc, w);
    kova_word_lock_drop(&kova_signals.lock);
    return requested;
}

// What a simulated process does with the signal numbered `number` that no stop of it holds,
// as a system does by default: true where one ignores it (`kova_signals_ignored`); every
// other ends it, the pausing ones too, as a simulated process can't pause. `testing::signal`
// and a simulated child's `signal` read it.
KOVA_SYS bool kova_signal_ignored_by_default(uint8_t number) {
    for (size_t i = 0; i < sizeof kova_signals_ignored; i++) {
        if (kova_signals_ignored[i] == number) return true;
    }
    return false;
}

// `os::sim_signal(world, number)`: `testing::signal`, the signal numbered `number` (1 to 64,
// `testing::signal` has checked) sent to the simulated world, the test's process: every
// `std::Stop.on` of it that lists the signal is requested, a switch point after, as
// `request()` is. With none, one a system ignores by default is nothing; false for any other,
// and `testing::signal` panics: the process would end.
KOVA_RT bool kova_os_sim_signal(void *world, uint8_t number, const char *at) {
    struct kova_world *w = kova_sim_mine(world, at);
    const int requested = kova_signals_request_sim(w, NULL, number);
    if (requested == 0) return kova_signal_ignored_by_default(number);
    if (w->turns != NULL) kova_sim_here(w, at);
    return true;
}

