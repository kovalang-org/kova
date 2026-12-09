#include "c.h"

static uint32_t drops;

void note_drop(void) { drops++; }

uint32_t drop_count(void) { return drops; }
