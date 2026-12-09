#include <stdbool.h>
#include <stdint.h>

// SysV result classes beside the basic ones: SSE before INTEGER with a
// four-byte tail, padding after a char, unions, nested records and arrays,
// a lone float, a packed record (MEMORY: an unaligned member), and a
// record from a variadic function.
struct sse_int { double d; int32_t i; };
struct padded { char c; double d; };
union int_or_float { float f; int32_t i; };
union floats { float f[2]; double d; };
struct inner { float a; };
struct nested { struct inner in; float b; int32_t c; };
struct grid { float m[2][2]; };
struct bytes3 { int8_t a[3]; };
struct flag_weight { bool b; float w; };
struct lone { float x; };
struct mixed_words { float f; int32_t i; double x; };
struct __attribute__((packed)) packed { char c; int32_t i; };

struct sse_int make_sse_int(double d, int32_t i);
struct padded make_padded(char c, double d);
union int_or_float make_int_or_float(int32_t i);
union floats make_floats(double d);
struct nested make_nested(float a);
struct grid make_grid(float a);
struct bytes3 make_bytes3(int8_t a);
struct flag_weight make_flag_weight(bool b, float w);
struct lone make_lone(float x);
struct mixed_words make_mixed_words(int32_t i);
struct packed make_packed(int32_t i);
struct sse_int sum_doubles(int32_t n, ...);

// Calls the program's exports; 0 when every field matches, else which one failed.
int check_exports(int32_t seed);
