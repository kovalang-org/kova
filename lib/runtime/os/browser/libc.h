// The functions of C that the runtime, `std`'s C and generated code call, for a program that links no C
// library: `os/browser/libc/` declares them, and `os/browser/heap.h` is their heap. A program with C of its own
// has Emscripten's for all of this.

#include <math.h>
#include <stdarg.h>

// ── Bytes ───────────────────────────────────────────────────────────────────────────────────
int memcmp(const void *a, const void *b, size_t n) {
    return kova_compare(a, b, n, 1);
}

int bcmp(const void *a, const void *b, size_t n) {
    return kova_compare(a, b, n, 0);
}

KOVA_MOVE_FN void *memmove(void *to, const void *from, size_t n) {
    if (!kova_move_fast(to, from, n)) kova_move(to, from, n);
    return to;
}

// Without `restrict`, as `object.c`'s, whose reason holds here.
KOVA_MOVE_FN void *memcpy(void *to, const void *from, size_t n) {
    if (!kova_move_fast(to, from, n)) kova_move(to, from, n);
    return to;
}

KOVA_FILL_FN void *memset(void *to, int byte, size_t n) {
    kova_fill(to, (uint8_t)byte, n);
    return to;
}

void *memchr(const void *p, int byte, size_t n) {
    const size_t i = kova_find_byte(p, n, (uint8_t)byte);
    return i == n ? NULL : (uint8_t *)p + i;
}

__attribute__((no_builtin)) size_t strlen(const char *s) {
    const char *end = s;
    while (*end != 0) end++;
    return (size_t)(end - s);
}

int strcmp(const char *a, const char *b) {
    while (*a != 0 && *a == *b) a++, b++;
    return *(const unsigned char *)a - *(const unsigned char *)b;
}

char *strchr(const char *s, int c) {
    for (;; s++) {
        if (*s == (char)c) return (char *)s;
        if (*s == 0) return NULL;
    }
}

// ── Numbers from text ───────────────────────────────────────────────────────────────────────
// Decimal digits alone, as the runtime's callers give; too many give the largest.
unsigned long long strtoull(const char *restrict s, char **restrict end, int base) {
    (void)base;
    unsigned long long v = 0;
    for (; *s >= '0' && *s <= '9'; s++)
        if (__builtin_mul_overflow(v, 10, &v) || __builtin_add_overflow(v, *s - '0', &v)) v = UINT64_MAX;
    if (end != NULL) *end = (char *)s;
    return v;
}

int atoi(const char *s) {
    const bool minus = *s == '-';
    const int v = (int)strtoull(s + (*s == '-' || *s == '+'), NULL, 10);
    return minus ? -v : v;
}

// ── Text ────────────────────────────────────────────────────────────────────────────────────
// Where `snprintf` or `fprintf` writes: to `at` until `end`, whose bytes then go to the console, or nowhere.
struct kova_print {
    char *start, *at, *end;
    size_t count;
    int32_t stream; // 0 for none
};

static void kova_print_flush(struct kova_print *o) {
    kova_js_write(o->stream, o->start, (size_t)(o->at - o->start));
    o->at = o->start;
}

static void kova_print_put(struct kova_print *o, const char *s, size_t n) {
    o->count += n;
    while (n != 0) {
        size_t piece = (size_t)(o->end - o->at);
        if (piece == 0) {
            if (o->stream == 0) return;
            kova_print_flush(o);
            continue;
        }
        if (piece > n) piece = n;
        memcpy(o->at, s, piece);
        o->at += piece;
        s += piece;
        n -= piece;
    }
}

static void kova_print_fill(struct kova_print *o, char c, int n) {
    for (; n > 0; n--) kova_print_put(o, &c, 1);
}

