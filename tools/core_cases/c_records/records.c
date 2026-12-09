#include "c.h"

void fill(packet *out, const uint32_t *seed, const char *label, uint8_t *buf, size_t count) {
    if (out->tag != 0 || out->data.word != 0 || count != 3) return;
    out->tag = (uint8_t)label[0];
    out->data.word = *seed;
    buf[count - 1] = 29;
}
