#include "c.h"

static int64_t log_value;

void note_drop(int64_t value) { log_value = 10 * log_value + value; }
int64_t drop_log(void) { return log_value; }
