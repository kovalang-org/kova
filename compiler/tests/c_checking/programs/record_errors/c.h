#include <stdint.h>

typedef struct opaque Opaque;

struct flags {
    uint32_t count;
    unsigned int enabled : 1;
};

struct seed { int value; };
struct inner { int value; };
struct outer { int value; };
typedef uint32_t Word;
struct aborted { uint8_t items[17]; };
union overlap { int32_t left; int32_t right; };
