// Signal subscriptions: the stops `std::Stop.on` made that haven't
// happened, and what they hold. A signal one lists, bit `n - 1` for the one numbered `n`, is
// held while a stop of the real OS lists it: its handler only writes the signal's number to
// `pipe`, and a thread of its own, `kova_signal_main`,
// reads it and requests every stop that lists it, so no request runs in a handler, which a
// thread whose cancel it interrupted halfway would wait on for ever (`kova_stop_cancelled`).
// That thread blocks every signal from its start, so the handler never runs on the thread that
// waits for what it writes: ThreadSanitizer before LLVM 19 runs a handler that interrupts a
// `read` only once the `read` returns, which would then be never.
// Those stops let go of every signal they list, and a signal no stop holds any more gets
// back what it did before the first `on` held it, so a second ends the process. A stop of a
// simulated world, `made` its `id`, holds nothing of the OS: `testing::signal` requests it
// (`kova_os_sim_signal`).
struct kova_held {
    struct kova_stop *stop;
    struct kova_held *next;
};

// How many signals a stop may list: bit `n - 1` of its `held` for the one numbered `n`.
#define KOVA_SIGNALS 64

// The OS's number of each variant of `std::Signal` but `Other`, in the order of its
// declaration: `std` names a signal, and its number is the OS's, read here.
static const uint8_t kova_signal_numbers[] = {
    SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGKILL, SIGABRT, SIGALRM, SIGPIPE, SIGUSR1, SIGUSR2,
    SIGSTOP, SIGTSTP, SIGCONT, SIGWINCH, SIGSEGV, SIGBUS, SIGFPE, SIGILL,
};

// The signals the OS ignores by default (`KOVA_SYS_SIGNALS_IGNORED`).
static const uint8_t kova_signals_ignored[] = {KOVA_SYS_SIGNALS_IGNORED};

// `os::signal_number(variant)`: the OS's number of the variant of `std::Signal` at `variant`
// in its declaration, `Other` excluded.
KOVA_RT uint8_t kova_os_signal_number(uint8_t variant, const char *at) {
    if (variant >= sizeof kova_signal_numbers) kova_panic("no std::Signal variant has that place", at);
    return kova_signal_numbers[variant];
}

// `os::signal_last()`: the highest number of a signal of the OS that a stop can list.
KOVA_RT uint8_t kova_os_signal_last(const char *at) {
    (void)at;
    return NSIG - 1 < KOVA_SIGNALS ? NSIG - 1 : KOVA_SIGNALS;
}

KOVA_STATE struct {
    struct kova_word_lock lock;
    struct kova_held *first;
    // How many stops of the real OS hold each signal, by number less 1, and what it did
    // before the first (excluding the terminal fallback).
    int count[KOVA_SIGNALS];
    struct sigaction before[KOVA_SIGNALS];
    // The handler writes to `pipe[1]`, and the thread reads `pipe[0]`; both made with the
    // first stop of the real OS.
    int pipe[2];
    bool started;
} kova_signals = {.lock = KOVA_WORD_LOCK_INIT, .pipe = {-1, -1}};

#ifndef KOVA_LIBRARY
// Stop.on and tty changes serialize under kova_signals.lock. An unheld signal
// claims death with a single atomic state: if a transition is already in flight,
// its owner finishes the syscall, restores the tty, and delivers the signal.
// The handler never waits, including when it interrupted the transition itself.
static const int kova_tty_fatal_signals[] = {SIGHUP, SIGINT, SIGQUIT, SIGTERM};
static void kova_tty_claim_fatal(int sig);
static bool kova_tty_active(void);
static void kova_tty_fatal_restore(void);
enum { KOVA_TTY_IDLE = 0, KOVA_TTY_TRANSITION = -1 };
KOVA_STATE struct {
    int phase; // Idle, transition, or the first fatal signal (never cleared).
    // One identity even when the development runtime is split across two C units.
    void (*handler)(int);
} kova_tty_signal = {.handler = kova_tty_claim_fatal};
_Static_assert(__atomic_always_lock_free(sizeof(int), 0), "terminal signal state must be lock-free");

__attribute__((noreturn)) static void kova_tty_die_by_signal(int sig) {
    kova_tty_fatal_restore();
    // Restore before putting SIG_DFL back. SA_RESETHAND could kill before restore.
    struct sigaction fatal = {.sa_handler = SIG_DFL};
    sigemptyset(&fatal.sa_mask);
    if (sigaction(sig, &fatal, NULL) == 0) {
        sigset_t only;
        sigemptyset(&only);
        sigaddset(&only, sig);
        pthread_sigmask(SIG_UNBLOCK, &only, NULL);
        raise(sig);
    }
    _Exit(128 + sig); // If the OS refused to deliver the default.
}

