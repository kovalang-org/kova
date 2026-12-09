#include <stdint.h>

void register_cleanup(uint32_t (*call)(void));
void wait_for_cleanup(void);
void release_cleanup(void);
