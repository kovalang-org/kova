#include <stdint.h>
#include <stddef.h>

typedef struct { int32_t x, y; } rec_t;
struct __attribute__((packed)) inner { uint8_t t; uint64_t wide[2]; };
union __attribute__((packed)) either { uint32_t words[2]; uint8_t raw[8]; };
struct __attribute__((packed, aligned(8))) packet {
    uint8_t tag;
    uint32_t vals[3];
    uint32_t grid[2][3];
    rec_t recs[2];
    struct inner in;
    union either u;
    unsigned lo : 3;
    unsigned hi : 5;
    int32_t after;
    uint8_t gap;
    uint32_t big[1000];
};

static inline uint32_t last(const uint32_t *p, size_t n) {
    return (uintptr_t)p % _Alignof(uint32_t) ? 0 : p[n - 1];
}
static inline int32_t rec_x(const rec_t *p) {
    return (uintptr_t)p % _Alignof(rec_t) ? -1 : p->x;
}
static inline void set_bits(struct packet *p) { p->lo = 5; p->hi = 9; }
static inline unsigned bits(const struct packet *p) { return p->lo * 100 + p->hi; }

struct unpacked {
    uint8_t tag;
    uint32_t vals[3];
    uint32_t grid[2][3];
    rec_t recs[2];
};
