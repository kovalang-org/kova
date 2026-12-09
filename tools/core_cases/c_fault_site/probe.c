#include "c.h"

static const int64_t *saved;

void remember(const int64_t *p) { saved = p; }

int64_t recall(void) { return *saved; }
