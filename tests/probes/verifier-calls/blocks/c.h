#include <stddef.h>

// Counts C calls made off the thread that called `mark_main`.
void mark_main(void);
size_t bump(void);
int hopped(void);
