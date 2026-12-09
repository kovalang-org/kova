#include <stdint.h>

// Counts the handles' cleanups, for the host to read through `handle_drops`.
void note_drop(void);
uint32_t drop_count(void);
