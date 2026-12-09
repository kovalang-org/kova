#include <stdint.h>

struct reading {
    uint8_t kind;
    double scale;
    uint32_t value;
};

void stamp_reading(struct reading *r);
uint32_t exact_reading(const struct reading *r);
void note_clone(void);
uint32_t clone_calls(void);
