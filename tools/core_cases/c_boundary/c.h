#include <stdint.h>

typedef int64_t (*callback_fn)(int8_t left, int64_t middle, int16_t right);
int64_t relay(int8_t left, int64_t middle, int16_t right, callback_fn cb);
void note_callback(void);
int32_t callback_count(void);
