#include <stdint.h>
#include <stdlib.h>

extern uint8_t answer(void);

__attribute__((constructor)) static void check_answer(void) {
    if (answer() != 42) abort();
}
