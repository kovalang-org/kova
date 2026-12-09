#include <signal.h>
#include <stdbool.h>
#include <stddef.h>

// The test has its own process and never delivers a signal.
static struct sigaction ignored_hangup;

static inline bool install_ignored_hangup(void) {
    struct sigaction action = {.sa_handler = SIG_IGN, .sa_flags = SA_NODEFER};
    return sigemptyset(&action.sa_mask) == 0 && sigaddset(&action.sa_mask, SIGUSR1) == 0 &&
           sigaction(SIGHUP, &action, NULL) == 0 && sigaction(SIGHUP, NULL, &ignored_hangup) == 0 &&
           ignored_hangup.sa_handler == SIG_IGN;
}

static inline bool stop_handler_installed(int sig) {
    struct sigaction action;
    const int flags = SA_ONSTACK | SA_RESTART;
    return sigaction(sig, NULL, &action) == 0 && (action.sa_flags & (flags | SA_NODEFER | SA_SIGINFO)) == flags &&
           action.sa_handler != SIG_DFL && action.sa_handler != SIG_IGN &&
           sigismember(&action.sa_mask, SIGINT) == 1 && sigismember(&action.sa_mask, SIGTERM) == 1 &&
           sigismember(&action.sa_mask, SIGHUP) == 1;
}

static inline bool ignored_hangup_restored(void) {
    struct sigaction action;
    const int flags = SA_ONSTACK | SA_RESTART | SA_NODEFER | SA_SIGINFO;
    return sigaction(SIGHUP, NULL, &action) == 0 && (action.sa_flags & flags) == (ignored_hangup.sa_flags & flags) &&
           action.sa_handler == SIG_IGN &&
           sigismember(&action.sa_mask, SIGUSR1) == sigismember(&ignored_hangup.sa_mask, SIGUSR1) &&
           sigismember(&action.sa_mask, SIGTERM) == sigismember(&ignored_hangup.sa_mask, SIGTERM);
}
