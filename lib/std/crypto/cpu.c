#include "cpu.h"
#include "../checksum/once.h"
#include "hacl/EverCrypt_AutoConfig2.h"

#if HACL_CAN_COMPILE_VALE
#include <cpuid.h>

// SHA-256 and AES-GCM share AutoConfig2's mutable feature table.
// Both need SSE2, SSSE3 and SSE4.1, `has_sse`. Only AES-GCM needs AVX and OS support
// for saving its registers. Tests can force either fallback independently.
static pthread_once_t cpu_once = PTHREAD_ONCE_INIT;
static bool aes_gcm_cpu;
static bool sha256_cpu;

static void cpu_init(void) {
    EverCrypt_AutoConfig2_init();
    // CPUID can return another leaf's bits for an unsupported leaf 7.
    bool sse = EverCrypt_AutoConfig2_has_sse();
    sha256_cpu = __get_cpuid_max(0, NULL) >= 7 && sse && EverCrypt_AutoConfig2_has_shaext();
#ifdef KOVA_CRYPTO_SHA256_PORTABLE
    sha256_cpu = false;
#endif
    aes_gcm_cpu = sse && EverCrypt_AutoConfig2_has_aesni() && EverCrypt_AutoConfig2_has_pclmulqdq()
        && EverCrypt_AutoConfig2_has_avx() && EverCrypt_AutoConfig2_has_movbe();
#ifdef KOVA_CRYPTO_AES_PORTABLE
    aes_gcm_cpu = false;
#endif
}

bool kova__crypto_sha256_cpu(void) {
    pthread_once(&cpu_once, cpu_init);
    return sha256_cpu;
}

bool kova__crypto_aes_gcm_cpu(void) {
    pthread_once(&cpu_once, cpu_init);
    return aes_gcm_cpu;
}
#elif KOVA_CRYPTO_SHA256_ARM
#if defined(__linux__)
#include <sys/auxv.h>
#ifndef HWCAP_SHA2
#define HWCAP_SHA2 (1 << 6)
#endif
#endif

bool kova__crypto_sha256_cpu(void) {
#if defined(KOVA_CRYPTO_SHA256_PORTABLE)
    return false;
#elif defined(__APPLE__)
    // Every Apple-silicon Mac has them, and every device iOS 17 runs on.
    return true;
#elif defined(__linux__)
    // A read of what the kernel gave the process, so there is no answer to keep.
    return (getauxval(AT_HWCAP) & HWCAP_SHA2) != 0;
#else
    return false;
#endif
}
#endif