// The exact decimal digits of a finite double: `digits[0]` is 0, room for a carry, and the point comes before
// `digits[KOVA_DIGITS_POINT]`. In limbs of nine digits, 2^1024 has 35 before the point, and 2^-1074 120 after.
#define KOVA_DIGITS_WHOLE 35
#define KOVA_DIGITS_LIMBS (KOVA_DIGITS_WHOLE + 120)
#define KOVA_DIGITS_POINT (1 + 9 * KOVA_DIGITS_WHOLE)
#define KOVA_DIGITS (1 + 9 * KOVA_DIGITS_LIMBS)
static void kova_print_digits(char digits[KOVA_DIGITS], double v) {
    uint32_t limbs[KOVA_DIGITS_LIMBS] = {0};
    uint64_t bits;
    memcpy(&bits, &v, 8);
    const int biased = (int)(bits >> 52 & 0x7ff);
    uint64_t m = (bits & ((UINT64_C(1) << 52) - 1)) | (uint64_t)(biased != 0) << 52;
    int e = (biased != 0 ? biased : 1) - 1075;
    // The limbs from `first` before `last` may be other than 0.
    int first = KOVA_DIGITS_WHOLE, last = KOVA_DIGITS_WHOLE;
    for (; m != 0; m /= 1000000000) limbs[--first] = (uint32_t)(m % 1000000000);
    while (e > 0) {
        const int by = e < 29 ? e : 29;
        uint64_t carry = 0;
        for (int i = last - 1; i >= first; i--) {
            carry += (uint64_t)limbs[i] << by;
            limbs[i] = (uint32_t)(carry % 1000000000);
            carry /= 1000000000;
        }
        if (carry != 0) limbs[--first] = (uint32_t)carry;
        e -= by;
    }
    // A billion halves nine times.
    while (e < 0) {
        const int by = -e < 9 ? -e : 9;
        uint32_t rest = 0;
        for (int i = first; i < last; i++) {
            const uint32_t limb = limbs[i];
            limbs[i] = (limb >> by) + rest;
            rest = (1000000000u >> by) * (limb & ((1u << by) - 1));
        }
        if (rest != 0) limbs[last++] = rest;
        if (first < last && limbs[first] == 0) first++;
        e += by;
    }
    memset(digits, 0, KOVA_DIGITS);
    for (int i = first; i < last; i++) {
        uint32_t limb = limbs[i];
        for (int k = 9; k > 0; k--, limb /= 10) digits[9 * i + k] = (char)(limb % 10);
    }
}

// `%.*f` and `%.*e` of a finite number, to the nearest, a tie to the even digit.
static void kova_print_double(struct kova_print *o, double v, int places, bool exponent, int width) {
    char digits[KOVA_DIGITS];
    kova_print_digits(digits, v);
    int first = 1;
    while (first < KOVA_DIGITS && digits[first] == 0) first++;
    const bool zero = first == KOVA_DIGITS;
    if (zero || (!exponent && first > KOVA_DIGITS_POINT - 1)) first = KOVA_DIGITS_POINT - 1;
    // What is after the last place written.
    int end = (exponent ? first + 1 : KOVA_DIGITS_POINT) + places;
    if (end < KOVA_DIGITS) {
        bool more = digits[end] > 5;
        if (digits[end] == 5) {
            more = digits[end - 1] % 2 != 0;
            for (int i = end + 1; i < KOVA_DIGITS && !more; i++) more = digits[i] != 0;
        }
        if (more) {
            int i = end - 1;
            for (; digits[i] == 9; i--) digits[i] = 0;
            digits[i]++;
            if (i < first) {
                first = i;
                if (exponent) end--;
            }
        }
    }
    int x = zero ? 0 : KOVA_DIGITS_POINT - 1 - first;
    const int point = exponent ? first + 1 : KOVA_DIGITS_POINT;
    char tail[5] = {'e', x < 0 ? '-' : '+'};
    if (x < 0) x = -x;
    int tail_size = 0;
    if (exponent) {
        tail_size = 2;
        if (x >= 100) tail[tail_size++] = (char)('0' + x / 100);
        tail[tail_size++] = (char)('0' + x / 10 % 10);
        tail[tail_size++] = (char)('0' + x % 10);
    }
    const bool minus = __builtin_signbit(v) != 0;
    kova_print_fill(o, ' ', width - (minus + end - first + (places > 0) + tail_size));
    if (minus) kova_print_put(o, "-", 1);
    for (int i = first; i < end; i++) {
        if (i == point) kova_print_put(o, ".", 1);
        const char c = (char)('0' + (i < KOVA_DIGITS ? digits[i] : 0));
        kova_print_put(o, &c, 1);
    }
    kova_print_put(o, tail, (size_t)tail_size);
}

