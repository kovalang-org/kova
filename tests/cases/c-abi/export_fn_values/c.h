#include <stdint.h>

typedef uint32_t (*map_fn)(uint32_t);

struct map_slot { map_fn callback; };

static inline void store_callback(struct map_slot *slot, map_fn callback) {
    slot->callback = callback;
}
