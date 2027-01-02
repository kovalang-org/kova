// A `String`'s `==`: the same bytes.
KOVA_FN bool kova_eq_string(kova_string a, kova_string b) {
    return a.len == b.len && (a.len == 0 || memcmp(a.ptr, b.ptr, a.len) == 0);
}

// Bytes in order: the first byte that differs decides, and a prefix comes first.
KOVA_FN int kova_cmp_bytes(const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len) {
    size_t n = a_len < b_len ? a_len : b_len;
    int d = n == 0 ? 0 : memcmp(a, b, n);
    // Keep the length tie-break off the path where the bytes decide.
    if (__builtin_expect(d != 0, 1)) return d;
    return a_len < b_len ? -1 : a_len > b_len;
}

KOVA_FN int kova_cmp_string(kova_string a, kova_string b) {
    return kova_cmp_bytes(a.ptr, a.len, b.ptr, b.len);
}

KOVA_FN void kova_drop_string(kova_string *v) {
    if (v->cap != 0) free((void *)v->ptr);
}

// The bytes and the NUL after them, copied to the heap.
KOVA_FN kova_string kova_clone_string(kova_string v, const char *at) {
    const size_t cap = v.len + 1;
    uint8_t *p = kova_alloc(cap, at);
    if (v.len > 0) memcpy(p, v.ptr, v.len);
    p[v.len] = 0;
    return (kova_string){p, v.len, cap};
}

// A writable descriptor is an owner, never a view. With no allocation yet,
// copy the literal's bytes instead of resizing or writing its static storage.
KOVA_FN void kova_string_reserve(kova_string *s, size_t n, const char *at) {
    if (n == 0) return;
    if (n >= SIZE_MAX - s->len) kova_panic("out of memory", at);
    size_t least = s->len + n + 1;
    if (least <= s->cap) return;
    size_t cap = s->cap <= SIZE_MAX / 2 ? s->cap * 2 : s->cap;
    if (cap < 4) cap = 4;
    if (cap < least) cap = least;
    uint8_t *p = kova_resize(s->cap == 0 ? NULL : (void *)s->ptr, cap, 1, at);
    if (s->cap == 0) {
        if (s->len != 0) memcpy(p, s->ptr, s->len);
        p[s->len] = 0;
    }
    s->ptr = p;
    s->cap = cap;
}

KOVA_RT void kova_os_string_reserve(kova_string *s, size_t n, const char *at) {
    kova_string_reserve(s, n, at);
}

// The source is borrowed separately. Set the length and NUL first so nothing
// needs to survive the memcpy call. Short writes stay inline.
KOVA_FN void kova_string_add(kova_string *s, const uint8_t *bytes, size_t n) {
    uint8_t *p = (uint8_t *)s->ptr + s->len;
    s->len += n;
    p[n] = 0;
    if (n == 1) {
        *p = *bytes;
    } else if (n <= 16) {
        kova_move(p, bytes, n);
    } else {
        memcpy(p, bytes, n);
    }
}

// Keep growth out of line, with the C calling convention so Windows C callers
// need not save extra registers on every append.
static __attribute__((noinline)) void kova_string_append_slow(kova_string *s, const uint8_t *bytes, size_t n, const char *at) {
    if (n == 0) return;
    kova_string_reserve(s, n, at);
    kova_string_add(s, bytes, n);
}

// Generated code handles writes that fit. Pass bytes and count so a literal
// or view needs no descriptor in memory.
KOVA_RT void kova_os_string_append(kova_string *s, const uint8_t *bytes, size_t n, const char *at) {
    kova_string_append_slow(s, bytes, n, at);
}

KOVA_RT void kova_os_string_push(kova_string *s, uint8_t b, const char *at) {
    kova_string_reserve(s, 1, at);
    kova_string_add(s, &b, 1);
}

KOVA_RT void kova_os_string_keep_first(kova_string *s, size_t n, const char *at) {
    if (n == s->len) return;
    if (s->cap != 0) {
        ((uint8_t *)s->ptr)[n] = 0;
        s->len = n;
    } else if (n == 0) {
        *s = KOVA_STRING("", 0);
    } else {
        uint8_t *p = kova_alloc(n + 1, at);
        memcpy(p, s->ptr, n);
        p[n] = 0;
        *s = (kova_string){p, n, n + 1};
    }
}

// The items, or bytes, from `start` up to `end`, not included, that a slice names.
typedef struct {
    size_t start;
    size_t end;
} kova_range;