static void kova_print_format(struct kova_print *o, const char *f, va_list args) {
    for (;;) {
        const char *percent = f;
        while (*percent != 0 && *percent != '%') percent++;
        kova_print_put(o, f, (size_t)(percent - f));
        if (*percent == 0) return;
        f = percent + 1;
        bool left = false, zeros = false, alternate = false;
        for (;; f++) {
            if (*f == '-') left = true;
            else if (*f == '0') zeros = true;
            else if (*f == '#') alternate = true;
            else break;
        }
        int width = 0, places = -1;
        for (; *f >= '0' && *f <= '9'; f++) width = 10 * width + *f - '0';
        if (*f == '.') {
            places = 0;
            f++;
            if (*f == '*') {
                places = va_arg(args, int);
                f++;
            }
            for (; *f >= '0' && *f <= '9'; f++) places = 10 * places + *f - '0';
        }
        // `z`, `l` and none are of 32 bits.
        bool wide = false;
        while (*f == 'l' || *f == 'z') {
            wide = f[0] == 'l' && f[-1] == 'l';
            f++;
        }
        char buf[24], *p = buf + sizeof buf;
        const char *text = p, *sign = "";
        size_t n = 0;
        switch (*f++) {
        case 's':
            text = va_arg(args, const char *);
            if (places < 0) n = strlen(text);
            else while (n < (size_t)places && text[n] != 0) n++;
            zeros = false;
            break;
        case 'c':
            *--p = (char)va_arg(args, int);
            text = p;
            n = 1;
            zeros = false;
            break;
        case '%':
            text = "%";
            n = 1;
            break;
        case 'e':
        case 'f':
            kova_print_double(o, va_arg(args, double), places < 0 ? 6 : places, f[-1] == 'e', width);
            continue;
        case 'd': {
            const int64_t v = wide ? va_arg(args, long long) : va_arg(args, int);
            uint64_t left_over = v < 0 ? 0 - (uint64_t)v : (uint64_t)v;
            if (v < 0) sign = "-";
            do *--p = (char)('0' + left_over % 10);
            while ((left_over /= 10) != 0);
            text = p;
            n = (size_t)(buf + sizeof buf - p);
            break;
        }
        case 'p':
            alternate = true; // Its bits are an `unsigned`'s.
            __attribute__((fallthrough));
        case 'u':
        case 'x': {
            uint64_t v = wide ? va_arg(args, unsigned long long) : va_arg(args, unsigned);
            const uint32_t base = f[-1] == 'u' ? 10 : 16;
            if (alternate && v != 0) sign = "0x";
            do *--p = "0123456789abcdef"[v % base];
            while ((v /= base) != 0);
            text = p;
            n = (size_t)(buf + sizeof buf - p);
            break;
        }
        default:
            // A conversion that nothing here asks for.
            __builtin_trap();
        }
        const size_t signs = strlen(sign);
        const int pad = width - (int)(signs + n);
        if (!left && !zeros) kova_print_fill(o, ' ', pad);
        kova_print_put(o, sign, signs);
        if (!left && zeros) kova_print_fill(o, '0', pad);
        kova_print_put(o, text, n);
        if (left) kova_print_fill(o, ' ', pad);
    }
}

int vsnprintf(char *restrict to, size_t size, const char *restrict format, va_list args) {
    struct kova_print o = {to, to, size == 0 ? to : to + size - 1, 0, 0};
    kova_print_format(&o, format, args);
    if (size != 0) *o.at = 0;
    return (int)o.count;
}

int snprintf(char *restrict to, size_t size, const char *restrict format, ...) {
    va_list args;
    va_start(args, format);
    const int n = vsnprintf(to, size, format, args);
    va_end(args);
    return n;
}

static int kova_print_to(int32_t stream, const char *format, va_list args) {
    char buf[256];
    struct kova_print o = {buf, buf, buf + sizeof buf, 0, stream};
    kova_print_format(&o, format, args);
    if (o.at != o.start) kova_print_flush(&o);
    return (int)o.count;
}

int fprintf(FILE *restrict to, const char *restrict format, ...) {
    va_list args;
    va_start(args, format);
    const int n = kova_print_to((int32_t)(uintptr_t)to, format, args);
    va_end(args);
    return n;
}

int printf(const char *restrict format, ...) {
    va_list args;
    va_start(args, format);
    const int n = kova_print_to(KOVA_JS_OUTPUT, format, args);
    va_end(args);
    return n;
}

