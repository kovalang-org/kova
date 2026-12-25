#include "c.h"

uint32_t call_with(pair_fn f) {
    return f((struct pair){1.5, 7});
}

int32_t call_crowded(crowded_fn f) {
    return f(1, 2, 3, 4, 5, (struct words){600, -700}, (struct pair){2.5, 4000000000u},
             1.25, 2.25, 3.25, 4.25, 5.25, 6.25, 7.25, (struct duo){0.75, -1.5}, -42, 100.5f);
}

int64_t call_big(big_fn f) {
    return f((struct big){-8000000011, 3, 5, -0.5}, -3, (struct trio){-300, 300, -900}, (struct vec3){1.5f, 2.5f, 3.5f});
}

int32_t call_results(pair_twice_fn p, words_swap_fn w, duo_neg_fn d, vec3_make_fn v, trio_make_fn t, big_scale_fn b) {
    struct pair pr = p((struct pair){-0.75, 2000000000u});
    if (pr.d != -1.5 || pr.u != 4000000000u) return 1;
    struct words wr = w((struct words){-5000000000, 9});
    if (wr.x != 9 || wr.y != -5000000000) return 2;
    struct duo dr = d((struct duo){0.25, -8.5});
    if (dr.x != -0.25 || dr.y != 8.5) return 3;
    struct vec3 vr = v(1.5f);
    if (vr.x != 1.5f || vr.y != 2.5f || vr.z != 3.0f) return 4;
    struct trio tr = t(-300);
    if (tr.a != -300 || tr.b != 300 || tr.c != -900) return 5;
    struct big br = b((struct big){4, -5000000000, 6, 0.5}, -2);
    if (br.a != -8 || br.b != 10000000000 || br.c != -12 || br.d != -1.0) return 6;
    return 0;
}

static uint32_t take_pair(struct pair p) {
    return p.d == 1.5 ? p.u : 0;
}

static int32_t crowded(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, struct words w, struct pair p,
                       double f1, double f2, double f3, double f4, double f5, double f6, double f7,
                       struct duo du, int64_t n, float g) {
    if (a != 1 || b != 2 || c != 3 || d != 4 || e != 5) return 1;
    if (w.x != 600 || w.y != -700) return 2;
    if (p.d != 2.5 || p.u != 4000000000u) return 3;
    if (f1 != 1.25 || f2 != 2.25 || f3 != 3.25 || f4 != 4.25 || f5 != 5.25 || f6 != 6.25 || f7 != 7.25) return 4;
    if (du.x != 0.75 || du.y != -1.5) return 5;
    if (n != -42 || g != 100.5f) return 6;
    return 0;
}

static int64_t big(struct big b, int8_t k, struct trio t, struct vec3 v) {
    if (b.a != -8000000011 || b.b != 3 || b.c != 5 || b.d != -0.5) return 1;
    if (k != -3) return 2;
    if (t.a != -300 || t.b != 300 || t.c != -900) return 3;
    if (v.x != 1.5f || v.y != 2.5f || v.z != 3.5f) return 4;
    return 0;
}

static struct pair pair_twice(struct pair p) { return (struct pair){p.d * 2, p.u * 2}; }
static struct words words_swap(struct words w) { return (struct words){w.y, w.x}; }
static struct duo duo_neg(struct duo d) { return (struct duo){-d.x, -d.y}; }
static struct vec3 vec3_make(float x) { return (struct vec3){x, x + 1, x * 2}; }
static struct trio trio_make(int16_t a) { return (struct trio){a, (int16_t)-a, (int16_t)(a * 3)}; }
static struct big big_scale(struct big b, int8_t k) { return (struct big){b.a * k, b.b * k, b.c * k, b.d * k}; }

pair_fn get_take_pair(void) { return take_pair; }
crowded_fn get_crowded(void) { return crowded; }
big_fn get_big(void) { return big; }
pair_twice_fn get_pair_twice(void) { return pair_twice; }
words_swap_fn get_words_swap(void) { return words_swap; }
duo_neg_fn get_duo_neg(void) { return duo_neg; }
vec3_make_fn get_vec3_make(void) { return vec3_make; }
trio_make_fn get_trio_make(void) { return trio_make; }
big_scale_fn get_big_scale(void) { return big_scale; }

// The program's `export c struct`s and `export c fn`s.
struct sample { double volts; uint32_t count; };
struct wide { int64_t a, b, c; double d; };
struct sample sample_twice(struct sample s);
struct wide wide_scale(struct wide w, int8_t k);
struct sample relay_sample(struct sample (*f)(struct sample), struct sample s);

int32_t check_exports(void) {
    struct sample s = sample_twice((struct sample){-0.75, 2000000000u});
    if (s.volts != -1.5 || s.count != 4000000000u) return 1;
    struct wide w = wide_scale((struct wide){4, -5000000000, 6, 0.5}, -2);
    if (w.a != -8 || w.b != 10000000000 || w.c != -12 || w.d != -1.0) return 2;
    struct sample r = relay_sample(sample_twice, (struct sample){1.25, 21});
    if (r.volts != 2.5 || r.count != 42) return 3;
    return 0;
}

struct pair pair_after_text(const char *text, size_t len, struct pair p) {
    return (struct pair){p.d + (double)len, p.u + (uint32_t)text[0]};
}

int64_t call_text_records(text_records_fn f) {
    return f((struct pair){0.25, 11}, "hey", 3, (struct big){1, 2, 3, 4.5}, "you", 3, (struct words){-6, 7},
             (struct pair){0.5, 9});
}
