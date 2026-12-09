#include "libm.h"

/* k is such that k*ln2 has minimal relative error and x - kln2 > kova_math_log(DBL_MIN) */
static const int k = 2043;
static const double kln2 = 0x1.62066151add8bp+10;

/* kova_math_exp(x)/2 for x >= kova_math_log(DBL_MAX), slightly better than 0.5*kova_math_exp(x/2)*kova_math_exp(x/2) */
double kova__math___expo2(double x, double sign)
{
	double scale;

	/* note that k is odd and scale*scale overflows */
	INSERT_WORDS(scale, (uint32_t)(0x3ff + k/2) << 20, 0);
	/* kova_math_exp(x - k ln2) * 2**(k-1) */
	/* in directed rounding correct sign before rounding or overflow is important */
	return kova_math_exp(x - kln2) * (sign * scale) * scale;
}
