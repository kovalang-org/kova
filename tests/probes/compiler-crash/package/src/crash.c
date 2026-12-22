#include "../c.h"
#include <signal.h>
#include <stddef.h>

bool handled(void) {
    const int signals[] = {SIGILL, SIGFPE, SIGTRAP, SIGABRT};
    for (int i = 0; i < 4; i++) {
        struct sigaction now;
        if (sigaction(signals[i], NULL, &now) != 0 || now.sa_handler != SIG_DFL) return true;
    }
    return false;
}

void bad_access(void) {
    *(volatile int *)16 = 1;
}
