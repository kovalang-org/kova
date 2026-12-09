#include <stdint.h>

// The process's resident memory in KiB, as macOS's task_info counts it; -1 elsewhere, where
// the program reads it from Linux's /proc/self/smaps_rollup.
int64_t resident_kb(void);