// A slice out of range (see `kova_slice_range`): `out` when a bound is past the length,
// else the start is after the end.
KOVA_RT_COLD kova_slice_fail(size_t len, bool has_start, size_t a, bool has_end, size_t b, bool inclusive, bool out, const char *at) {
    char range[64] = "";
    if (has_start) snprintf(range, sizeof range, "%zu", a);
    const size_t n = strlen(range);
    if (has_end) {
        snprintf(range + n, sizeof range - n, "%s%zu", inclusive ? "..=" : "..<", b);
    } else {
        snprintf(range + n, sizeof range - n, "..");
    }
    char reason[128];
    if (out) {
        snprintf(reason, sizeof reason, "slice [%s] is out of range for a length of %zu", range, len);
    } else {
        snprintf(reason, sizeof reason, "slice [%s] starts after its end", range);
    }
    kova_panic(reason, at);
}

// The range `[a..<b]`, or `[a..=b]` when `inclusive`, names in a run of `len` items or
// bytes. A bound left out, as in `[..<b]` and `[a..]`, has `has_` false: the start is then
// 0, and the end the length. A bound past the length, or a start past the end, panics with
// the slice as written and the length.
KOVA_FN kova_range kova_slice_range(size_t len, bool has_start, size_t a, bool has_end, size_t b, bool inclusive, const char *at) {
    const size_t start = has_start ? a : 0;
    size_t end = len;
    bool out = start > len;
    if (has_end) {
        // `b + 1` is worked out only below the length, where it can't overflow.
        out = inclusive ? b >= len : b > len;
        if (!out) end = inclusive ? b + 1 : b;
    }
    if (out || start > end) kova_slice_fail(len, has_start, a, has_end, b, inclusive, out, at);
    return (kova_range){start, end};
}

// Unicode Table 3-7. Decode the first unit of a nonempty byte run. A broken unit
// consumes the longest prefix that could start a valid sequence, or one byte if
// even the lead is invalid. A literal U+FFFD is valid, unlike a substituted one.
struct kova_utf8_unit {
    uint32_t code_point;
    unsigned length;
    bool valid;
};

KOVA_FN struct kova_utf8_unit kova_utf8_decode(const uint8_t *p, size_t n) {
    const uint8_t lead = p[0];
    if (lead < 0x80) return (struct kova_utf8_unit){lead, 1, true};
    unsigned len;
    uint32_t cp;
    uint8_t lo = 0x80, hi = 0xBF;
    if (lead >= 0xC2 && lead <= 0xDF) {
        len = 2;
        cp = lead & 0x1F;
    } else if (lead >= 0xE0 && lead <= 0xEF) {
        len = 3;
        cp = lead & 0x0F;
        if (lead == 0xE0) lo = 0xA0;
        if (lead == 0xED) hi = 0x9F;
    } else if (lead >= 0xF0 && lead <= 0xF4) {
        len = 4;
        cp = lead & 0x07;
        if (lead == 0xF0) lo = 0x90;
        if (lead == 0xF4) hi = 0x8F;
    } else {
        return (struct kova_utf8_unit){0xFFFD, 1, false};
    }
    for (unsigned k = 1; k < len; k++) {
        if (k >= n || p[k] < lo || p[k] > hi) return (struct kova_utf8_unit){0xFFFD, k, false};
        cp = (cp << 6) | (p[k] & 0x3F);
        lo = 0x80;
        hi = 0xBF;
    }
    return (struct kova_utf8_unit){cp, len, true};
}

KOVA_FN size_t kova_utf8_length(const uint8_t *p, size_t n) {
    const struct kova_utf8_unit unit = kova_utf8_decode(p, n);
    return unit.valid ? unit.length : 0;
}

KOVA_FN size_t kova_utf8_count(const uint8_t *p, size_t n) {
    size_t count = 0;
    for (size_t i = 0; i < n; count++) i += kova_utf8_decode(p + i, n - i).length;
    return count;
}

KOVA_RT size_t kova_os_utf8_count(const uint8_t *p, size_t n, const char *at) {
    (void)at;
    return kova_utf8_count(p, n);
}

static inline __attribute__((always_inline)) size_t kova_utf8_scalar(const uint8_t *p, size_t n) {
    for (size_t i = 0; i < n;) {
        const struct kova_utf8_unit unit = kova_utf8_decode(p + i, n - i);
        if (!unit.valid) return i;
        i += unit.length;
    }
    return n;
}

#if defined(KOVA_UTF8_TARGET) && defined(__has_attribute)
#if __has_attribute(musttail)
#define KOVA_UTF8_MUSTTAIL
#endif
#endif

