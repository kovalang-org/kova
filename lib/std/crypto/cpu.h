#include <stdbool.h>
#include "hacl/config.h"

#if HACL_CAN_COMPILE_VALE
bool kova__crypto_sha256_cpu(void);
bool kova__crypto_aes_gcm_cpu(void);
#endif
