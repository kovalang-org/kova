#include <stdint.h>

// The sum of the linker set's entries: `vendor/hooks.c`.
int32_t hooks_set_sum(void);
// What `vendor/hooks.c`'s constructor set, 42 once it has run.
int32_t hooks_started(void);
