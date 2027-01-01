KOVA_FN void kova_fmt_bool(kova_string *o, bool v) { kova_text_puts(o, v ? "true" : "false"); }

// A decoration rewrites what was written from `start` on. A written `format` can change
// its whole destination, so one that cut text before `start` stops here, before any read.
KOVA_FN void kova_written_from(const kova_string *o, size_t start) {
    if (start > o->len) kova_panic("a `format` removed text written before its value", "a value being formatted");
}

// The characters written from `start` on, each a UTF-8 code point.
KOVA_FN size_t kova_chars_from(const kova_string *o, size_t start) {
    kova_written_from(o, start);
    if (start == o->len) return 0;
    return kova_utf8_count((const uint8_t *)o->ptr + start, o->len - start);
}

// Room for `n` more items of `len` bytes, of a width as large as a `usize` holds.
KOVA_FN void kova_pad_room(kova_string *o, size_t n, size_t len) {
    if (n > (SIZE_MAX - o->len) / len) kova_panic("out of memory", "a value being formatted");
    kova_string_reserve(o, n * len, "a value being formatted");
}

KOVA_FN size_t kova_pad_before(size_t n, int how) {
    return how == 0 ? 0 : how == 1 ? n : n / 2;
}

// A width: pads what was written from `start` on, which counts `have`, to `width` with
// `fill`, a code point of `len` bytes written once for each one missing, after it (`how` 0),
// before it (1), or on both sides, the extra one after (2), as Rust's `<`, `>` and `^`.
KOVA_FN void kova_pad_from(kova_string *o, size_t start, size_t have, size_t width, int how, const char *fill, size_t len) {
    if (have >= width) return;
    const size_t n = width - have, before = kova_pad_before(n, how);
    kova_pad_room(o, n, len);
    const size_t after = n - before, shift = before * len;
    uint8_t *b = (uint8_t *)o->ptr;
    memmove(b + start + shift, b + start, o->len - start);
    uint8_t *tail = b + o->len + shift;
    if (len == 1) {
        if (before != 0) memset(b + start, (uint8_t)*fill, before);
        if (after != 0) memset(tail, (uint8_t)*fill, after);
    } else {
        for (size_t i = 0; i < before; i++) memcpy(b + start + i * len, fill, len);
        for (size_t i = 0; i < after; i++) memcpy(tail + i * len, fill, len);
    }
    o->len += n * len;
    b[o->len] = 0;
}

// The width of a number, `bool` or other ASCII text: its characters, each a column.
KOVA_FN void kova_pad(kova_string *o, size_t start, size_t width, int how, const char *fill, size_t len) {
    kova_pad_from(o, start, kova_chars_from(o, start), width, how, fill, len);
}

// The width of any other text, a string's or a `format`'s: the terminal columns it takes
// (`graphemes.h`), counted no further than `width`.
KOVA_FN void kova_pad_columns(kova_string *o, size_t start, size_t width, int how, const char *fill, size_t len) {
    kova_written_from(o, start);
    size_t end;
    const size_t n = o->len - start, have = kova_columns((const uint8_t *)o->ptr + start, n, width, &end);
    if (end == n) kova_pad_from(o, start, have, width, how, fill, len);
}

// `0` before a width: pads the number written from `start` on to `width` characters with
// zeros after its sign and the `prefix` bytes of its `0x`, as Rust does, `nan` too.
KOVA_FN void kova_pad_zeros(kova_string *o, size_t start, size_t width, size_t prefix) {
    const size_t chars = kova_chars_from(o, start);
    if (chars >= width) return;
    const size_t n = width - chars;
    kova_pad_room(o, n, 1);
    uint8_t *b = (uint8_t *)o->ptr;
    size_t at = start + prefix;
    if (b[start] == '-' || b[start] == '+') at++;
    memmove(b + at + n, b + at, o->len - at);
    memset(b + at, '0', n);
    o->len += n;
    b[o->len] = 0;
}

