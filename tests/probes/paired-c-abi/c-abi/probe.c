#include "c.h"
#include <dirent.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct is make_is(int64_t i, double f) { return (struct is){i, f}; }
struct si make_si(double f, int64_t i) { return (struct si){f, i}; }

struct wide spill(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g,
                  double h, double i, double j, double k, double l, double m, double n, double o,
                  float p, double q, struct is r, struct si s) {
    return (struct wide){a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g + r.i,
                         h + 2*i + 3*j + 4*k + 5*l + 6*m + 7*n + 8*o + 9*p + 10*q + r.f + s.f,
                         s.i};
}

int mixed_args(struct is r, struct si s) {
    return r.i == 7 && r.f == 8.5 && s.f == 9.5 && s.i == 10;
}

int spill_gpr(long a, long b, long c, long d, long e, long f, struct is r, double next) {
    return a == 1 && b == 2 && c == 3 && d == 4 && e == 5 && f == 6 && r.i == 7 && r.f == 8.5 && next == 9.5;
}

int spill_sse(double a, double b, double c, double d, double e, double f, double g, double h,
              struct si r, long next) {
    return a == 1 && b == 2 && c == 3 && d == 4 && e == 5 && f == 6 && g == 7 && h == 8 && r.f == 9.5 && r.i == 10 && next == 11;
}

static unsigned constructs;
__attribute__((constructor)) static void started(void) {
#ifdef __linux__
    DIR *dir = opendir("/proc/self/fd");
#else
    DIR *dir = opendir("/dev/fd");
#endif
    if (!dir) abort();
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        char *end;
        long fd = strtol(entry->d_name, &end, 10);
        if (*end == 0 && fd > 2 && fd != dirfd(dir) && fd != 87) {
#ifdef F_GETPATH
            char path[1024] = "";
            fcntl((int)fd, F_GETPATH, path);
            fprintf(stderr, "unexpected fd at C constructor entry: %ld (%s)\n", fd, path);
#else
            fprintf(stderr, "unexpected fd at C constructor entry: %ld\n", fd);
#endif
            abort();
        }
    }
    closedir(dir);
    ++constructs;
    puts("passing tests suppress program C stdout, including constructors");
}

void *construct(void) {
    int *p = malloc(sizeof(*p));
    if (!p) abort();
    *p = 41;
    return p;
}
void *absent(void) { return NULL; }
int takes(const void *p, const char *text, const void *q) {
    return constructs == 1 && p && !q && *(const int *)p == 41 && strcmp(text, "C bytes") == 0 && getchar() == EOF;
}
void dispose(void *p) { free(p); }
int hidden_symbol(void) { return 29; }

#include <stdarg.h>

double va_mix(int pairs, ...) {
    va_list ap;
    va_start(ap, pairs);
    double sum = 0;
    for (int i = 0; i < pairs; i++) {
        int value = va_arg(ap, int);
        double weight = va_arg(ap, double);
        sum += (i + 1) * (value + weight);
    }
    sum += va_arg(ap, int); /* promoted bool */
    va_end(ap);
    return sum;
}

int32_t callback_roundtrip(int32_t (*cb)(int32_t)) {
#ifdef __x86_64__
    /* The native caller's reserved register is not an invariant across C. */
    __asm__ volatile("xor %%r15d, %%r15d" ::: "r15");
#endif
    return cb(41);
}

uint32_t packed_change(uint32_t *p) {
    if ((uintptr_t)p % _Alignof(uint32_t) != 0) abort();
    uint32_t old = *p;
    *p = 29;
    return old;
}

uint32_t packed_read(struct packed_arg p) { return p.tag + p.word; }

struct ProbeBox;
struct ProbePair { double f; uint32_t n; };
extern struct ProbeBox *abi_new_box(uint32_t);
extern uint32_t abi_take_box(struct ProbeBox *);
extern size_t abi_text(const char *, size_t);
extern void abi_mut_items(uint32_t *, size_t);
extern struct ProbePair abi_pair(struct ProbePair);

int call_converted(int null_nonempty) {
    if (null_nonempty) return (int)abi_text(NULL, 1);
    uint32_t items[] = { 20, 2 };
    abi_mut_items(items, 2);
    struct ProbePair pair = abi_pair((struct ProbePair){ 9.5, 21 });
    return abi_text("kova", 4) == 4 && abi_text(NULL, 0) == 0 &&
        items[0] == 22 && items[1] == 2 && abi_take_box(abi_new_box(42)) == 42 &&
        pair.f == 10.5 && pair.n == 42;
}

