#include <stdint.h>

uint32_t dep_offset(void);
static inline uint32_t dep_wrap(uint32_t n) { return n + dep_offset(); }

#ifndef __ARO_EMULATE__
#define kova_c_call_3_depdep_wrap 123
#endif
