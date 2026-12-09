// A host checks the dispositions *while* the library's terminal mode is changed.
// The same fixture without KOVA_LIBRARY checks a program's fallback and teardown.
#include <assert.h>
#include <signal.h>
#include <stdbool.h>

#ifdef PROBE_HOST
extern void tty_probe(void (*check)(void));

static bool programs_install;
static void interrupt(int sig) { (void)sig; }

static void check(void) {
    struct sigaction action;
    assert(sigaction(SIGINT, NULL, &action) == 0 && action.sa_handler == interrupt);
    assert(!(action.sa_flags & SA_RESTART) && sigismember(&action.sa_mask, SIGUSR1));
    assert(sigaction(SIGHUP, NULL, &action) == 0 && action.sa_handler == SIG_IGN);
    assert(sigaction(SIGTERM, NULL, &action) == 0);
    assert((action.sa_handler != SIG_DFL) == programs_install && action.sa_handler != SIG_IGN);
    assert(sigaction(SIGQUIT, NULL, &action) == 0);
    assert((action.sa_handler != SIG_DFL) == programs_install && action.sa_handler != SIG_IGN);
}

int main(int argc, char **argv) {
    (void)argv;
    struct sigaction action = {.sa_handler = interrupt};
    sigemptyset(&action.sa_mask);
    sigaddset(&action.sa_mask, SIGUSR1);
    assert(sigaction(SIGINT, &action, NULL) == 0);
    assert(signal(SIGHUP, SIG_IGN) != SIG_ERR);
    check();
    programs_install = argc > 1;
    tty_probe(check);
    programs_install = false;
    check();
}
#else
#include "../static-runtime/layout.h"

static pthread_barrier_t barrier;

static void sync_overlap(void) {
    int rc = pthread_barrier_wait(&barrier);
    assert(rc == 0 || rc == PTHREAD_BARRIER_SERIAL_THREAD);
}

static void *older_raw(void *unused) {
    (void)unused;
    int32_t fd, copy;
    void *mode;
    assert(kova_os_tty_open(NULL, &fd, SITE) == 0);
    assert(kova_os_tty_raw(NULL, &fd, &copy, &mode, SITE) == 0);
    sync_overlap(); // Parent can now open its separate descriptor and enter raw.
    sync_overlap(); // Leave before the newer hold ends (not stack order).
    kova_os_tty_put_back(NULL, copy, mode, SITE);
    kova_os_tty_close(NULL, fd, SITE);
    return NULL;
}

void tty_probe(void (*check)(void)) {
    pthread_t thread;
    assert(pthread_barrier_init(&barrier, NULL, 2) == 0);
    assert(pthread_create(&thread, NULL, older_raw, NULL) == 0);
    sync_overlap();
    int32_t fd, copy;
    void *mode;
    assert(kova_os_tty_open(NULL, &fd, SITE) == 0);
    assert(kova_os_tty_raw(NULL, &fd, &copy, &mode, SITE) == 0);
    sync_overlap();
    assert(pthread_join(thread, NULL) == 0);
    assert(pthread_barrier_destroy(&barrier) == 0);
    struct termios attrs;
    assert(tcgetattr(fd, &attrs) == 0 && !(attrs.c_lflag & (ICANON | ECHO)));
    check();
    kova_os_tty_put_back(NULL, copy, mode, SITE);
    kova_os_tty_close(NULL, fd, SITE);
}
#endif
