// Types the header no longer declares, `#include <stdint.h>` being gone. The first is reported: with it
// fixed, so are the rest.
struct sample {
    uint32_t at;
};
uint32_t ticks(void);
uint32_t twice(uint32_t n);
uint32_t count;
