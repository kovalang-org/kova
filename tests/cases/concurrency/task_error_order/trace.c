#include "c.h"
// Simulated tasks take turns; no two calls to record overlap.
static uint32_t events;
void record(uint32_t digit) { events = events * 10 + digit; }
uint32_t recorded(void) { return events; }
