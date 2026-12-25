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
// Items may have only byte alignment, as those of a packed C array.
#define KOVA_SUM_TAIL(T, N)                                                                      \
    typedef T kova_sum_item_##N __attribute__((aligned(1)));                                     \
    KOVA_FN T kova_sum_tail_##N(T *p, const kova_sum_item_##N *items, size_t whole, size_t count) { \
        for (size_t i = whole; i < count; i++) p[i % 8] += items[i];                             \
        return kova_halve_sum_##N(p, 8);                                                         \
    }
KOVA_SUM_TAIL(float, f32)
KOVA_SUM_TAIL(double, f64)
typedef float kova_sum4_f32 __attribute__((vector_size(16), aligned(4)));
typedef double kova_sum2_f64 __attribute__((vector_size(16), aligned(8)));

KOVA_FN float kova_sum_f32(const void *data, size_t count, const char *at) {
    (void)at;
    const kova_sum_item_f32 *items = data;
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

KOVA_FN double kova_sum_f64(const void *data, size_t count, const char *at) {
    (void)at;
    const kova_sum_item_f64 *items = data;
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
// A packed C array may be read as a slice, with only byte alignment.
#define KOVA_SLICE_SUM_INT(T, N, W, TOTAL)                                                       \
    typedef T kova_sum_item_##N __attribute__((aligned(1)));                                     \
    KOVA_FN T kova_sum_##N(const void *data, size_t count, const char *at) {                     \
        const kova_sum_item_##N *items = data;                                                   \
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
// Sum in wrapping lanes and OR the same values to bound the items. For signed items,
// choose the largest power of two with count * bias < 2^63 (or zero if none fits).
// With a nonzero bias, an OR below 2 * bias means every biased item is in [0, 2 * bias),
// so every original item is in [-bias, bias) and the total fits. Subtract count * bias
// modulo 2^64 to recover the total's bits, even if the biased total crossed 2^63.
// For unsigned items the OR bounds each item directly; multiply in 128 bits so the
// bound itself can't wrap. If the bound proves nothing, sum again in 128 bits:
// even 2^64 - 1 items can't overflow the wider type. The data may be packed too.
typedef uint64_t kova_sum2_u64 __attribute__((vector_size(16), aligned(8)));
#define KOVA_SLICE_SUM_WIDE(T, N, TOTAL, SIGNED)                                              \
    KOVA_FN T kova_sum_load_##N(const unsigned char *items, size_t i) {                        \
        T item;                                                                               \
        memcpy(&item, items + i * sizeof item, sizeof item);                                  \
        return item;                                                                          \
    }                                                                                         \
    KOVA_FN T kova_sum_##N(const void *data, size_t count, const char *at) {                    \
        const unsigned char *items = data;                                                    \
        if (count <= 1) return count ? kova_sum_load_##N(items, 0) : 0;                        \
        uint64_t bias = SIGNED ? (UINT64_C(1) << __builtin_clzll(count)) >> 1 : 0;            \
        kova_sum2_u64 sums[4] = {0}, bounds[4] = {0};                                         \
        size_t i = 0;                                                                         \
        for (; count - i >= 8; i += 8) {                                                      \
            _Pragma("GCC unroll 4") for (size_t j = 0; j < 4; j++) {                          \
                kova_sum2_u64 x;                                                              \
                memcpy(&x, items + i * sizeof(T) + j * sizeof x, sizeof x);                  \
                x += bias;                                                                    \
                sums[j] += x;                                                                 \
                bounds[j] |= x;                                                               \
            }                                                                                 \
        }                                                                                     \
        kova_sum2_u64 s = (sums[0] + sums[1]) + (sums[2] + sums[3]);                          \
        kova_sum2_u64 b = bounds[0] | bounds[1] | bounds[2] | bounds[3];                      \
        uint64_t sum = s[0] + s[1], bound = b[0] | b[1];                                      \
        for (; i < count; i++) {                                                              \
            uint64_t x = (uint64_t)kova_sum_load_##N(items, i) + bias;                          \
            sum += x;                                                                         \
            bound |= x;                                                                       \
        }                                                                                     \
        T t;                                                                                  \
        if (SIGNED ? bound < 2 * bias : (unsigned __int128)count * bound <= UINT64_MAX) {     \
            sum -= count * bias;                                                              \
            memcpy(&t, &sum, sizeof t);                                                        \
            return t;                                                                         \
        }                                                                                     \
        TOTAL total = 0;                                                                      \
        for (size_t j = 0; j < count; j++) total += kova_sum_load_##N(items, j);               \
        if (__builtin_add_overflow(total, (TOTAL)0, &t)) kova_slice_sum_fail(#N, at);         \
        return t;                                                                             \
    }
KOVA_SLICE_SUM_INT(uint8_t, u8, uint64_t, unsigned __int128)
KOVA_SLICE_SUM_INT(uint16_t, u16, uint64_t, unsigned __int128)
KOVA_SLICE_SUM_INT(uint32_t, u32, uint64_t, unsigned __int128)
KOVA_SLICE_SUM_WIDE(uint64_t, u64, unsigned __int128, 0)
KOVA_SLICE_SUM_INT(int8_t, i8, int64_t, __int128)
KOVA_SLICE_SUM_INT(int16_t, i16, int64_t, __int128)
KOVA_SLICE_SUM_INT(int32_t, i32, int64_t, __int128)
KOVA_SLICE_SUM_WIDE(int64_t, i64, __int128, 1)
// The wide sum reads its items as 64 bits.
#if SIZE_MAX == UINT64_MAX
KOVA_SLICE_SUM_WIDE(size_t, usize, unsigned __int128, 0)
KOVA_SLICE_SUM_WIDE(ptrdiff_t, isize, __int128, 1)
#else
KOVA_SLICE_SUM_INT(size_t, usize, uint64_t, unsigned __int128)
KOVA_SLICE_SUM_INT(ptrdiff_t, isize, int64_t, __int128)
#endif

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
