#include <stddef.h>

// Calls `export_io_put` from this thread, then from 4 threads at once: 0, or 1 when one failed.
int run_hosts(const char *dir, size_t dir_len);
