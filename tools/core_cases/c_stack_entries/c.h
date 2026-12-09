#include <stdint.h>

typedef int64_t (*callback_fn)(int8_t, int16_t, uint16_t, int32_t, uint64_t, uint8_t, int16_t);
int64_t relay(callback_fn cb);