// `+`: a `+` before the number written from `start` on, unless it starts with `-` or is `nan`.
KOVA_FN void kova_plus(kova_string *o, size_t start) {
    kova_written_from(o, start);
    if (((uint8_t *)o->ptr)[start] == '-' || ((uint8_t *)o->ptr)[start] == 'n') return;
    kova_string_reserve(o, 1, "a value being formatted");
    uint8_t *b = (uint8_t *)o->ptr;
    memmove(b + start + 1, b + start, o->len - start);
    b[start] = '+';
    o->len++;
    b[o->len] = 0;
}

// `.p$` of a number: places from a name, at most 100, as places written as a literal are.
KOVA_FN int kova_places(size_t n, const char *at) {
    if (n > 100) {
        char reason[96];
        snprintf(reason, sizeof reason, "%zu places after the point are more than 100", n);
        kova_panic(reason, at);
    }
    return (int)n;
}

// `${s:.3}`: the longest prefix of `s` of whole clusters that takes at most `n` columns, as
// `unicode::truncate` (`graphemes.h`).
KOVA_FN void kova_fmt_columns(kova_string *o, kova_string s, size_t n) {
    size_t end;
    kova_columns(s.ptr, s.len, n, &end);
    kova_text_put(o, s.ptr, end);
}

KOVA_FN void kova_decimal_pair(char *out, unsigned pair) {
    static const char digits[] =
        "00010203040506070809" "10111213141516171819" "20212223242526272829"
        "30313233343536373839" "40414243444546474849" "50515253545556575859"
        "60616263646566676869" "70717273747576777879" "80818283848586878889"
        "90919293949596979899";
    memcpy(out, digits + 2 * pair, 2);
}

// An integer, `-` first when `neg`, then the digits of `mag` in base 10.
KOVA_FN char *kova_decimal(char *end, bool neg, uint64_t mag) {
    char *p = end;
    while (mag >= 100) {
        p -= 2;
        kova_decimal_pair(p, (unsigned)(mag % 100));
        mag /= 100;
    }
    if (mag >= 10) {
        p -= 2;
        kova_decimal_pair(p, (unsigned)mag);
    } else {
        *--p = (char)('0' + mag);
    }
    if (neg) *--p = '-';
    return p;
}

// Write backwards directly into reserved room, including the terminator.
KOVA_FN void kova_decimal_end(kova_string *o, bool neg, uint64_t mag, size_t after) {
    o->len = after;
    char *end = (char *)o->ptr + after;
    *end = 0;
    kova_decimal(end, neg, mag);
}

// Keep growth out of the digit loop's caller, as for kova_text_append.
static __attribute__((noinline)) void kova_fmt_int_slow(kova_string *o, bool neg, uint64_t mag, size_t n) {
    kova_string_reserve(o, n, "a value being formatted");
    kova_decimal_end(o, neg, mag, o->len + n);
}

static const uint64_t kova_decimal_power[] = {
    1, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000, 1000000000,
    10000000000ULL, 100000000000ULL, 1000000000000ULL, 10000000000000ULL,
    100000000000000ULL, 1000000000000000ULL, 10000000000000000ULL,
    100000000000000000ULL, 1000000000000000000ULL, 10000000000000000000ULL
};

KOVA_FN unsigned kova_decimal_digits(uint64_t mag) {
    // For 1..64 significant bits, floor(bits * log10(2)) is (bits * 1233) >> 12.
    // The digit count is that or one more. Zero uses the same one-bit case as 1.
    unsigned bits = 64u - (unsigned)__builtin_clzll(mag | 1);
    unsigned d = (bits * 1233) >> 12;
    return d + ((mag | 1) >= kova_decimal_power[d]);
}

// The length of an integer's plain text, its sign included.
KOVA_FN size_t kova_text_digits(uint64_t v, bool is_signed) {
    const bool neg = is_signed && v > INT64_MAX;
    return kova_decimal_digits(neg ? -v : v) + neg;
}

KOVA_FN void kova_fmt_int(kova_string *o, bool neg, uint64_t mag) {
    size_t n = kova_decimal_digits(mag) + neg;
    size_t after;
    if (__builtin_add_overflow(o->len, n, &after) || after >= o->cap) {
        kova_fmt_int_slow(o, neg, mag, n);
        return;
    }
    kova_decimal_end(o, neg, mag, after);
}