// ── Order ───────────────────────────────────────────────────────────────────────────────────
// A heap sort: its time is the same for every order, and it needs no memory.
static void kova_sort_swap(uint8_t *a, uint8_t *b, size_t size) {
    for (size_t i = 0; i < size; i++) {
        const uint8_t t = a[i];
        a[i] = b[i];
        b[i] = t;
    }
}

void qsort(void *items, size_t count, size_t size, int (*order)(const void *, const void *)) {
    uint8_t *const at = items;
    for (size_t start = count / 2, end = count; end > 1;) {
        if (start > 0) start--;
        else kova_sort_swap(at, at + --end * size, size);
        for (size_t i = start, child; (child = 2 * i + 1) < end; i = child) {
            if (child + 1 < end && order(at + child * size, at + (child + 1) * size) < 0) child++;
            if (order(at + i * size, at + child * size) >= 0) break;
            kova_sort_swap(at + i * size, at + child * size, size);
        }
    }
}

// ── Numbers ─────────────────────────────────────────────────────────────────────────────────
// Generated code calls these by name. An instruction each; `round` has none, but this sum rounds to the whole
// number `round` gives: a half less the smallest step below it never carries a smaller fraction over.
double floor(double x) { return __builtin_floor(x); }
float floorf(float x) { return __builtin_floorf(x); }
double ceil(double x) { return __builtin_ceil(x); }
float ceilf(float x) { return __builtin_ceilf(x); }
double trunc(double x) { return __builtin_trunc(x); }
float truncf(float x) { return __builtin_truncf(x); }
double rint(double x) { return __builtin_rint(x); }
float rintf(float x) { return __builtin_rintf(x); }
double round(double x) { return __builtin_trunc(x + __builtin_copysign(0x1.fffffffffffffp-2, x)); }
float roundf(float x) { return __builtin_truncf(x + __builtin_copysignf(0x1.fffffep-2f, x)); }

// The significand of a finite `x` other than 0, its first bit the 53rd, whose unit is `2^*exponent`.
static uint64_t kova_fma_part(double x, int *exponent) {
    uint64_t m;
    memcpy(&m, &x, 8);
    int e = (int)(m >> 52 & 0x7ff);
    m &= (UINT64_C(1) << 52) - 1;
    if (e != 0) {
        m |= UINT64_C(1) << 52;
    } else {
        const int up = __builtin_clzll(m) - 11;
        m <<= up;
        e = 1 - up;
    }
    *exponent = e - 1075;
    return m;
}

// `x * y + z`, rounded once: the sum in 128 bits, whose last stands for all that lie below it.
double fma(double x, double y, double z) {
    if (x == 0 || y == 0 || !isfinite(x) || !isfinite(y)) return x * y + z;
    if (!isfinite(z)) return z;
    if (z == 0) return x * y;
    int ex, ey, eb;
    unsigned __int128 a = (unsigned __int128)kova_fma_part(x, &ex) * kova_fma_part(y, &ey) << 20;
    unsigned __int128 b = (unsigned __int128)kova_fma_part(z, &eb) << 72;
    int e = ex + ey - 20;
    eb -= 72;
    bool minus = (__builtin_signbit(x) != 0) != (__builtin_signbit(y) != 0), other = __builtin_signbit(z) != 0;
    if (e < eb) {
        const unsigned __int128 t = a;
        a = b;
        b = t;
        const int et = e;
        e = eb;
        eb = et;
        const bool sign = minus;
        minus = other;
        other = sign;
    }
    // Nothing is lost while the two could nearly cancel: 20 bits or more are 0.
    const int by = e - eb;
    if (by > 126) b = 1;
    else if (by > 0) b = b >> by | (b << (128 - by) != 0);
    if (minus == other) {
        a += b;
    } else if (a >= b) {
        a -= b;
    } else {
        a = b - a;
        minus = other;
    }
    if (a == 0) return 0;
    const uint64_t high = (uint64_t)(a >> 64);
    const int up = high != 0 ? __builtin_clzll(high) : 64 + __builtin_clzll((uint64_t)a);
    a <<= up;
    // The first bit's exponent; below the least of a normal number, fewer bits are kept.
    const int first = e + 127 - up;
    uint64_t bits = minus ? UINT64_C(1) << 63 : 0;
    const int kept = first >= -1022 ? 53 : 53 + first + 1022;
    if (first > 1023) {
        bits |= UINT64_C(0x7ff) << 52;
    } else if (kept >= 0) {
        a = a >> 1 | (a & 1);
        const unsigned __int128 half = (unsigned __int128)1 << (126 - kept), rest = a & (2 * half - 1);
        uint64_t m = (uint64_t)(a >> (127 - kept));
        m += rest > half || (rest == half && (m & 1) != 0);
        // The first bit adds 1 to the exponent, and so does a carry out of the others.
        bits += m + (first >= -1022 ? (uint64_t)(first + 1022) << 52 : 0);
    }
    double r;
    memcpy(&r, &bits, 8);
    return r;
}

