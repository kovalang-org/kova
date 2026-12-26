// ---- the signal scope ----

// The signals that end a process by default, caught while a scope is open. The terminal sends
// SIGINT and SIGQUIT to the whole process group, so the children, all in that group, have them
// already: only TERM and HUP are forwarded.
static const int kova_host_caught[4] = {SIGINT, SIGQUIT, SIGTERM, SIGHUP};
static struct sigaction kova_host_caught_old[4];
static bool kova_host_caught_held[4];
// Scopes open: one within another leaves the signals to the outermost.
static int kova_host_scopes;
// The first caught signal; 0 for none; UINT32_MAX once forgotten.
static _Atomic uint32_t kova_host_signalled;
#define KOVA_HOST_FORGOTTEN UINT32_MAX

// A slot: the pid in the low half, bit 32 once the first signal was forwarded to it; 0 for an
// empty slot.
#define KOVA_HOST_SLOTS 256
static _Atomic uint64_t kova_host_running[KOVA_HOST_SLOTS];
#define KOVA_HOST_FIRST ((uint64_t)1 << 32)

static bool kova_host_forwarded(int sig) {
    return sig == SIGTERM || sig == SIGHUP;
}

// The child of `slot` that `sig` goes to; 0 for none. Either the handler or registration
// forwards the `first` signal, not both.
static int32_t kova_host_claim(_Atomic uint64_t *slot, int sig, bool first) {
    uint64_t state = atomic_load(slot);
    if (state == 0 || !kova_host_forwarded(sig)) return 0;
    if (first && ((state & KOVA_HOST_FIRST) || !atomic_compare_exchange_strong(slot, &state, state | KOVA_HOST_FIRST)))
        return 0;
    return (int32_t)(uint32_t)state;
}

static void kova_host_on_signal(int sig) {
    const int saved = errno;
    uint32_t none = 0;
    const bool first = atomic_compare_exchange_strong(&kova_host_signalled, &none, (uint32_t)sig);
    for (size_t i = 0; i < KOVA_HOST_SLOTS; i++) {
        const int32_t pid = kova_host_claim(&kova_host_running[i], sig, first);
        if (pid != 0) kill(pid, sig);
    }
    errno = saved;
}

void kova_host_scope_begin(void) {
    if (kova_host_scopes++ != 0) return;
    struct sigaction catch_it;
    memset(&catch_it, 0, sizeof catch_it);
    catch_it.sa_handler = kova_host_on_signal;
    catch_it.sa_flags = SA_RESTART;
    sigemptyset(&catch_it.sa_mask);
    for (int i = 0; i < 4; i++) {
        struct sigaction before;
        kova_host_caught_held[i] = false;
        if (sigaction(kova_host_caught[i], NULL, &before) != 0 || before.sa_handler == SIG_IGN) continue;
        kova_host_caught_old[i] = before;
        kova_host_caught_held[i] = true;
        sigaction(kova_host_caught[i], &catch_it, NULL);
    }
}

int32_t kova_host_scope_end(void) {
    if (--kova_host_scopes != 0) return 0;
    for (int i = 0; i < 4; i++)
        if (kova_host_caught_held[i]) sigaction(kova_host_caught[i], &kova_host_caught_old[i], NULL);
    const uint32_t sig = atomic_exchange(&kova_host_signalled, 0);
    return sig == KOVA_HOST_FORGOTTEN ? 0 : (int32_t)sig;
}

bool kova_host_interrupted(void) {
    const uint32_t sig = atomic_load(&kova_host_signalled);
    return sig != 0 && sig != KOVA_HOST_FORGOTTEN;
}

int32_t kova_host_track(int32_t pid) {
    int32_t slot = -1;
    for (int32_t i = 0; i < KOVA_HOST_SLOTS && slot < 0; i++) {
        uint64_t empty = 0;
        if (atomic_compare_exchange_strong(&kova_host_running[i], &empty, (uint64_t)(uint32_t)pid)) slot = i;
    }
    // Forwards the first caught signal to the child if the handler hasn't.
    const uint32_t sig = atomic_load(&kova_host_signalled);
    if (sig != 0 && sig != KOVA_HOST_FORGOTTEN) {
        const int32_t to = slot >= 0 ? kova_host_claim(&kova_host_running[slot], (int)sig, true)
                                     : kova_host_forwarded((int)sig) ? pid : 0;
        if (to != 0) kill(to, (int)sig);
    }
    return slot;
}

int32_t kova_host_wait_tracked(int32_t pid, int32_t slot, bool program, int32_t *status) {
    (void)program;
    kova_host_wait_exited(pid);
    if (slot >= 0) atomic_store(&kova_host_running[slot], 0);
    return kova_host_wait(pid, status);
}

void kova_host_forget(void) {
    struct sigaction ignore;
    memset(&ignore, 0, sizeof ignore);
    ignore.sa_handler = SIG_IGN;
    sigemptyset(&ignore.sa_mask);
    for (int i = 0; i < 4; i++) {
        struct sigaction now;
        if (sigaction(kova_host_caught[i], NULL, &now) == 0 && now.sa_handler == kova_host_on_signal)
            sigaction(kova_host_caught[i], &ignore, NULL);
    }
    atomic_store(&kova_host_signalled, KOVA_HOST_FORGOTTEN);
}

void kova_host_raise(int32_t sig) {
    raise(sig);
}
