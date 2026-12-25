#include <stdbool.h>
#include <stdint.h>
// Has the page call into C after 10 ms, waits longer than that, and gives what the call left.
// `nested`: the page's call waits too, which nothing can.
int32_t across_wait(int32_t x, bool nested);
