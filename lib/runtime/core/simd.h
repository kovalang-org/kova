// Slice sums and the cold paths of native vector checks.

// The halving tree of a float sum: item `i` plus item `i + n/2`, then `i + n/4`, down to
// one, `n` a power of two. `v.sum()` adds a vector's lanes so, and `xs.sum()` of a float
// slice its 8 partial sums, so a loop over `f32x8`s gives `xs.sum()`'s bits. `p` is
// overwritten.
#define KOVA_HALVE_SUM(T, N)                                                                     \
    KOVA_FN T kova_halve_sum_##N(T *p, size_t n) {                                               \
        _Pragma("GCC unroll 8") for (size_t w = n / 2; w > 0; w /= 2)                            \
            _Pragma("GCC unroll 16") for (size_t i = 0; i < w; i++) p[i] += p[i + w];            \
        return p[0];                                                                             \
    }
KOVA_HALVE_SUM(float, f32)
KOVA_HALVE_SUM(double, f64)

// A float sum: 8 partial sums from 0.0, item `i` added to partial `i % 8` in order, then
// joined by the halving tree. The order is written, so it is the same in every build, and
// the partials are vectors of 16 bytes, which every 64-bit target's C compiler keeps in
// registers, 8 times as fast as a sum from left to right, one long chain of additions (one
// of 32 bytes GCC keeps in memory where there is no AVX, as slow as that chain). The items past the last whole run of
// 8 go to their partials one by one.
#define KOVA_SUM_TAIL(T, N)                                                                      \
    KOVA_FN T kova_sum_tail_##N(T *p, const T *items, size_t whole, size_t count) {              \
        for (size_t i = whole; i < count; i++) p[i % 8] += items[i];                             \
        return kova_halve_sum_##N(p, 8);                                                         \
    }
KOVA_SUM_TAIL(float, f32)
KOVA_SUM_TAIL(double, f64)
typedef float kova_sum4_f32 __attribute__((vector_size(16), aligned(4)));
typedef double kova_sum2_f64 __attribute__((vector_size(16), aligned(8)));

KOVA_FN float kova_sum_f32(const float *items, size_t count, const char *at) {
    (void)at;
    kova_sum4_f32 a = {0}, b = {0}, x;
    size_t whole = count - count % 8;
    for (size_t i = 0; i < whole; i += 8) {
        memcpy(&x, items + i, sizeof x);
        a += x;
        memcpy(&x, items + i + 4, sizeof x);
        b += x;
    }
    float p[8];
    memcpy(p, &a, sizeof a);
    memcpy(p + 4, &b, sizeof b);
    return kova_sum_tail_f32(p, items, whole, count);
}

KOVA_FN double kova_sum_f64(const double *items, size_t count, const char *at) {
    (void)at;
    kova_sum2_f64 a = {0}, b = {0}, c = {0}, d = {0}, x;
    size_t whole = count - count % 8;
    for (size_t i = 0; i < whole; i += 8) {
        memcpy(&x, items + i, sizeof x);
        a += x;
        memcpy(&x, items + i + 2, sizeof x);
        b += x;
        memcpy(&x, items + i + 4, sizeof x);
        c += x;
        memcpy(&x, items + i + 6, sizeof x);
        d += x;
    }
    double p[8];
    memcpy(p, &a, sizeof a);
    memcpy(p + 2, &b, sizeof b);
    memcpy(p + 4, &c, sizeof c);
    memcpy(p + 6, &d, sizeof d);
    return kova_sum_tail_f64(p, items, whole, count);
}

KOVA_RT_COLD kova_slice_sum_fail(const char *type, const char *at) {
    char reason[96];
    snprintf(reason, sizeof reason, "integer overflow: the sum of the items doesn't fit %s `%s`", type[0] == 'u' ? "a" : "an", type);
    kova_panic(reason, at);
}

// An integer sum: the exact total, which panics only where `T` doesn't hold it, whatever
// the order of the items. Items narrower than 64 bits are added in 4 sums of 64 bits, `W`,
// a block of 2^31 items at a time, which no block can overflow, then in `TOTAL`, 128 bits:
// a C compiler adds them in vectors, 3 to 4 times as fast as a checked sum, which adds one
// item at a time (GCC 15 and Clang 21).
#define KOVA_SLICE_SUM_INT(T, N, W, TOTAL)                                                       \
    KOVA_FN T kova_sum_##N(const T *items, size_t count, const char *at) {                       \
        TOTAL total = 0;                                                                         \
        for (size_t start = 0; start < count;) {                                                 \
            size_t end = count - start > ((size_t)1 << 31) ? start + ((size_t)1 << 31) : count;  \
            W part[4] = {0};                                                                     \
            size_t i = start;                                                                    \
            for (; end - i >= 4; i += 4)                                                         \
                for (size_t k = 0; k < 4; k++) part[k] += items[i + k];                          \
            for (; i < end; i++) part[0] += items[i];                                            \
            total += (TOTAL)part[0] + part[1] + part[2] + part[3];                               \
            start = end;                                                                         \
        }                                                                                        \
        T r;                                                                                     \
        if (__builtin_add_overflow(total, (TOTAL)0, &r)) kova_slice_sum_fail(#N, at);            \
        return r;                                                                                \
    }
