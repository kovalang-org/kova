// Run outside the test process: we need a fresh process group, the private
// claim operation (to order both sides of a race), and real signal state.
#include "host.c"

static void claim(_Atomic uint64_t *slot, int sig, enum kova_host_delivery how) {
    int32_t target = kova_host_claim(slot, sig, how);
    if (!target) puts("none");
    else if (target == getpid()) puts("child");
    else if (target == -getpid()) puts("group");
    else puts("wrong pid");
}

static void deliveries(int sig, bool group, bool replay_first) {
    _Atomic uint64_t slot = 0;
    claim(&slot, sig, KOVA_HOST_FIRST_DELIVERY);
    int32_t pid = getpid();
    atomic_store(&slot, (uint32_t)(group ? -pid : pid));
    claim(&slot, sig, replay_first ? KOVA_HOST_REPLAY : KOVA_HOST_FIRST_DELIVERY);
    claim(&slot, sig, replay_first ? KOVA_HOST_FIRST_DELIVERY : KOVA_HOST_REPLAY);
    claim(&slot, sig, KOVA_HOST_LATER);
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
    if (!strcmp(argv[1], "direct")) {
        int signals[] = {SIGTERM, SIGHUP};
        for (int i = 0; i < 2; i++) {
            for (int group = 0; group < 2; group++) {
                deliveries(signals[i], group, false);
                deliveries(signals[i], group, true);
            }
        }
        return 0;
    }
    bool separate = !strcmp(argv[1], "separate");
    if (getpgrp() == getpid()) return 2;
    deliveries(SIGINT, separate, false);
    deliveries(SIGQUIT, separate, false);
    if (separate) {
        if (setsid() < 0) return 3;
        deliveries(SIGINT, true, false);
        deliveries(SIGQUIT, true, false);
    }
    return 0;
}
