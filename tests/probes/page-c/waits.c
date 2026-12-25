#include "c.h"
#include <emscripten.h>
#include <time.h>

static struct {
    int32_t x;
    bool nested;
} given;

static void called(void *unused) {
    (void)unused;
    if (given.nested) emscripten_sleep(1);
    given.x *= 2;
}

int32_t across_wait(int32_t x, bool nested) {
    given.x = x;
    given.nested = nested;
    emscripten_async_call(called, 0, 10);
    emscripten_sleep(30);
    nanosleep(&(struct timespec){.tv_nsec = 20000000}, 0);
    return given.x;
}
