#include <stdbool.h>
#include <stdint.h>
#include "../../src/host/host.h"

bool hosted_probe_jit_retry(void);
bool hosted_probe_unmapped(uint64_t base, uint64_t size);
uint64_t hosted_probe_execute_open(void);
bool hosted_probe_execute_close(uint64_t base);
