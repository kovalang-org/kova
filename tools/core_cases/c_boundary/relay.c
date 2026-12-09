#include "c.h"

static int32_t calls;

int64_t relay(int8_t left, int64_t middle, int16_t right, callback_fn cb) {
    return cb(left, middle, right);
}

void note_callback(void) { ++calls; }
int32_t callback_count(void) { return calls; }
