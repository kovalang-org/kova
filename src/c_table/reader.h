// Use the archive's declarations on both sides of reader.c. Rename only for
// the compiler's c.h and leave no macros in the generated name space.
#define kova_cread kovac_cread
#define kova_cread_buffer kovac_cread_buffer
#define kova_cread_env kovac_cread_env
#define kova_cread_free kovac_cread_free
#define kova_cread_request kovac_cread_request
#define kova_cread_span kovac_cread_span
#include "../host/kova_cread.h"
#undef kova_cread
#undef kova_cread_buffer
#undef kova_cread_env
#undef kova_cread_free
#undef kova_cread_request
#undef kova_cread_span
