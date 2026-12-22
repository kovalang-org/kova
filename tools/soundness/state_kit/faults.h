#include <stdlib.h>
static inline unsigned long long fault_address(const void *p) { return (unsigned long long)p; }
static inline void *fault_place(unsigned long long at) { return (void *)at; }
