#include <stdint.h>
struct pair { double x; double y; };
struct mixed { int64_t a; double b; };
struct big { int64_t a; int64_t b; int64_t c; int32_t d; };
struct small3 { uint8_t a; uint8_t b; uint8_t c; };
struct pair make_pair(double x, double y);
struct mixed make_mixed(int64_t a, double b);
struct big make_big(int64_t a);
int64_t take_big(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, struct big r, struct small3 s);
long double half(long double x);
typedef int64_t (*unary_fn)(int64_t);
typedef int64_t (*stack_fn)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, struct small3);
int64_t apply(unary_fn f, int64_t x);
int64_t apply_stack(stack_fn f, struct small3 s);
int64_t twice(int64_t x);
