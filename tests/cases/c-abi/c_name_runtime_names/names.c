#include "c.h"

const uint8_t *letter(void) { return (const uint8_t *)"A"; }

// A verbatim foreign symbol must not bind to, or shadow, the runtime's function of its name.
int kova_native_read_string(void) { return 17; }