// As in kova_pad_from, repeat the fill once per missing column, even for a tab.
// With one byte per fill, have + n is max(have, width), safe even at SIZE_MAX.
KOVA_FN void kova_fmt_padded(kova_string *o, uint64_t v, bool is_signed, size_t width, int how, uint8_t fill) {
    const bool neg = is_signed && v > INT64_MAX;
    char buf[24], *end = buf + sizeof buf;
    char *p = kova_decimal(end, neg, neg ? -v : v);
    const size_t have = (size_t)(end - p);
    const size_t n = width > have ? width - have : 0, before = kova_pad_before(n, how);
    kova_string_reserve(o, have + n, "a value being formatted");
    uint8_t *out = (uint8_t *)o->ptr + o->len;
    if (before) memset(out, fill, before);
    memcpy(out + before, p, have);
    if (n > before) memset(out + before + have, fill, n - before);
    o->len += have + n;
    out[have + n] = 0;
}

KOVA_FN void kova_fmt_i64(kova_string *o, int64_t v) {
    kova_fmt_int(o, v < 0, v < 0 ? -(uint64_t)v : (uint64_t)v);
}

KOVA_FN void kova_fmt_u64(kova_string *o, uint64_t v) { kova_fmt_int(o, false, v); }

// `x`, `X`, `o` and `b` of an unsigned integer, and `p` of a raw pointer: the digits of `v`
// in base 16, 8 or 2, in uppercase with `how & 1`, after `0x`, `0o` or `0b` with `how & 2`.
KOVA_FN void kova_fmt_radix(kova_string *o, uint64_t v, unsigned base, int how) {
    const char *digits = how & 1 ? "0123456789ABCDEF" : "0123456789abcdef";
    char buf[66];
    size_t n = sizeof buf;
    do {
        buf[--n] = digits[v % base];
        v /= base;
    } while (v != 0);
    if (how & 2) {
        buf[--n] = base == 16 ? 'x' : base == 8 ? 'o' : 'b';
        buf[--n] = '0';
    }
    kova_text_put(o, buf + n, sizeof buf - n);
}

// `x?` and `X?`: while it isn't 0, an integer in a literal form is written in hex, a signed
// one as its bits, as Rust's `{:x?}`: 4, with what `kova_fmt_radix` takes, 1 for uppercase and
// 2 for `0x` (`#x?`). One for each thread, as each formats on its own.
KOVA_LOCAL(int, kova_lit_hex)
#define kova_lit_hex (*kova_lit_hex_here())

// A new line and `depth` levels of four spaces.
KOVA_FN void kova_indent(kova_string *o, size_t depth) {
    kova_text_putc(o, '\n');
    for (size_t i = 0; i < depth; i++) kova_text_put(o, "    ", 4);
}

// `#?`: the literal form written from `start` on, laid out over lines as Rust's `{:#?}`:
// after `{` or `[` a new line, four spaces deeper; after each `, ` a new line; before `}` or
// `]`, `,` and a new line, four spaces shallower. `Name{}` and `[]` stay, and nothing inside
// quotes, escapes included, `<…>`, `(…)` or an array type, `[3]u8`, breaks. One pass over the one-line form, which is
// the compiler's too, so no formatter needs a second variant.
KOVA_FN void kova_pretty(kova_string *o, size_t start) {
    kova_written_from(o, start);
    const size_t len = o->len - start;
    uint8_t *text = kova_alloc(len + 1, "a value being formatted");
    memcpy(text, (uint8_t *)o->ptr + start, len);
    kova_os_string_keep_first(o, start, "a value being formatted");
    size_t depth = 0, flat = 0;
    for (size_t i = 0; i < len; i++) {
        const uint8_t c = text[i], next = i + 1 < len ? text[i + 1] : 0;
        if (c == '"') {
            size_t j = i + 1;
            while (j < len && text[j] != '"') j += text[j] == '\\' ? 2 : 1;
            j = j < len ? j + 1 : len;
            kova_text_put(o, text + i, j - i);
            i = j - 1;
            continue;
        }
        if (c == '[') {
            // An array or a slice type, `[3]u8` and `[]u8`, as a function's `fn() [3]u8`:
            // a type follows its `]`, where a list's is followed by `,`, ` `, `]` or `:`.
            size_t j = i + 1;
            while (j < len && text[j] >= '0' && text[j] <= '9') j++;
            const uint8_t after = j + 1 < len ? text[j + 1] : 0;
            if (j < len && text[j] == ']' && (((after | 0x20) >= 'a' && (after | 0x20) <= 'z') || after == '_' || after == '[' || after == '?' || after == '*')) {
                kova_text_put(o, text + i, j + 1 - i);
                i = j;
                continue;
            }
        }
        if (c == '(' || c == '<') {
            flat++;
        } else if ((c == ')' || c == '>') && flat > 0) {
            flat--;
        } else if (flat == 0 && (c == '{' || c == '[')) {
            kova_text_putc(o, (char)c);
            if (next == (c == '{' ? '}' : ']')) {
                kova_text_putc(o, (char)next);
                i++;
                continue;
            }
            kova_indent(o, ++depth);
            if (next == ' ') i++;
            continue;
        } else if (flat == 0 && depth > 0 && c == ',' && next == ' ') {
            kova_text_putc(o, ',');
            kova_indent(o, depth);
            i++;
            continue;
        } else if (flat == 0 && depth > 0 && ((c == ' ' && next == '}') || c == ']')) {
            kova_text_putc(o, ',');
            kova_indent(o, --depth);
            if (c == ' ') i++;
            kova_text_putc(o, (char)text[i]);
            continue;
        }
        kova_text_putc(o, (char)c);
    }
    free(text);
}

