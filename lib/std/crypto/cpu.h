#include <stdbool.h>
#include "hacl/config.h"

// `sha-intrinsics/`'s SHA-256 reads its blocks as a little-endian CPU does. Before Clang 16,
// `arm_neon.h` declares the instructions only where the whole file is compiled for them, as for
// macOS: on Linux those compilers get the portable C.
#if defined(__aarch64__) && defined(__AARCH64EL__) \
    && (!defined(__clang__) || __clang_major__ >= 16 || defined(__ARM_FEATURE_SHA2) || defined(__ARM_FEATURE_CRYPTO))
#define KOVA_CRYPTO_SHA256_ARM 1
#endif

#if HACL_CAN_COMPILE_VALE || KOVA_CRYPTO_SHA256_ARM
bool kova__crypto_sha256_cpu(void);
#endif
#if HACL_CAN_COMPILE_VALE
bool kova__crypto_aes_gcm_cpu(void);
#endif
