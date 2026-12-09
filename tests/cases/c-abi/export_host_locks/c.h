// The host's signal that its first thread holds the lock: a byte written to `fd`, then a
// pause, for the second thread to wait in. -1 for no signal.
#include <stdint.h>
#include <time.h>
#include <unistd.h>

static inline void hold_a_while(int32_t fd) {
    if (fd < 0) return;
    char byte = 0;
    if (write(fd, &byte, 1) != 1) return;
    const struct timespec later = {0, 200000000};
    nanosleep(&later, NULL);
}