#define PRECISE 0x1.0000000000000002p+0L
struct abi_cross abi_cross_make(void) { return (struct abi_cross){ .bytes = {31}, .value = 0x123 }; }
struct abi_mixed abi_mixed_make(void) { return (struct abi_mixed){ .bytes = {13}, .value = 5, .fraction = -2.25 }; }
struct abi_packed abi_packed_make(void) { return (struct abi_packed){ .tag = 23, .word = 0xabcdef12 }; }
struct abi_wide abi_wide_make(void) { return (struct abi_wide){ .flag = 6, .word = 43, .value = PRECISE }; }
struct abi_fp80 abi_fp80_make(void) { return (struct abi_fp80){ .value = PRECISE }; }

bool abi_cross_ok(struct abi_cross v) { return v.bytes[0] == 31 && v.value == 0x123; }
bool abi_mixed_ok(struct abi_mixed v) { return v.bytes[0] == 13 && v.value == 5 && v.fraction == -2.25; }
bool abi_packed_ok(struct abi_packed v) { return v.tag == 23 && v.word == 0xabcdef12; }
bool abi_wide_ok(struct abi_wide v) { return v.flag == 6 && v.word == 43 && v.value == PRECISE; }
bool abi_fp80_ok(struct abi_fp80 v) { return v.value == PRECISE; }

// The same fixtures exercise the C compiler's argument and result paths in both directions.
#define ABI_ROUNDTRIP(name) \
    struct abi_##name abi_##name##_echo(struct abi_##name v) { return v; } \
    bool abi_##name##_in(struct abi_##name (*back)(struct abi_##name)) { \
        return abi_##name##_ok(back(abi_##name##_make())); \
    }
ABI_ROUNDTRIP(cross)
ABI_ROUNDTRIP(mixed)
ABI_ROUNDTRIP(packed)
ABI_ROUNDTRIP(wide)
#undef ABI_ROUNDTRIP

struct abi_fp80 abi_fp80_echo(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f, uint64_t g, struct abi_fp80 v, uint64_t h) {
    return a + b + c + d + e + f + g == 28 && h == 42 ? v : (struct abi_fp80){0};
}
bool abi_fp80_in(struct abi_fp80 (*back)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, struct abi_fp80, uint64_t)) {
    for (int i = 0; i < 12; ++i) {
        if (!abi_fp80_ok(back(1, 2, 3, 4, 5, 6, 7, abi_fp80_make(), 42))) return false;
    }
    return true;
}

struct abi_zero_width abi_zero_width_shift(struct abi_zero_width v) {
    return (struct abi_zero_width){v.first + 0.5f, v.second - 0.5f};
}
bool abi_zero_width_in(struct abi_zero_width (*back)(struct abi_zero_width)) {
    struct abi_zero_width v = back((struct abi_zero_width){1.25f, -2.5f});
    return v.first == 2.5f && v.second == -5.0f;
}

struct abi_packed_fp80 abi_packed_fp80_make(void) { return (struct abi_packed_fp80){PRECISE}; }
bool abi_packed_fp80_ok(struct abi_packed_fp80 v) { return v.value == PRECISE; }
struct abi_packed_fp80 abi_packed_fp80_echo(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f, uint64_t g, struct abi_packed_fp80 v, uint64_t h) {
    return a + b + c + d + e + f + g == 28 && h == 42 ? v : (struct abi_packed_fp80){0};
}
bool abi_packed_fp80_in(struct abi_packed_fp80 (*back)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, struct abi_packed_fp80, uint64_t)) {
    return abi_packed_fp80_ok(back(1, 2, 3, 4, 5, 6, 7, abi_packed_fp80_make(), 42));
}

int32_t stack_narrow(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, int64_t h,
                     double d0, double d1, double d2, double d3, double d4, double d5, double d6, double d7,
                     int8_t s0, float f0, int16_t s1, float f1, int8_t s2) {
    return a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g + 8*h == 204 &&
        d0 + 2*d1 + 3*d2 + 4*d3 + 5*d4 + 6*d5 + 7*d6 + 8*d7 == 102 &&
        s0 == -3 && f0 == 1.5f && s1 == -300 && f1 == -2.25f && s2 == 7;
}
int32_t stack_narrow_in(int32_t (*back)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
                                        double, double, double, double, double, double, double, double,
                                        int8_t, float, int16_t, float, int8_t)) {
    return back(1, 2, 3, 4, 5, 6, 7, 8, 0.5, 1, 1.5, 2, 2.5, 3, 3.5, 4, -3, 1.5f, -300, -2.25f, 7);
}
