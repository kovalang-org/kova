#include <stdbool.h>
#include "hacl/config.h"

// `sha-intrinsics/`'s SHA-256 for ARMv8 reads its blocks as a little-endian CPU does. Before Clang 16,
// `arm_neon.h` declares the instructions only where the whole file is compiled for them, as for
// macOS: on Linux those compilers get the portable C.
#if defined(__aarch64__) && defined(__AARCH64EL__) \
    && (!defined(__clang__) || __clang_major__ >= 16 || defined(__ARM_FEATURE_SHA2) || defined(__ARM_FEATURE_CRYPTO))
#define KOVA_CRYPTO_SHA256_ARM 1
#endif

// On x86-64, Vale's CPUID code, built on Linux and Windows, finds them.
#if HACL_CAN_COMPILE_VALE
#define KOVA_CRYPTO_SHA256_X86 1
#endif

// A build with SHA-256 in the CPU's instructions, `sha-intrinsics/`'s, beside the portable C.
#if KOVA_CRYPTO_SHA256_X86 || KOVA_CRYPTO_SHA256_ARM
#define KOVA_CRYPTO_SHA256_CPU 1
bool kova__crypto_sha256_cpu(void);
#endif
#if HACL_CAN_COMPILE_VALE
bool kova__crypto_aes_gcm_cpu(void);
#endif