// 64-bit items are added as a checked sum does, which notes an overflow and goes on: as
// fast as one, and where no running total overflowed, it is the total. Where one did, the
// total is added again in `TOTAL`, 128 bits, and decides.
#define KOVA_SLICE_SUM_WIDE(T, N, TOTAL)                                                         \
    KOVA_FN T kova_sum_##N(const T *items, size_t count, const char *at) {                       \
        T t = 0;                                                                                 \
        bool over = false;                                                                       \
        for (size_t i = 0; i < count; i++) over |= __builtin_add_overflow(t, items[i], &t);      \
        if (!over) return t;                                                                     \
        TOTAL total = 0;                                                                         \
        for (size_t i = 0; i < count; i++) total += items[i];                                    \
        if (__builtin_add_overflow(total, (TOTAL)0, &t)) kova_slice_sum_fail(#N, at);            \
        return t;                                                                                \
    }
KOVA_SLICE_SUM_INT(uint8_t, u8, uint64_t, unsigned __int128)
KOVA_SLICE_SUM_INT(uint16_t, u16, uint64_t, unsigned __int128)
KOVA_SLICE_SUM_INT(uint32_t, u32, uint64_t, unsigned __int128)
KOVA_SLICE_SUM_WIDE(uint64_t, u64, unsigned __int128)
KOVA_SLICE_SUM_WIDE(size_t, usize, unsigned __int128)
KOVA_SLICE_SUM_INT(int8_t, i8, int64_t, __int128)
KOVA_SLICE_SUM_INT(int16_t, i16, int64_t, __int128)
KOVA_SLICE_SUM_INT(int32_t, i32, int64_t, __int128)
KOVA_SLICE_SUM_WIDE(int64_t, i64, __int128)
KOVA_SLICE_SUM_WIDE(ptrdiff_t, isize, __int128)

// Given fewer items than a vector's, the fix is the padded load or the partial store; given
// more, a slice of a vector's items.
KOVA_RT_COLD kova_load_fail(const char *type, size_t lanes, size_t n, const char *at) {
    char reason[256];
    if (n < lanes) snprintf(reason, sizeof reason, "`%s.load` takes a slice of exactly %zu items, and is given %zu: the last items, fewer than %zu, are read with `%s.load_padded(rest, fill)`", type, lanes, n, lanes, type);
    else snprintf(reason, sizeof reason, "`%s.load` takes a slice of exactly %zu items, and is given %zu: load %zu of them, `%s.load(xs[i..<(i + %zu)])`", type, lanes, n, lanes, type, lanes);
    kova_panic(reason, at);
}

KOVA_RT_COLD kova_store_fail(size_t lanes, size_t n, const char *at) {
    char reason[256];
    if (n < lanes) snprintf(reason, sizeof reason, "`store` writes exactly %zu items, and is given a slice of %zu: the last items, fewer than %zu, are written with `store_partial(mut rest)`", lanes, n, lanes);
    else snprintf(reason, sizeof reason, "`store` writes exactly %zu items, and is given a slice of %zu: store to %zu of them, `store(mut ys[i..<(i + %zu)])`", lanes, n, lanes, lanes);
    kova_panic(reason, at);
}

KOVA_RT_COLD kova_padded_fail(const char *type, size_t lanes, size_t n, const char *at) {
    char reason[256];
    snprintf(reason, sizeof reason, "`%s.load_padded` takes a slice of at most %zu items, and is given %zu: a whole vector's items are read with `%s.load(xs[i..<(i + %zu)])`", type, lanes, n, type, lanes);
    kova_panic(reason, at);
}

KOVA_RT_COLD kova_partial_fail(size_t lanes, size_t n, const char *at) {
    char reason[256];
    snprintf(reason, sizeof reason, "`store_partial` writes at most %zu items, and is given a slice of %zu: a whole vector is written with `store(mut ys[i..<(i + %zu)])`", lanes, n, lanes);
    kova_panic(reason, at);
}

KOVA_RT_COLD kova_lanes_below_fail(const char *type, size_t lanes, size_t n, const char *at) {
    char reason[160];
    snprintf(reason, sizeof reason, "`%s.lanes_below` takes a count of at most %zu lanes, and is given %zu", type, lanes, n);
    kova_panic(reason, at);
}

KOVA_RT_COLD kova_shift_fail(const char *at) { kova_panic("shift amount out of range", at); }

KOVA_RT_COLD kova_sum_fail(const char *type, const char *lane, const char *at) {
    char reason[160];
    snprintf(reason, sizeof reason, "integer overflow: the sum of the lanes of `%s` doesn't fit %s `%s`", type, lane[0] == 'u' ? "a" : "an", lane);
    kova_panic(reason, at);
}
