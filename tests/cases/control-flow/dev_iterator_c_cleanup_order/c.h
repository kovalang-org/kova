#include <stdio.h>
static inline void report_drop(int id) { fprintf(stderr, "cleanup %d\n", id); }
