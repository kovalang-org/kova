#include <stdint.h>

typedef uint8_t (*step_fn)(uint8_t);

typedef uint8_t byte;
static inline uint8_t step(uint8_t n) { return (uint8_t)(n + 1); }
static inline byte skip(const byte n) { return (byte)(n + 2); }
static inline char letter(char n) { return n; }

static inline void consume(uint8_t n) { (void)n; }
