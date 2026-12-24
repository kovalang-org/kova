#include <stddef.h>
#include <stdint.h>

struct part { uint32_t x; uint32_t y[2]; };

// The outer alignment makes every address below sure to be off.
struct __attribute__((packed, aligned(8))) dense {
    uint8_t tag;
    uint32_t vals[9];
    uint64_t wide[4];
    float reals[8];
    struct part part;
};

union either { uint32_t words[2]; uint8_t raw[8]; };
#pragma pack(push, 2)
struct paired { uint16_t tag; uint32_t vals[2]; };
#pragma pack(pop)
struct __attribute__((packed, aligned(8))) nested { uint8_t tag; union either either; struct paired pair; uint32_t one; uint32_t *hand; };
#define pair_words either.words

typedef uint32_t loose __attribute__((aligned(1)));
struct __attribute__((aligned(8))) loosened { uint8_t tag; loose vals[3]; };

static inline size_t off_u32(const uint32_t *p, size_t n) { (void)n; return (uintptr_t)p % _Alignof(uint32_t); }
static inline size_t off_u64(const uint64_t *p, size_t n) { (void)n; return (uintptr_t)p % _Alignof(uint64_t); }
static inline size_t off_f32(const float *p, size_t n) { (void)n; return (uintptr_t)p % _Alignof(float); }
static inline size_t off_part(const struct part *p) { return (uintptr_t)p % _Alignof(struct part); }
static inline uint32_t add_up(const uint32_t *p, size_t n) {
    uint32_t sum = 0;
    for (size_t i = 0; i < n; i++) sum += p[i];
    return sum;
}
