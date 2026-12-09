#include <stddef.h>
#include <stdint.h>

// Renders each operand after `spec` by its letter: i int, u unsigned, l int64_t,
// d double, s string, n string or null, w int written through (42 plus the
// operand's position). Returns the length written, or a negative number.
int render(char *out, size_t size, const char *spec, ...);

// A fixed `float` parameter and result, beside the promoted `float` above.
float halve(float x, int8_t bias);