// `e` and `E` of an integer, as Rust's `LowerExp` writes one (`core::fmt::num`): `-` when
// `neg`, the digits of `n` with one before the point and no zeros at the end, then the
// exponent, `1.234e3`; with `places` >= 0, that many after the point, rounded to the
// nearest, a tie to the even digit.
KOVA_FN void kova_fmt_exp_int(kova_string *o, bool neg, uint64_t n, int places, bool upper) {
    int exp = 0, added = 0, cut = 0;
    for (; n % 10 == 0 && n >= 10; exp++) n /= 10;
    if (places >= 0) {
        int digits = 0;
        for (uint64_t t = n; t >= 10; t /= 10) digits++;
        added = places > digits ? places - digits : 0;
        cut = digits > places ? digits - places : 0;
    }
    for (int i = 1; i < cut; i++, exp++) n /= 10;
    if (cut != 0) {
        const uint64_t rem = n % 10;
        n /= 10;
        exp++;
        // The digits cut before `rem` hold no zero last, so with them a 5 is past the tie.
        if (rem > 5 || (rem == 5 && (n % 2 != 0 || cut > 1))) {
            n++;
            uint64_t p10 = 1;
            while (p10 <= n / 10) p10 *= 10;
            if (n == p10 && n >= 10) {
                n /= 10;
                exp++;
            }
        }
    }
    char buf[24];
    size_t at = sizeof buf;
    do {
        buf[--at] = (char)('0' + n % 10);
        n /= 10;
    } while (n != 0);
    exp += (int)(sizeof buf - at) - 1;
    if (neg) kova_text_putc(o, '-');
    kova_text_putc(o, buf[at]);
    if (at + 1 < sizeof buf || added > 0) kova_text_putc(o, '.');
    kova_text_put(o, buf + at + 1, sizeof buf - at - 1);
    for (int i = 0; i < added; i++) kova_text_putc(o, '0');
    kova_text_putc(o, upper ? 'E' : 'e');
    kova_fmt_int(o, exp < 0, (uint64_t)(exp < 0 ? -exp : exp));
}

// `debug_print(…)`: its line, which ends in `\n`, on the real standard error, in one write
// in a program; in a test, each line marked, one a value's newline starts too.
KOVA_RT void kova_native_debug_ref(const kova_string *text) {
    const kova_string line = *text;
    struct kova_diag d = {0};
    if (!kova_testing) {
        kova_diag_write(&d, line.ptr, line.len);
        return;
    }
    size_t from = 0;
    for (size_t i = 0; i < line.len && !d.failed; i++) {
        if (line.ptr[i] != '\n') continue;
        const char mark = KOVA_DEBUG_MARK;
        KOVA_DIAG_RECORD(&d, kova_diag_bytes(&mark, 1), kova_diag_bytes(line.ptr + from, i + 1 - from));
        from = i + 1;
    }
}
