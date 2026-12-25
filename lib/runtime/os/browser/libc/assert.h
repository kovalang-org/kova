// Of the C library that a program without one gets (`os/browser/libc.h`).
#include <stdlib.h>

#undef assert
#ifdef NDEBUG
#define assert(ok) ((void)0)
#else
#define assert(ok) ((ok) ? (void)0 : exit(1))
#endif
