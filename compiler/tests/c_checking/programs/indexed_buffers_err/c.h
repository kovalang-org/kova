#include <stdint.h>

struct pair { uint8_t left[4]; uint8_t right[4]; };

static inline uint8_t set(uint8_t *p) { return *p = 3; }
static inline uint8_t peek(const uint8_t *p, uint8_t add) { return *p + add; }
static inline void take_two(uint8_t *a, uint8_t *b) { *a = *b = 2; }
static inline void mix(uint8_t *a, const uint8_t *b) { *a = *b; }
static inline void set_with(uint8_t *p, uint8_t value) { *p = value; }
