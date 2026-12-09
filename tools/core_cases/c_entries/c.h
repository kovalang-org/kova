#include <stddef.h>
#include <stdint.h>

// C calls each back through a pointer of its own type.
typedef uint64_t (*text_fn)(const uint8_t *text, size_t text_len, int8_t bias);
typedef double (*mix_fn)(double a, float b, int8_t c);
uint64_t relay_text(text_fn f, const char *text);
double relay_mix(mix_fn f);
