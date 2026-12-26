// Windows' own headers, and the convention of generated code, which on x86-64 isn't the system's.
#include <errno.h>

#if defined(__x86_64__)
#define KOVA_ABI __attribute__((sysv_abi))
#endif
