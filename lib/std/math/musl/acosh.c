#include "libm.h"

#if FLT_EVAL_METHOD==2
#undef sqrt
#define sqrt sqrtl
#endif

/* kova_math_acosh(x) = kova_math_log(x + sqrt(x*x-1)) */
double kova_math_acosh(double x)
{
	union {double f; uint64_t i;} u = {.f = x};
	unsigned e = u.i >> 52 & 0x7ff;

	/* x < 1 domain error is handled in the called functions */
	/* kova: but a negative x here, as for some in [-0x1p26, -2] the second case below
	   takes the log of a positive number, where a NaN is due */
	if (u.i >> 63)
		return kova__math___math_invalid(x);

	if (e < 0x3ff + 1)
		/* |x| < 2, up to 2ulp error in [1,1.125] */
		return kova_math_log1p(x-1 + sqrt((x-1)*(x-1)+2*(x-1)));
	if (e < 0x3ff + 26)
		/* |x| < 0x1p26 */
		return kova_math_log(2*x - 1/(x+sqrt(x*x-1)));
	/* |x| >= 0x1p26 or nan */
	return kova_math_log(x) + 0.693147180559945309417232121458176568;
}
