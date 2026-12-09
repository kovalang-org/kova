// `std::math`'s C: musl 1.2.5's functions, each under its name with
// `kova_math_` before it, so no C compiler takes a call of one for its own `sin` and puts its
// answer in its place. Each is C's function of the name: the same arguments, in the same
// order, and the same answers, special cases included; none sets `errno`.

double kova_math_sin(double x);
double kova_math_cos(double x);
double kova_math_tan(double x);
double kova_math_asin(double x);
double kova_math_acos(double x);
double kova_math_atan(double x);
double kova_math_atan2(double y, double x);
double kova_math_sinh(double x);
double kova_math_cosh(double x);
double kova_math_tanh(double x);
double kova_math_asinh(double x);
double kova_math_acosh(double x);
double kova_math_atanh(double x);
double kova_math_exp(double x);
double kova_math_exp2(double x);
double kova_math_expm1(double x);
double kova_math_log(double x);
double kova_math_log2(double x);
double kova_math_log10(double x);
double kova_math_log1p(double x);
double kova_math_cbrt(double x);
double kova_math_hypot(double x, double y);
double kova_math_pow(double x, double y);
