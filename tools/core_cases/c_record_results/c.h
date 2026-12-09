#include <stdint.h>

// SysV classes of each result: INTEGER then SSE; SSE twice, the second
// eightbyte four bytes; one six-byte INTEGER eightbyte; MEMORY.
struct mixed { int32_t tag; float scale; double weight; };
struct vec3 { float x, y, z; };
struct trio { int16_t a, b, c; };
struct big { int64_t a, b, c; double d; };

struct mixed make_mixed(int32_t tag, double weight);
struct vec3 make_vec3(float x);
struct trio make_trio(int16_t a);
struct big make_big(int64_t seed, int8_t step);

// Calls the program's exports of the same layouts; 0 when every field matches.
int check_exports(int32_t seed);