static void kova_tty_signal_enter(void) {
    int idle = KOVA_TTY_IDLE;
    if (!__atomic_compare_exchange_n(&kova_tty_signal.phase, &idle, KOVA_TTY_TRANSITION,
                                     false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        // A handler on another thread owns termination. Do not touch the tty.
        for (;;) pause();
    }
}

static void kova_tty_signal_leave(void) {
    int transition = KOVA_TTY_TRANSITION;
    if (!__atomic_compare_exchange_n(&kova_tty_signal.phase, &transition, KOVA_TTY_IDLE,
                                     false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        kova_tty_die_by_signal(transition);
    }
}

static void kova_tty_claim_fatal(int sig) {
    int phase = __atomic_load_n(&kova_tty_signal.phase, __ATOMIC_ACQUIRE);
    while (phase <= KOVA_TTY_IDLE) {
        if (!__atomic_compare_exchange_n(&kova_tty_signal.phase, &phase, sig,
                                         false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) continue;
        if (phase == KOVA_TTY_IDLE) kova_tty_die_by_signal(sig);
        return;
    }
}

// A deliberate exit (stdout EPIPE) claims the same transition as a fatal
// signal, without installing a handler. If another thread owns the
// transition or termination, let it restore the tty and end the process.
__attribute__((noreturn)) static void kova_exit_by_signal(int sig) {
    kova_tty_claim_fatal(sig);
    for (;;) pause();
}

static bool kova_tty_signal_watches(int sig) {
    for (size_t i = 0; i < sizeof kova_tty_fatal_signals / sizeof *kova_tty_fatal_signals; i++) {
        if (kova_tty_fatal_signals[i] == sig) return true;
    }
    return false;
}

// Caller owns the transition and signal lock. The selected fallback is a single
// sigaction, with no temporary return to an unguarded default.
static void kova_signal_unheld_action(int sig, const struct sigaction *before, bool restore_tty) {
    if (restore_tty && before->sa_handler == SIG_DFL) {
        struct sigaction caught = {.sa_handler = kova_tty_signal.handler, .sa_flags = SA_RESTART | SA_ONSTACK};
        sigfillset(&caught.sa_mask);
        sigaction(sig, &caught, NULL);
    } else sigaction(sig, before, NULL);
}

static void kova_tty_signal_update(bool active) {
    for (size_t i = 0; i < sizeof kova_tty_fatal_signals / sizeof *kova_tty_fatal_signals; i++) {
        const int sig = kova_tty_fatal_signals[i];
        if (kova_signals.count[sig - 1] != 0) continue;
        struct sigaction current;
        if (sigaction(sig, NULL, &current) != 0) continue;
        if (active && current.sa_handler == SIG_DFL) {
            kova_signals.before[sig - 1] = current;
            kova_signal_unheld_action(sig, &current, true);
        } else if (!active && current.sa_handler == kova_tty_signal.handler) {
            kova_signal_unheld_action(sig, &kova_signals.before[sig - 1], false);
        }
    }
}
#endif

// Take or release the OS disposition on behalf of the first or last real stop.
// Preserve the underlying action when a stop replaces the terminal fallback.
static int kova_signal_hold(int sig, const struct sigaction *caught) {
#ifndef KOVA_LIBRARY
    const bool watched = kova_tty_signal_watches(sig);
    if (watched) kova_tty_signal_enter();
#endif
    struct sigaction old;
    const int result = sigaction(sig, caught, &old);
#ifndef KOVA_LIBRARY
    if (result == 0 && old.sa_handler != kova_tty_signal.handler)
#else
    if (result == 0)
#endif
        kova_signals.before[sig - 1] = old;
#ifndef KOVA_LIBRARY
    if (watched) kova_tty_signal_leave();
#endif
    return result;
}

static void kova_signal_unhold(int sig) {
    const struct sigaction *before = &kova_signals.before[sig - 1];
#ifndef KOVA_LIBRARY
    if (kova_tty_signal_watches(sig)) {
        kova_tty_signal_enter();
        kova_signal_unheld_action(sig, before, kova_tty_active());
        kova_tty_signal_leave();
        return;
    }
#endif
    sigaction(sig, before, NULL);
}

// The handler of a held signal: its number, to the thread. A write to a pipe is safe in a
// handler; a full pipe drops it, a signal already on its way.
static void kova_signal_caught(int sig) {
    const int saved = errno;
    const uint8_t number = (uint8_t)sig;
    if (write(kova_signals.pipe[1], &number, 1) < 0) {
    }
    errno = saved;
}

// Takes `h`, an entry of a stop of the real OS, out of the list: each signal it lists that
// no stop holds any more gets back what it did. Under `kova_signals.lock`.
static void kova_signals_unhold(struct kova_held **at) {
    struct kova_held *h = *at;
    *at = h->next;
    if (h->stop->made == 0) {
        for (int b = 0; b < KOVA_SIGNALS; b++) {
            if ((h->stop->held >> b & 1) == 0) continue;
            if (--kova_signals.count[b] == 0) kova_signal_unhold(b + 1);
        }
    }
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

// The thread that requests the stops a signal of the real OS requests. One that no stop
// holds any more, a second that came before the first let go, does what it did before.
static void *kova_signal_main(void *unused) {
    (void)unused;
    kova_sys_thread_name("kova-signals");
    for (;;) {
        uint8_t number;
        const ssize_t n = read(kova_signals.pipe[0], &number, 1);
        if (n < 0 && errno == EINTR) continue;
        if (n != 1 || number == 0 || number > KOVA_SIGNALS) return NULL;
        kova_word_lock_take(&kova_signals.lock);
        const bool held = kova_signals.count[number - 1] > 0;
        if (held) kova_signals_request(number - 1, 0, NULL, NULL);
        kova_word_lock_drop(&kova_signals.lock);
        if (!held) kill(getpid(), number);
    }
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
    if (w == NULL && !kova_signals.started) {
        if (pipe(kova_signals.pipe) != 0) kova_panic("the system can't make the pipe signals arrive through", at);
        for (int k = 0; k < 2; k++) fcntl(kova_signals.pipe[k], F_SETFD, FD_CLOEXEC);
        fcntl(kova_signals.pipe[1], F_SETFL, O_NONBLOCK);
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        // It starts with this thread's mask: every signal, which it keeps blocked (glibc keeps
        // its own two deliverable). A fault on it, a bug of the runtime's, still ends the
        // process, by the fault's default action: Linux unblocks a fault it can't deliver.
        sigset_t all, mine;
        sigfillset(&all);
        pthread_sigmask(SIG_SETMASK, &all, &mine);
        pthread_t id;
        const int e = kova_program_thread_create(&id, &attr, kova_signal_main, NULL);
        pthread_sigmask(SIG_SETMASK, &mine, NULL);
        pthread_attr_destroy(&attr);
        if (e != 0) kova_panic("the system can't start the thread signals arrive on", at);
        kova_signals.started = true;
    }
    *h = (struct kova_held){.stop = s, .next = kova_signals.first};
    kova_signals.first = h;
    if (w == NULL) {
        // Use the receiving thread's alternate stack if it has one.
        struct sigaction caught = {.sa_handler = kova_signal_caught, .sa_flags = SA_RESTART | SA_ONSTACK};
        sigfillset(&caught.sa_mask);
        for (int b = 0; b < KOVA_SIGNALS; b++) {
            if ((held >> b & 1) == 0 || kova_signals.count[b]++ > 0) continue;
            if (kova_signal_hold(b + 1, &caught) == 0) continue;
            // Lets go of what this stop holds so far, then panics.
            kova_signals.count[b]--;
            s->held = held & ((UINT64_C(1) << b) - 1);
            kova_signals_unhold(&kova_signals.first);
            kova_word_lock_drop(&kova_signals.lock);
            free(s);
            char reason[200];
            snprintf(reason, sizeof reason, "std::Stop.on can't hold std::Signal.Other{ number: %d } (signal %d): the OS lets no program catch it, as the C library keeps it for its own threads", b + 1, b + 1);
            kova_panic(reason, at);
        }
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
// as the target's OS does by default: true where it ignores it (`kova_signals_ignored`); every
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
// `request()` is. With none, one the OS ignores by default is nothing; false for any other,
// and `testing::signal` panics: the process would end.
KOVA_RT bool kova_os_sim_signal(void *world, uint8_t number, const char *at) {
    struct kova_world *w = kova_sim_mine(world, at);
    const int requested = kova_signals_request_sim(w, NULL, number);
    if (requested == 0) return kova_signal_ignored_by_default(number);
    if (w->turns != NULL) kova_sim_here(w, at);
    return true;
}

