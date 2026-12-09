#include "libm.h"

double kova__math___math_uflow(uint32_t sign)
{
	return kova__math___math_xflow(sign, 0x1p-767);
}
