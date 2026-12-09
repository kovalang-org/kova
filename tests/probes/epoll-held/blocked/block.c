#include "c.h"
#include <errno.h>
#include <stdlib.h>
#include <unistd.h>

void wait_for_byte(void) {
    char byte;
    ssize_t n;
    do n = read(STDIN_FILENO, &byte, 1); while (n < 0 && errno == EINTR);
    if (n != 1 || byte != 'X') abort();
}