#ifdef KOVA_UTF8_MUSTTAIL
// Keiser and Lemire's three lookups. A bit survives all three tables if
// the previous byte (high and low nibble) and this byte (high nibble)
// form a forbidden pair. Two continuations are forbidden *unless* a lead
// two or three bytes back requires another continuation here.
static KOVA_UTF8_TARGET __attribute__((noinline)) size_t kova_utf8_prefix(const uint8_t *p, size_t n) {
    enum {
        short_unit = 1, extra = 2, over2 = 4, over3 = 8, surrogate = 16,
        low4 = 32, high4 = 64, pair = 128,
        any = short_unit | extra | pair,
        three = short_unit | over3 | surrogate,
        four = short_unit | low4 | high4,
        tail = extra | pair | over2,
    };
    // F0 and F5..FF forbid 80..8F; F4..FF forbid 90..BF.
    const kova_u8x16 prev_hi = {extra, extra, extra, extra, extra, extra, extra, extra,
        pair, pair, pair, pair, short_unit | over2, short_unit, three, four};
    const kova_u8x16 prev_lo = {any | over2 | over3 | low4, any | over2, any, any,
        any | high4, any | low4 | high4, any | low4 | high4, any | low4 | high4,
        any | low4 | high4, any | low4 | high4, any | low4 | high4, any | low4 | high4,
        any | low4 | high4, any | low4 | high4 | surrogate, any | low4 | high4, any | low4 | high4};
    const kova_u8x16 next_hi = {1, 1, 1, 1, 1, 1, 1, 1,
        tail | over3 | low4, tail | over3 | high4, tail | surrogate | high4, tail | surrogate | high4,
        1, 1, 1, 1};
    kova_u8x16 prev = {0};
    size_t i = 0;
    for (; n - i >= 16; i += 16) {
        kova_u8x16 x;
        memcpy(&x, p + i, 16);
        if (kova_utf8_high(x | prev)) {
            kova_u8x16 a = __builtin_shufflevector(prev, x, 15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30);
            kova_u8x16 b = __builtin_shufflevector(prev, x, 14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29);
            kova_u8x16 c = __builtin_shufflevector(prev, x, 13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28);
            kova_u8x16 bad = kova_utf8_lookup(prev_hi, a >> 4) & kova_utf8_lookup(prev_lo, a & 15) &
                            kova_utf8_lookup(next_hi, x >> 4);
            bad ^= (kova_u8x16)((b >= 0xe0) | (c >= 0xf0)) & pair;
            if (kova_utf8_high((kova_u8x16)(bad != 0))) break;
        }
        prev = x;
    }
    // The last lead in the checked prefix may still need continuation
    // bytes. Include it in the scalar check of the tail or failing block.
    if (i && p[i - 1] >= 0x80) {
        if (p[i - 3] >= 0xf0) return i - 3;
        if (p[i - 2] >= 0xe0) return i - 2;
        if (p[i - 1] >= 0xc0) return i - 1;
    }
    return i;
}

static KOVA_ABI __attribute__((noinline)) size_t kova_utf8_first_invalid_long(
    const uint8_t *p, size_t n, const char *at) {
    (void)at;
    size_t i = kova_utf8_runs() ? kova_utf8_prefix(p, n) : 0;
    if (i == n) return n;
    return i + kova_utf8_scalar(p + i, n - i);
}
#endif

// Whether the `n` bytes at `p`, fewer than 16, are all ASCII. From 4 bytes, two words that may overlap
// cover them; below, the first, middle and last byte do.
static inline __attribute__((always_inline)) int kova_ascii_short(const uint8_t *p, size_t n) {
    if (n >= 8) {
        uint64_t a, b;
        memcpy(&a, p, 8);
        memcpy(&b, p + n - 8, 8);
        return ((a | b) & 0x8080808080808080u) == 0;
    }
    if (n >= 4) {
        uint32_t a, b;
        memcpy(&a, p, 4);
        memcpy(&b, p + n - 4, 4);
        return ((a | b) & 0x80808080u) == 0;
    }
    return n == 0 || (p[0] | p[n / 2] | p[n - 1]) < 0x80;
}

KOVA_RT size_t kova_os_utf8_first_invalid(const uint8_t *p, size_t n, const char *at) {
    (void)at;
#ifdef KOVA_UTF8_MUSTTAIL
    // Keep the scalar path a leaf even with sibling-call optimisation off.
    if (__builtin_expect(n >= 16, 0))
        __attribute__((musttail)) return kova_utf8_first_invalid_long(p, n, at);
#endif
    if (n < 16 && kova_ascii_short(p, n)) return n;
    return kova_utf8_scalar(p, n);
}

KOVA_RT uint32_t kova_os_utf8_decode(const uint8_t *p, size_t n, size_t *length, const char *at) {
    (void)at;
    const struct kova_utf8_unit unit = kova_utf8_decode(p, n);
    *length = unit.length;
    return unit.code_point;
}

