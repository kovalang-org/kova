/* HACL*'s build configuration, which its `configure` writes for the machine it runs on; this
 * one is ours (`../VENDOR.md`): Vale's assembly, AES-GCM and CPUID, on x86-64 Linux and Windows,
 * whose `.S` are vendored (`../vale_*.S`); elsewhere none, and `EverCrypt_AEAD`'s AES-GCM
 * gives `EverCrypt_Error_UnsupportedAlgorithm`. No vector code: `std` calls none. */
#if defined(__x86_64__) && (defined(__linux__) || defined(_WIN32))
#define TARGET_ARCHITECTURE TARGET_ARCHITECTURE_ID_X64
#define HACL_CAN_COMPILE_VALE 1
#else
#define TARGET_ARCHITECTURE TARGET_ARCHITECTURE_ID_UNKNOWN
#endif
