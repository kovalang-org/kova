/* std::math's libm.h: musl 1.2.5's src/internal/libm.h (MIT), trimmed to the
 * double functions vendored here, with what they take from musl's <math.h> and
 * <features.h>, which every source here includes in its stead: no system <math.h>, whose
 * isnan is a call of __fpclassifyl under clang, and no long double, float or ldshape. */
#ifndef _LIBM_H
#define _LIBM_H

#include <stdint.h>
#include <float.h>
/* Allow vendored code to build under strict warning flags (-Wall -Wextra
 * -Werror): GCC asks for parentheses musl doesn't write, and can't see that
 * kova__math___rem_pio2_large sets fq[0] before it reads it. */
#if defined __GNUC__ && !defined __clang__
#pragma GCC diagnostic ignored "-Wparentheses"
#pragma GCC diagnostic ignored "-Wmaybe-uninitialized"
#endif
/* The functions std::math calls, declared once: each definition here is checked against it. */
#include "../c.h"

/* double_t is double: no excess precision, as on x86-64 and arm64. */
#if FLT_EVAL_METHOD != 0
#error "std::math's C needs FLT_EVAL_METHOD 0"
#endif
typedef double double_t;

/* kova_math_log, kova_math_log2 and kova_math_pow take a path with fma where the C compiler
 * says the target has one, as with -mfma or -march=x86-64-v3, which gives other bits: one
 * build everywhere, so never. */
#undef __FP_FAST_FMA

#define hidden __attribute__((__visibility__("hidden")))

/* Exact under IEEE, so one answer from any C compiler. sqrt is one instruction where errno
 * is never set (-fno-math-errno, cflags.std_c), not a call of libm's. */
#undef INFINITY
#define INFINITY __builtin_inff()
#define isnan(x) __builtin_isnan(x)
#define fabs(x) __builtin_fabs(x)
#define sqrt(x) __builtin_sqrt(x)

/* Support non-nearest rounding mode.  */
#define WANT_ROUNDING 1
/* Support signaling NaNs.  */
#define WANT_SNAN 0

#define issignaling_inline(x) 0

/* No toint intrinsics: the portable path, the same on every target. */
#define TOINT_INTRINSICS 0

/* Helps static branch prediction so hot path can be better optimized.  */
#ifdef __GNUC__
#define predict_true(x) __builtin_expect(!!(x), 1)
#define predict_false(x) __builtin_expect(x, 0)
#else
#define predict_true(x) (x)
#define predict_false(x) (x)
#endif

/* Evaluate an expression as the specified type. With standard excess
   precision handling a type cast or assignment is enough (with
   -ffloat-store an assignment is required, in old compilers argument
   passing and return statement may not drop excess precision).  */

static inline double eval_as_double(double x)
{
	double y = x;
	return y;
}

/* fp_barrier returns its input, but limits code transformations
   as if it had a side-effect (e.g. observable io) and returned
   an arbitrary value.  */

static inline double fp_barrier(double x)
{
	volatile double y = x;
	return y;
}

/* fp_force_eval ensures that the input value is computed when that's
   otherwise unused.  To prevent the constant folding of the input
   expression, an additional fp_barrier may be needed or a compilation
   mode that does so (e.g. -frounding-math in gcc). Then it can be
   used to evaluate an expression for its fenv side-effects only.   */

static inline void fp_force_evalf(float x)
{
	volatile float y __attribute__((unused));
	y = x;
}

static inline void fp_force_eval(double x)
{
	volatile double y __attribute__((unused));
	y = x;
}

#define FORCE_EVAL(x) do {                        \
	if (sizeof(x) == sizeof(float)) {         \
		fp_force_evalf(x);                \
	} else {                                  \
		fp_force_eval(x);                 \
	}                                         \
} while(0)

#define asuint64(f) ((union{double _f; uint64_t _i;}){f})._i
#define asdouble(i) ((union{uint64_t _i; double _f;}){i})._f

#define EXTRACT_WORDS(hi,lo,d)                    \
do {                                              \
  uint64_t __u = asuint64(d);                     \
  (hi) = __u >> 32;                               \
  (lo) = (uint32_t)__u;                           \
} while (0)

#define GET_HIGH_WORD(hi,d)                       \
do {                                              \
  (hi) = asuint64(d) >> 32;                       \
} while (0)

#define GET_LOW_WORD(lo,d)                        \
do {                                              \
  (lo) = (uint32_t)asuint64(d);                   \
} while (0)

#define INSERT_WORDS(d,hi,lo)                     \
do {                                              \
  (d) = asdouble(((uint64_t)(hi)<<32) | (uint32_t)(lo)); \
} while (0)

#define SET_LOW_WORD(d,lo)                        \
  INSERT_WORDS(d, asuint64(d)>>32, lo)

/* musl's own, called by the functions above: not in c.h. */
hidden int    kova__math___rem_pio2_large(double*,double*,int,int,int);

hidden int    kova__math___rem_pio2(double,double*);
hidden double kova__math___sin(double,double,int);
hidden double kova__math___cos(double,double);
hidden double kova__math___tan(double,double,int);
hidden double kova__math___expo2(double,double);

hidden double kova__math_scalbn(double, int);
hidden double kova__math_floor(double);

/* error handling functions */
hidden double kova__math___math_xflow(uint32_t, double);
hidden double kova__math___math_uflow(uint32_t);
hidden double kova__math___math_oflow(uint32_t);
hidden double kova__math___math_divzero(uint32_t);
hidden double kova__math___math_invalid(double);

#endif
