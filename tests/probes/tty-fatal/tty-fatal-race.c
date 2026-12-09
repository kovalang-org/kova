// Signal an unmasked thread and wait for its handler before the transition can
// proceed. A handler that waits for the transition deadlocks this probe.
#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static bool injected;

static bool inject_at(const char *point) {
    const char *want = getenv("KOVA_TTY_PROBE_SIGNAL_AT");
    if (want == NULL || strcmp(want, point) != 0) return false;
    if (__atomic_exchange_n(&injected, true, __ATOMIC_RELAXED)) return false;
    static const char marker[] = "injecting SIGTERM\n";
    assert(write(STDERR_FILENO, marker, sizeof marker - 1) == sizeof marker - 1);
    return true;
}

static void *signal_self(void *unused) {
    (void)unused;
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGTERM);
    assert(pthread_sigmask(SIG_UNBLOCK, &mask, NULL) == 0);
    assert(raise(SIGTERM) == 0);
    return NULL;
}

static void interrupt_transition(void) {
    pthread_t thread;
    assert(pthread_create(&thread, NULL, signal_self, NULL) == 0);
    assert(pthread_join(thread, NULL) == 0);
}

int tcsetattr(int fd, int action, const struct termios *mode) {
    int (*next)(int, int, const struct termios *) = dlsym(RTLD_NEXT, "tcsetattr");
    assert(next != NULL);
    // Deliver on the transition thread, before the actual ioctl. It must still
    // restore after the ioctl even though the interrupted thread resumed.
    if (inject_at("before-set")) assert(raise(SIGTERM) == 0);
    int rc = next(fd, action, mode);
    if (rc == 0 && inject_at("after-set")) interrupt_transition();
    return rc;
}

int sigaction(int sig, const struct sigaction *action, struct sigaction *previous) {
    int (*next)(int, const struct sigaction *, struct sigaction *) = dlsym(RTLD_NEXT, "sigaction");
    assert(next != NULL);
    if (sig != SIGTERM || action == NULL) return next(sig, action, previous);
    if (action->sa_handler == SIG_DFL) {
        struct sigaction current;
        assert(next(sig, NULL, &current) == 0);
        if (current.sa_handler != SIG_DFL && current.sa_handler != SIG_IGN &&
            inject_at("disarm")) interrupt_transition();
    }
    int rc = next(sig, action, previous);
    if (rc == 0 && action->sa_handler != SIG_DFL && action->sa_handler != SIG_IGN &&
        inject_at("arm")) {
        assert(action->sa_flags & SA_RESTART);
        interrupt_transition();
    }
    return rc;
}
