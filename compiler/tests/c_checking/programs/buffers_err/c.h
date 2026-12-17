#include <stdint.h>

struct pair { uint8_t left; uint8_t right; };
struct buffer { uint8_t bytes[4]; };

static inline uint8_t inspect(const struct pair *p) { return p->left; }
static inline uint8_t fill(struct pair *p) { return p->left = 7; }
static inline uint8_t set(uint8_t *p) { return *p = 3; }
static inline uint8_t consume(const uint8_t *p, uint8_t n) { return *p + n; }
static inline uint8_t mix(uint8_t *out, const uint8_t *in) { return *out = *in; }
static inline uint8_t write_then(uint8_t *p, uint8_t n) { return *p = n; }
static inline uint8_t read_then(const struct pair *p, uint8_t n) { return p->left + n; }
