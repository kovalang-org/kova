// The processor's intrinsics are the C compiler's own, whose newest ones the header's reader needn't know: it takes such a
// function as it is declared, and the C compiler checks its body.
#include <cpuid.h>
#include <immintrin.h>
#include <x86intrin.h>

static inline void add_lanes(const float *a, const float *b, float *out) {
    __m128 sum = _mm_add_ps(_mm_loadu_ps(a), _mm_loadu_ps(b));
    _mm_storeu_ps(out, _mm_shuffle_ps(sum, sum, _MM_SHUFFLE(0, 1, 2, 3)));
}

static inline int first_bit(unsigned int n) { return __bsfd((int)n); }

static inline unsigned long long ticks(void) { _mm_pause(); return __rdtsc(); }

static inline int has_sse2(void) {
    unsigned int a, b, c, d;
    return __get_cpuid(1, &a, &b, &c, &d) && (d & bit_SSE2) != 0;
}

// Aligned as the wider vector is, which kova holds and passes the address of.
struct wide { char tag; __m256 value; __m128i_u loose; };
static inline void wide_set(struct wide *w, int n) { w->tag = (char)n; w->loose = _mm_set1_epi32(n); }
static inline int wide_get(const struct wide *w) { return w->tag + _mm_cvtsi128_si32(w->loose); }
#define WIDE_SIZE sizeof(struct wide)
