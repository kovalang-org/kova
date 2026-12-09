#include <string.h>

#include "c.h"

uint64_t relay_text(text_fn f, const char *text) { return f((const uint8_t *)text, strlen(text), -2); }

double relay_mix(mix_fn f) { return f(1.5, 0.25f, -3); }
