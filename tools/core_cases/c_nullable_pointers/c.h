#include <stdint.h>

typedef struct { const uint8_t *pointer; uint64_t guard; } holder;
void fill_holder(holder *out);
void open_handle(const uint8_t **out);
const uint8_t *const *names(void);
