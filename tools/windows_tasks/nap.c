#include "c.h"

#ifdef _WIN32
#include <windows.h>
static void rest(int32_t milliseconds) { Sleep((DWORD)milliseconds); }
#else
#include <time.h>
static void rest(int32_t milliseconds) { nanosleep(&(struct timespec){0, milliseconds * 1000000L}, NULL); }
#endif

int32_t nap(int32_t milliseconds, int32_t n) {
    rest(milliseconds);
    return n;
}
