// Run outside the test process: we need the private claim operation (to order both sides of a
// race) and real signal state.
#include "host.c"

static void claim(_Atomic uint64_t *slot, int sig, bool first) {
    int32_t target = kova_host_claim(slot, sig, first);
    if (!target) puts("none");
    else if (target == getpid()) puts("child");
    else puts("wrong pid");
}

// An empty slot, both sides of the race for the first signal, then a later one.
static void deliveries(int sig) {
    _Atomic uint64_t slot = 0;
    claim(&slot, sig, true);
    atomic_store(&slot, (uint32_t)getpid());
    claim(&slot, sig, true);
    claim(&slot, sig, true);
    claim(&slot, sig, false);
}

static volatile sig_atomic_t calls;
static void count(int sig) { calls++; }

static int forget(void) {
    struct sigaction outer = {.sa_handler = count};
    sigemptyset(&outer.sa_mask);
    sigset_t mask, pending;
    sigemptyset(&mask);
    sigaddset(&mask, SIGINT);
    if (sigaction(SIGINT, &outer, NULL) || sigprocmask(SIG_BLOCK, &mask, NULL)) return 1;
    kova_host_scope_begin();
    kova_host_scope_begin();
    if (kova_host_scope_end()) return 5;
    if (raise(SIGINT) || sigpending(&pending) || !sigismember(&pending, SIGINT)) return 2;
    kova_host_forget();
    kova_host_on_signal(SIGINT); // A handler that started before forget and finishes after.
    printf("interrupted=%d\n", kova_host_interrupted());
    int sig = kova_host_scope_end();
    if (sig) kova_host_raise(sig);
    if (sigprocmask(SIG_UNBLOCK, &mask, NULL)) return 3;
    printf("end=%d calls=%d state=%u\n", sig, (int)calls, atomic_load(&kova_host_signalled));
    if (raise(SIGINT)) return 4;
    printf("restored=%d\n", (int)calls);
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    if (!strcmp(argv[1], "forget")) return forget();
    bool direct = !strcmp(argv[1], "direct");
    deliveries(direct ? SIGTERM : SIGINT);
    deliveries(direct ? SIGHUP : SIGQUIT);
    return 0;
}