// The product is exact in a double. A sum that isn't goes to the neighbour whose last bit is 1, so that the
// float rounds as from the exact one.
float fmaf(float x, float y, float z) {
    const double p = (double)x * y, s = p + z, back = s - p, lost = (p - (s - back)) + (z - back);
    if (!(lost < 0 || lost > 0)) return (float)s;
    uint64_t bits;
    memcpy(&bits, &s, 8);
    if ((bits & 1) == 0) bits += (lost > 0) == (s > 0) ? 1 : UINT64_MAX;
    double odd;
    memcpy(&odd, &bits, 8);
    return (float)odd;
}

// The rest of a division that no instruction gives, exact, as C's. Eleven bits of the quotient a turn.
static double kova_fmod(double a, double b) {
    const uint64_t one = UINT64_C(1) << 52, minus = UINT64_C(1) << 63;
    uint64_t x, y;
    memcpy(&x, &a, 8);
    memcpy(&y, &b, 8);
    const uint64_t sign = x & minus;
    x &= ~minus;
    y &= ~minus;
    if (y == 0 || x >= UINT64_C(0x7ff) << 52 || y > UINT64_C(0x7ff) << 52) return (a * b) / (a * b);
    if (x < y) return a;
    // Each number's whole part of a power of two: with 1 for the exponent of 0, whose numbers lack the bit.
    int ex = (int)(x >> 52), ey = (int)(y >> 52);
    x = (x & (one - 1)) | (ex != 0 ? one : 0);
    y = (y & (one - 1)) | (ey != 0 ? one : 0);
    ex += ex == 0;
    ey += ey == 0;
    x %= y;
    for (int left = ex - ey; left > 0 && x != 0; left -= 11) x = (x << (left < 11 ? left : 11)) % y;
    if (x != 0) {
        // Up to the bit the format leaves out, or as far as the exponent allows.
        int up = __builtin_clzll(x) - 11;
        if (up >= ey) x <<= ey - 1;
        else x = ((x << up) & (one - 1)) | (uint64_t)(ey - up) << 52;
    }
    x |= sign;
    memcpy(&a, &x, 8);
    return a;
}

double fmod(double a, double b) {
    return kova_fmod(a, b);
}

// The rest of two floats is a float, so the double's is exact. Not by `fmod`, whose call on floats Clang makes one
// of this function.
float fmodf(float a, float b) {
    return (float)kova_fmod(a, b);
}

// What Clang calls for 128 bits.
typedef __int128 kova_i128;
typedef unsigned __int128 kova_u128;
union kova_halves {
    kova_u128 all;
    uint64_t half[2];
};

kova_i128 __multi3(kova_i128 a, kova_i128 b) {
    const union kova_halves x = {.all = (kova_u128)a}, y = {.all = (kova_u128)b};
    const uint64_t a0 = (uint32_t)x.half[0], a1 = x.half[0] >> 32, b0 = (uint32_t)y.half[0], b1 = y.half[0] >> 32;
    const uint64_t low = a0 * b0, cross = a1 * b0 + (low >> 32), mid = a0 * b1 + (uint32_t)cross;
    const union kova_halves r = {.half = {mid << 32 | (uint32_t)low, a1 * b1 + (cross >> 32) + (mid >> 32) +
                                                                       x.half[0] * y.half[1] + x.half[1] * y.half[0]}};
    return (kova_i128)r.all;
}

