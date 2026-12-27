// ---- the signal scope ----

// The signals that end a process by default, caught while a scope is open. The terminal sends
// SIGINT and SIGQUIT to the whole process group, so children in that group have them
// already: only TERM and HUP are forwarded.
static const int kovac_host_caught[4] = {SIGINT, SIGQUIT, SIGTERM, SIGHUP};
static struct sigaction kovac_host_caught_old[4];
static bool kovac_host_caught_held[4];
// Scopes open: one within another leaves the signals to the outermost.
static int kovac_host_scopes;
// The first caught signal; 0 for none; UINT32_MAX once forgotten.
static _Atomic uint32_t kovac_host_signalled;
#define KOVA_HOST_FORGOTTEN UINT32_MAX

// A slot: the pid in the low half, bit 32 once the first signal was forwarded to it; 0 for an
// empty slot.
#define KOVA_HOST_SLOTS 256
static _Atomic uint64_t kovac_host_running[KOVA_HOST_SLOTS];
#define KOVA_HOST_FIRST ((uint64_t)1 << 32)

static bool kovac_host_forwarded(int sig) {
    return sig == SIGTERM || sig == SIGHUP;
}

// The child of `slot` that `sig` goes to; 0 for none. Either the handler or registration
// forwards the `first` signal, not both.
static int32_t kovac_host_claim(_Atomic uint64_t *slot, int sig, bool first) {
    uint64_t state = atomic_load(slot);
    if (state == 0 || !kovac_host_forwarded(sig)) return 0;
    if (first && ((state & KOVA_HOST_FIRST) || !atomic_compare_exchange_strong(slot, &state, state | KOVA_HOST_FIRST)))
        return 0;
    return (int32_t)(uint32_t)state;
}

static void kovac_host_on_signal(int sig) {
    const int saved = errno;
    uint32_t none = 0;
    const bool first = atomic_compare_exchange_strong(&kovac_host_signalled, &none, (uint32_t)sig);
    for (size_t i = 0; i < KOVA_HOST_SLOTS; i++) {
        const int32_t pid = kovac_host_claim(&kovac_host_running[i], sig, first);
        if (pid != 0) kill(pid, sig);
    }
    errno = saved;
}

void kovac_host_scope_begin(void) {
    if (kovac_host_scopes++ != 0) return;
    struct sigaction catch_it;
    memset(&catch_it, 0, sizeof catch_it);
    catch_it.sa_handler = kovac_host_on_signal;
    catch_it.sa_flags = SA_RESTART;
    sigemptyset(&catch_it.sa_mask);
    for (int i = 0; i < 4; i++) {
        struct sigaction before;
        kovac_host_caught_held[i] = false;
        if (sigaction(kovac_host_caught[i], NULL, &before) != 0 || before.sa_handler == SIG_IGN) continue;
        kovac_host_caught_old[i] = before;
        kovac_host_caught_held[i] = true;
        sigaction(kovac_host_caught[i], &catch_it, NULL);
    }
}

int32_t kovac_host_scope_end(void) {
    if (--kovac_host_scopes != 0) return 0;
    for (int i = 0; i < 4; i++)
        if (kovac_host_caught_held[i]) sigaction(kovac_host_caught[i], &kovac_host_caught_old[i], NULL);
    const uint32_t sig = atomic_exchange(&kovac_host_signalled, 0);
    return sig == KOVA_HOST_FORGOTTEN ? 0 : (int32_t)sig;
}

bool kovac_host_interrupted(void) {
    const uint32_t sig = atomic_load(&kovac_host_signalled);
    return sig != 0 && sig != KOVA_HOST_FORGOTTEN;
}

// A private group didn't receive the terminal signal. Give the driver time
// to remove its temporary files before forcing the whole group down.
void kovac_host_end_compiler(int32_t pid, bool interrupted) {
    if (interrupted) {
        const uint32_t sig = atomic_load(&kovac_host_signalled);
        kill(-pid, sig && sig != KOVA_HOST_FORGOTTEN ? (int)sig : SIGTERM);
        poll(NULL, 0, 200);
    }
    kill(-pid, SIGKILL);
}

int32_t kovac_host_track(int32_t pid) {
    int32_t slot = -1;
    for (int32_t i = 0; i < KOVA_HOST_SLOTS && slot < 0; i++) {
        uint64_t empty = 0;
        if (atomic_compare_exchange_strong(&kovac_host_running[i], &empty, (uint64_t)(uint32_t)pid)) slot = i;
    }
    // Forwards the first caught signal to the child if the handler hasn't.
    const uint32_t sig = atomic_load(&kovac_host_signalled);
    if (sig != 0 && sig != KOVA_HOST_FORGOTTEN) {
        const int32_t to = slot >= 0 ? kovac_host_claim(&kovac_host_running[slot], (int)sig, true)
                                     : kovac_host_forwarded((int)sig) ? pid : 0;
        if (to != 0) kill(to, (int)sig);
    }
    return slot;
}

int32_t kovac_host_wait_tracked(int32_t pid, int32_t slot, bool program, int32_t *status) {
    (void)program;
    kovac_host_wait_exited(pid);
    if (slot >= 0) atomic_store(&kovac_host_running[slot], 0);
    return kovac_host_wait(pid, status);
}

void kovac_host_forget(void) {
    struct sigaction ignore;
    memset(&ignore, 0, sizeof ignore);
    ignore.sa_handler = SIG_IGN;
    sigemptyset(&ignore.sa_mask);
    for (int i = 0; i < 4; i++) {
        struct sigaction now;
        if (sigaction(kovac_host_caught[i], NULL, &now) == 0 && now.sa_handler == kovac_host_on_signal)
            sigaction(kovac_host_caught[i], &ignore, NULL);
    }
    atomic_store(&kovac_host_signalled, KOVA_HOST_FORGOTTEN);
}

void kovac_host_raise(int32_t sig) {
    raise(sig);
}
