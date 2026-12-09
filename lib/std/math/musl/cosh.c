#include "libm.h"

/* kova_math_cosh(x) = (kova_math_exp(x) + 1/kova_math_exp(x))/2
 *         = 1 + 0.5*(kova_math_exp(x)-1)*(kova_math_exp(x)-1)/kova_math_exp(x)
 *         = 1 + x*x/2 + o(x^4)
 */
double kova_math_cosh(double x)
{
	union {double f; uint64_t i;} u = {.f = x};
	uint32_t w;
	double t;

	/* |x| */
	u.i &= (uint64_t)-1/2;
	x = u.f;
	w = u.i >> 32;

	/* |x| < kova_math_log(2) */
	if (w < 0x3fe62e42) {
		if (w < 0x3ff00000 - (26<<20)) {
			/* raise inexact if x!=0 */
			FORCE_EVAL(x + 0x1p120f);
			return 1;
		}
		t = kova_math_expm1(x);
		return 1 + t*t/(2*(1+t));
	}

	/* |x| < kova_math_log(DBL_MAX) */
	if (w < 0x40862e42) {
		t = kova_math_exp(x);
		/* note: if x>kova_math_log(0x1p26) then the 1/t is not needed */
		return 0.5*(t + 1/t);
	}

	/* |x| > kova_math_log(DBL_MAX) or nan */
	/* note: the result is stored to handle overflow */
	t = kova__math___expo2(x, 1.0);
	return t;
}
