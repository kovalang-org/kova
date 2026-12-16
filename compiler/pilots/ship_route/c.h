#include "src/kova_cread.h"
#include "src/kstash.h"

const char *pilot_target(void);
int pilot_load(int (*callback)(int), int value);
void pilot_fault(const uint8_t *stale);
