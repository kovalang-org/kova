/* kova: arm64 Advanced SIMD types. As for immintrin.h, intrinsic calls in
   inline functions are compiled by the C compiler, not the header reader. */
#ifndef __ARM_NEON_H
#define __ARM_NEON_H
#ifndef __aarch64__
#error this header is for arm64 only
#endif
#include <stdint.h>

typedef __fp16 float16_t;
typedef float float32_t;
typedef double float64_t;
typedef __bf16 bfloat16_t;
typedef __mfp8 mfloat8_t;
typedef uint64_t fpm_t;
typedef uint8_t poly8_t;
typedef uint16_t poly16_t;
typedef uint64_t poly64_t;
typedef unsigned __int128 poly128_t;

#define __KOVA_NEON_TUPLE(T, N) typedef struct T##x##N##_t { T##_t val[N]; } T##x##N##_t
#define __KOVA_NEON_VECTOR(T, N, Attr) \
    typedef T##_t T##x##N##_t __attribute__((Attr(N))); \
    __KOVA_NEON_TUPLE(T##x##N, 2); \
    __KOVA_NEON_TUPLE(T##x##N, 3); \
    __KOVA_NEON_TUPLE(T##x##N, 4)
#define __KOVA_NEON(T, N, M) \
    __KOVA_NEON_VECTOR(T, N, neon_vector_type); \
    __KOVA_NEON_VECTOR(T, M, neon_vector_type)
__KOVA_NEON(int8, 8, 16);
__KOVA_NEON(int16, 4, 8);
__KOVA_NEON(int32, 2, 4);
__KOVA_NEON(int64, 1, 2);
__KOVA_NEON(uint8, 8, 16);
__KOVA_NEON(uint16, 4, 8);
__KOVA_NEON(uint32, 2, 4);
__KOVA_NEON(uint64, 1, 2);
__KOVA_NEON(float16, 4, 8);
__KOVA_NEON(float32, 2, 4);
__KOVA_NEON(float64, 1, 2);
__KOVA_NEON(bfloat16, 4, 8);
__KOVA_NEON(mfloat8, 8, 16);
__KOVA_NEON_VECTOR(poly8, 8, neon_polyvector_type);
__KOVA_NEON_VECTOR(poly8, 16, neon_polyvector_type);
__KOVA_NEON_VECTOR(poly16, 4, neon_polyvector_type);
__KOVA_NEON_VECTOR(poly16, 8, neon_polyvector_type);
__KOVA_NEON_VECTOR(poly64, 1, neon_polyvector_type);
__KOVA_NEON_VECTOR(poly64, 2, neon_polyvector_type);
#undef __KOVA_NEON
#undef __KOVA_NEON_VECTOR
#undef __KOVA_NEON_TUPLE
#endif
