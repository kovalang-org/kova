#include "c.h"

struct mixed make_mixed(int32_t tag, double weight) {
    return (struct mixed){tag, (float)tag / 4.0f, weight};
}

struct vec3 make_vec3(float x) { return (struct vec3){x, x + 1.0f, x * 2.0f}; }

struct trio make_trio(int16_t a) { return (struct trio){a, (int16_t)-a, (int16_t)(a * 3)}; }

struct big make_big(int64_t seed, int8_t step) {
    return (struct big){seed, seed * step, -seed, (double)seed / 2.0};
}

// The exports return these layouts by value, declared by the program.
extern struct mixed kova_mixed(int32_t tag);
extern struct vec3 kova_vec3(int32_t x);
extern struct trio kova_trio(int16_t a);
extern struct big kova_big(int64_t seed, int8_t step);

int check_exports(int32_t seed) {
    struct mixed m = kova_mixed(seed);
    if (m.tag != seed || m.scale != (float)seed / 4.0f || m.weight != (double)seed * 1.5) return 1;
    struct vec3 v = kova_vec3(seed);
    if (v.x != (float)seed || v.y != (float)seed + 1.0f || v.z != (float)seed * 2.0f) return 2;
    struct trio t = kova_trio((int16_t)seed);
    if (t.a != seed || t.b != -seed || t.c != seed * 3) return 3;
    struct big b = kova_big(seed, -3);
    if (b.a != seed || b.b != seed * -3 || b.c != -seed || b.d != (double)seed / 2.0) return 4;
    return 0;
}
