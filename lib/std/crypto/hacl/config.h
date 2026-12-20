/* HACL*'s build configuration, which its `configure` writes for the machine it runs on; this
 * one is ours (`../VENDOR.md`): Vale's assembly, AES-GCM, SHA-256 and CPUID, on x86-64 Linux, the one
 * target whose `.S` is vendored (`../vale_*.S`); elsewhere none, and `EverCrypt_AEAD`'s AES-GCM
 * gives `EverCrypt_Error_UnsupportedAlgorithm`. No vector code: `std` calls none. */
#if defined(__x86_64__) && defined(__linux__)
#define TARGET_ARCHITECTURE TARGET_ARCHITECTURE_ID_X64
#define HACL_CAN_COMPILE_VALE 1
#else
#define TARGET_ARCHITECTURE TARGET_ARCHITECTURE_ID_UNKNOWN
#endif