kova_i128 __ashlti3(kova_i128 a, int by) {
    union kova_halves r = {.all = (kova_u128)a};
    if (by >= 64) r.half[1] = r.half[0] << (by - 64), r.half[0] = 0;
    else if (by != 0) r.half[1] = r.half[1] << by | r.half[0] >> (64 - by), r.half[0] <<= by;
    return (kova_i128)r.all;
}

kova_i128 __lshrti3(kova_i128 a, int by) {
    union kova_halves r = {.all = (kova_u128)a};
    if (by >= 64) r.half[0] = r.half[1] >> (by - 64), r.half[1] = 0;
    else if (by != 0) r.half[0] = r.half[0] >> by | r.half[1] << (64 - by), r.half[1] >>= by;
    return (kova_i128)r.all;
}

kova_i128 __ashrti3(kova_i128 a, int by) {
    union kova_halves r = {.all = (kova_u128)a};
    const int64_t high = (int64_t)r.half[1];
    if (by >= 64) r.half[0] = (uint64_t)(high >> (by - 64)), r.half[1] = (uint64_t)(high >> 63);
    else if (by != 0) r.half[0] = r.half[0] >> by | r.half[1] << (64 - by), r.half[1] = (uint64_t)(high >> by);
    return (kova_i128)r.all;
}

// `high` and `low` by `d`, above `high`: the quotient, and the rest into `*rest`. Knuth's algorithm D, with digits
// of 32 bits.
static uint64_t kova_divide_wide(uint64_t high, uint64_t low, uint64_t d, uint64_t *rest) {
    const int by = __builtin_clzll(d);
    d <<= by;
    if (by != 0) high = high << by | low >> (64 - by), low <<= by;
    const uint64_t d1 = d >> 32, d0 = (uint32_t)d;
    uint64_t q[2];
    for (int i = 0; i < 2; i++) {
        const uint64_t next = i == 0 ? low >> 32 : (uint32_t)low;
        uint64_t digit = high / d1, left = high % d1;
        while (digit >> 32 != 0 || digit * d0 > (left << 32 | next)) {
            digit--;
            left += d1;
            if (left >> 32 != 0) break;
        }
        high = (high << 32 | next) - digit * d;
        q[i] = digit;
    }
    *rest = high >> by;
    return q[0] << 32 | q[1];
}

static kova_u128 kova_divide(kova_u128 a, kova_u128 b, kova_u128 *rest) {
    const union kova_halves x = {.all = a}, y = {.all = b};
    union kova_halves q = {.all = 0}, r = {.all = 0};
    if (y.half[1] == 0) {
        q.half[1] = x.half[1] / y.half[0];
        q.half[0] = kova_divide_wide(x.half[1] % y.half[0], x.half[0], y.half[0], &r.half[0]);
    } else {
        // The quotient has 64 bits at most: one at a time, from the first that can be set.
        r.all = a;
        if (a >= b) {
            for (int by = __builtin_clzll(y.half[1]) - __builtin_clzll(x.half[1]); by >= 0; by--) {
                const kova_u128 part = b << by;
                if (r.all >= part) r.all -= part, q.half[0] |= UINT64_C(1) << by;
            }
        }
    }
    *rest = r.all;
    return q.all;
}

kova_u128 __udivti3(kova_u128 a, kova_u128 b) {
    kova_u128 rest;
    return kova_divide(a, b, &rest);
}

kova_u128 __umodti3(kova_u128 a, kova_u128 b) {
    kova_u128 rest;
    kova_divide(a, b, &rest);
    return rest;
}

kova_i128 __divti3(kova_i128 a, kova_i128 b) {
    kova_u128 rest;
    const kova_u128 q = kova_divide(a < 0 ? 0 - (kova_u128)a : (kova_u128)a, b < 0 ? 0 - (kova_u128)b : (kova_u128)b, &rest);
    return (kova_i128)((a < 0) != (b < 0) ? 0 - q : q);
}

kova_i128 __modti3(kova_i128 a, kova_i128 b) {
    kova_u128 rest;
    kova_divide(a < 0 ? 0 - (kova_u128)a : (kova_u128)a, b < 0 ? 0 - (kova_u128)b : (kova_u128)b, &rest);
    return (kova_i128)(a < 0 ? 0 - rest : rest);
}

// A check of a vendored library's own that failed.
void exit(int status) {
    (void)status;
    kova_panic("a check in C code failed", kova_caller);
}
