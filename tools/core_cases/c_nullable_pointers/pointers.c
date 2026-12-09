#include "c.h"

static const uint8_t data = 42;
static const uint8_t *const table[2] = { &data, 0 };

void fill_holder(holder *out) { out->pointer = &data; out->guard = 0; }
void open_handle(const uint8_t **out) { *out = &data; }
const uint8_t *const *names(void) { return table; }
