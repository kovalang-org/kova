#include <stddef.h>
#include <stdint.h>

void probe_watch(const uint8_t *p, size_t n);
int32_t probe_wiped(void);
int32_t probe_keys_freed(void);
int32_t probe_aes_keys_freed(void);
void probe_keystream(const uint8_t *p);
int32_t probe_keystreams_freed(void);
