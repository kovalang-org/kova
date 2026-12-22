#include <stdint.h>

typedef struct { int32_t x; int32_t y; } Pair;
typedef struct { Pair at; union { int32_t whole; uint8_t bytes[4]; }; } Item;

static inline Pair pair(void) { return (Pair){2, 3}; }
static inline Item item(void) { return (Item){.at = {4, 5}, .whole = 0x01010101}; }

#define left x
#define top at.y
