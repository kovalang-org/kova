#include "c.h"

typedef struct Point {
    int32_t x;
    int32_t y;
} Point;
typedef struct Wide {
    double a;
    double b;
    double c;
} Wide;
typedef struct Pair {
    float a;
    float b;
} Pair;
typedef struct Meter Meter;

uint8_t tally_first(const uint8_t *s, size_t s_len);
size_t tally_len(const char *s, size_t s_len);
bool tally_any(const uint8_t *s, size_t s_len);
int8_t tally_i8(int32_t k, const int8_t *xs, size_t xs_len, int32_t off);
int16_t tally_i16(const int16_t *xs, size_t xs_len, const int16_t *ys, size_t ys_len);
int64_t tally_i64(const int64_t *xs, size_t xs_len);
float tally_f32(float n);
double tally_f64(double k, const double *xs, size_t xs_len);
uint32_t tally_same(uint32_t n);
bool tally_flag(uint8_t n, bool on);
uint32_t tally_bump(uint32_t *n, uint32_t by);
Point tally_point(int32_t n, Point p);
int32_t tally_y(Point p);
Wide tally_wide(Wide w, double by);
Pair tally_pair(const uint8_t *s, size_t s_len, Pair p);
Point tally_moved(Point *p, int32_t by);
Meter *tally_meter(uint32_t n);
uint32_t tally_read(const Meter *m);
Point tally_at(const Meter *m);
uint32_t tally_maybe(const Meter *m, uint32_t other);
void tally_end(Meter *m);

int call_by_name(void) {
    const uint8_t bytes[2] = {65, 122};
    const int8_t i8s[3] = {-1, -2, -3};
    const int16_t i16s[2] = {-300, 300};
    const int64_t i64s[2] = {1, INT64_MIN};
    const double f64s[2] = {0.5, -2.25};
    if (tally_first(bytes, 2) != 65) return 1;
    if (tally_len("four", 4) != 4 || tally_len(NULL, 0) != 0) return 2;
    if (!tally_any(bytes, 2) || tally_any(NULL, 0)) return 3;
    if (tally_i8(1, i8s, 3, 1) != -3) return 4;
    if (tally_i16(i16s, 2, i16s, 1) != -300) return 5;
    if (tally_i64(i64s, 2) != INT64_MIN) return 6;
    if (tally_f32(1.5f) != 1.5f) return 7;
    if (tally_f64(1.0, f64s, 2) != -2.25) return 8;
    if (tally_same(4000000000u) != 4000000000u) return 9;
    if (!tally_flag(7, true) || tally_flag(7, false)) return 10;
    uint32_t n = 40;
    if (tally_bump(&n, 2) != 42 || n != 42) return 11;
    Point p = {3, -4};
    Point q = tally_point(9, p);
    if (q.x != 3 || q.y != -4 || tally_y(p) != -4) return 12;
    Wide w = tally_wide((Wide){1.5, 2.5, 3.5}, 9.0);
    if (w.a != 1.5 || w.b != 2.5 || w.c != 3.5) return 13;
    Pair r = tally_pair(bytes, 2, (Pair){0.25f, 8.0f});
    if (r.a != 0.25f || r.b != 8.0f) return 14;
    q = tally_moved(&p, 10);
    if (q.x != 13 || q.y != -4 || p.x != 13) return 15;
    Meter *m = tally_meter(6);
    q = tally_at(m);
    if (tally_read(m) != 6 || q.x != 6 || q.y != 1) return 16;
    if (tally_maybe(m, 5) != 6 || tally_maybe(NULL, 5) != 0) return 17;
    tally_end(m);
    return 0;
}

int call_first(first_fn f) {
    const uint8_t bytes[2] = {66, 122};
    return f(bytes, 2);
}

uint32_t call_same(same_fn f, uint32_t n) { return f(n); }

double call_spot(spot_fn f) {
    struct spot s = f((struct spot){7, 0.5}, -1);
    return s.row + s.at;
}
