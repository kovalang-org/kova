#include <android/log.h>
#include <errno.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

_Static_assert(__builtin_types_compatible_p(int64_t, long), "int64_t is long");
_Static_assert(__LDBL_MANT_DIG__ == 113, "long double is binary128");
#ifdef __aarch64__
_Static_assert((char)-1 > 0, "plain char is unsigned");
#if defined(__ARM_FEATURE_DOTPROD) || defined(__ARM_FEATURE_ATOMICS) || defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
#error Android arm64 defaults to Armv8.0
#endif
#else
_Static_assert((char)-1 < 0, "plain char is signed");
#ifdef __AVX__
#error Android x86-64 does not require AVX
#endif
#endif

typedef struct { long double value; } wide;
typedef struct { int32_t tag; float ratio; } pair;

wide wide_twice(wide w);
pair pair_swap(pair p);
double wide_half(wide w);
int64_t total(int32_t count, ...);