// Leave room for the NUL. A literal (cap 0) always takes the slow path.
KOVA_FN void kova_text_append(kova_string *s, const void *bytes, size_t n) {
    size_t end;
    if (!__builtin_add_overflow(s->len, n, &end) && end < s->cap) {
        kova_string_add(s, bytes, n);
    } else {
        kova_string_append_slow(s, bytes, n, "a value being formatted");
    }
}

// Share one copy among formatters, but inline single-byte writes.
static __attribute__((unused, noinline)) void kova_text_put(kova_string *out, const void *bytes, size_t len) {
    kova_text_append(out, bytes, len);
}

KOVA_FN void kova_text_puts(kova_string *out, const char *s) { kova_text_put(out, s, strlen(s)); }
KOVA_FN void kova_text_putc(kova_string *out, char c) {
    kova_text_append(out, &c, 1);
}

// Two uppercase hex digits. The byte-list callers add their own escape prefix.
KOVA_FN void kova_hex_byte(char pair[2], uint8_t b) {
    const char *digits = "0123456789ABCDEF";
    pair[0] = digits[b >> 4];
    pair[1] = digits[b & 0xf];
}

// Writes a string as the language writes it as a literal, so it reads back as the same
// bytes: `"`, `\` and `${` are escaped, UTF-8 is written as it is, and any other byte
// outside printable ASCII is `\xNN`. It is how a failed test shows a string, and how the
// compiler's `format` of a struct, an enum or a list writes one it holds.
KOVA_FN void kova_lit_string(kova_string *o, kova_string v) {
    kova_text_putc(o, '"');
    for (size_t i = 0; i < v.len; i++) {
        const uint8_t c = v.ptr[i];
        const size_t utf8 = c >= 0x80 ? kova_utf8_length(v.ptr + i, v.len - i) : 0;
        if (utf8 > 0) {
            kova_text_put(o, v.ptr + i, utf8);
            i += utf8 - 1;
            continue;
        }
        switch (c) {
        case '"': kova_text_puts(o, "\\\""); break;
        case '\\': kova_text_puts(o, "\\\\"); break;
        case '\n': kova_text_puts(o, "\\n"); break;
        case '\r': kova_text_puts(o, "\\r"); break;
        case '\t': kova_text_puts(o, "\\t"); break;
        case 0:  // `\0` and an octal digit is no Kova literal
            kova_text_puts(o, i + 1 < v.len && v.ptr[i + 1] >= '0' && v.ptr[i + 1] <= '7' ? "\\x00" : "\\0");
            break;
        case '$':
            kova_text_puts(o, i + 1 < v.len && v.ptr[i + 1] == '{' ? "\\$" : "$");
            break;
        default:
            if (c >= 0x20 && c < 0x7F) {
                kova_text_putc(o, (char)c);
            } else {
                char escaped[4] = {'\\', 'x'};
                kova_hex_byte(escaped + 2, c);
                kova_text_put(o, escaped, sizeof escaped);
            }
        }
    }
    kova_text_putc(o, '"');
}

// The words of `std::IoError`'s `format` for the failure `code`, as `IoError.of` reads it, and
// "the system call failed", `Other`'s, for any code it doesn't name: what the runtime writes
// itself for a failure of the OS, so the words are Kova's on every OS and C library, never
// `strerror`'s. The OS layer gives the code of a failure (`kova_os_failure`).
KOVA_FN const char *kova_failure_text(uint8_t code) {
    static const char *const words[] = {
        [1] = "no space left on the device",
        [2] = "the stream is not open",
        [3] = "the device failed",
        [5] = "no such file or directory",
        [6] = "permission denied",
        [7] = "the file already exists",
        [8] = "it is a directory",
        [9] = "a part of the path is not a directory",
        [10] = "cancelled: the `io` it went through has stopped",
        [11] = "timed out: the time limit of the `io` it went through has passed",
        [12] = "the connection was refused: nothing listens at the address",
        [13] = "the connection was reset by the peer",
        [14] = "the address is already in use",
        [15] = "no host has the name",
        [16] = "the directory is not empty",
        [17] = "no program of that name is on the PATH",
        [18] = "longer than the limit of the read",
        [19] = "unexpected end of file or stream",
        [20] = "the entries are on different filesystems: use the same filesystem",
        [21] = "the staging and destination directories are the same: stage in a separate directory",
        [22] = "stage on a filesystem that supports atomic no-replace moves; don't publish into the source",
    };
    const char *w = code < sizeof words / sizeof *words ? words[code] : NULL;
    return w != NULL ? w : "the system call failed";
}
