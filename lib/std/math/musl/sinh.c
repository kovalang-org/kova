#include "libm.h"

/* kova_math_sinh(x) = (kova_math_exp(x) - 1/kova_math_exp(x))/2
 *         = (kova_math_exp(x)-1 + (kova_math_exp(x)-1)/kova_math_exp(x))/2
 *         = x + x^3/6 + o(x^5)
 */
double kova_math_sinh(double x)
{
	union {double f; uint64_t i;} u = {.f = x};
	uint32_t w;
	double t, h, absx;

	h = 0.5;
	if (u.i >> 63)
		h = -h;
	/* |x| */
	u.i &= (uint64_t)-1/2;
	absx = u.f;
	w = u.i >> 32;

	/* |x| < kova_math_log(DBL_MAX) */
	if (w < 0x40862e42) {
		t = kova_math_expm1(absx);
		if (w < 0x3ff00000) {
			if (w < 0x3ff00000 - (26<<20))
				/* note: inexact and underflow are raised by kova_math_expm1 */
				/* note: this branch avoids spurious underflow */
				return x;
			return h*(2*t - t*t/(t+1));
		}
		/* note: |x|>kova_math_log(0x1p26)+eps could be just h*kova_math_exp(x) */
		return h*(t + t/(t+1));
	}

	/* |x| > kova_math_log(DBL_MAX) or nan */
	/* note: the result is stored to handle overflow */
	t = kova__math___expo2(absx, 2*h);
	return t;
}
