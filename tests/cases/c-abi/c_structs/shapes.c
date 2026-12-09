#include <string.h>
#include "c.h"

struct point point_add(struct point a, struct point b) {
    struct point r = {a.x + b.x, a.y + b.y};
    return r;
}

double size2_area(size2 s) { return s.w * s.h; }

size2 size2_scaled(size2 s, double k) {
    size2 r = {(float)(s.w * k), s.h * k};
    return r;
}

void flags_set_raw(struct flags *f, uint8_t ready) { memcpy(&f->ready, &ready, 1); }

int32_t segment_length2(const struct segment *s) {
    if (s->label[0] != 'a') return -1;
    int32_t dx = s->ends[1].x - s->ends[0].x;
    int32_t dy = s->ends[1].y - s->ends[0].y;
    return dx * dx + dy * dy;
}

int32_t link_sum(const struct link *head) {
    int32_t sum = 0;
    for (; head != NULL; head = head->next) sum += head->value;
    return sum;
}
