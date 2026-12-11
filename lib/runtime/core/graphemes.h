// Extended grapheme clusters (UAX #29, the Indic conjunct rule included) and the terminal columns
// text takes: interpolation's widths and `.n` of a string, and `std::unicode`'s `graphemes`,
// `width` and `truncate`, which call these through `std::os`. One implementation for both, so
// a padded cell and `unicode::width` never disagree; its records are `unicode_tables.h`'s.
//
// Text is UTF-8 with `std::utf8`'s units: a maximal broken part is a cluster of its own, one
// column wide. A cluster's columns: 2 if it holds a code point of 2 (East Asian Wide or
// Fullwidth, Emoji_Presentation, regional indicators among them) or one followed by U+FE0F; 0 if
// every code point is 0 (a control, a format character, a nonspacing or enclosing mark, a
// variation selector); else 1.

// Whether a cluster holding `prev` (its last code point's break class), in the state the
// arguments give, goes on with a code point of the record `r`. Rules GB3 to GB13, in order;
// GB999 breaks.
KOVA_FN bool kova_grapheme_joins(unsigned prev, unsigned r, unsigned ris, unsigned emoji, bool linker) {
    const unsigned c = r & KOVA_GB_CLASS;
    if (prev == KOVA_GB_CR) return c == KOVA_GB_LF;
    if (prev == KOVA_GB_LF || prev == KOVA_GB_CONTROL) return false;
    if (c == KOVA_GB_CR || c == KOVA_GB_LF || c == KOVA_GB_CONTROL) return false;
    if (prev == KOVA_GB_L && (c == KOVA_GB_L || c == KOVA_GB_V || c == KOVA_GB_LV || c == KOVA_GB_LVT)) return true;
    if ((prev == KOVA_GB_LV || prev == KOVA_GB_V) && (c == KOVA_GB_V || c == KOVA_GB_T)) return true;
    if ((prev == KOVA_GB_LVT || prev == KOVA_GB_T) && c == KOVA_GB_T) return true;
    if (c == KOVA_GB_EXTEND || c == KOVA_GB_ZWJ || c == KOVA_GB_SPACING_MARK || prev == KOVA_GB_PREPEND) return true;
    if (linker && (r & KOVA_GB_INCB) == KOVA_INCB_CONSONANT) return true;   // GB9c
    if (emoji == 2 && (r & KOVA_GB_PICTOGRAPHIC)) return true;               // GB11
    return prev == KOVA_GB_RI && c == KOVA_GB_RI && ris % 2 == 1;           // GB12, GB13
}

// The end of the cluster of `p[0..n)` that starts at `at`, a boundary before the end, and its
// columns in `*columns`. ASCII before ASCII, or before the end, is a cluster of one byte (CR LF
// of two): 1 column if printable, else 0.
KOVA_FN size_t kova_cluster(const uint8_t *p, size_t n, size_t at, size_t *columns) {
    const uint8_t b = p[at];
    if (b < 0x80 && (at + 1 == n || p[at + 1] < 0x80)) {
        const bool crlf = b == '\r' && at + 1 < n && p[at + 1] == '\n';
        *columns = b >= 0x20 && b < 0x7F;
        return at + 1 + crlf;
    }
    struct kova_utf8_unit u = kova_utf8_decode(p + at, n - at);
    size_t i = at + u.length;
    if (!u.valid) {
        *columns = 1;
        return i;
    }
    unsigned r = kova_grapheme_record(u.code_point);
    unsigned prev = r & KOVA_GB_CLASS, most = r >> KOVA_GB_COLUMNS_SHIFT;
    unsigned ris = prev == KOVA_GB_RI, emoji = (r & KOVA_GB_PICTOGRAPHIC) ? 1 : 0;
    bool linker = (r & KOVA_GB_INCB) == KOVA_INCB_LINKER;
    while (i < n) {
        u = kova_utf8_decode(p + i, n - i);
        if (!u.valid) break;
        r = kova_grapheme_record(u.code_point);
        if (!kova_grapheme_joins(prev, r, ris, emoji, linker)) break;
        const unsigned c = r & KOVA_GB_CLASS, incb = r & KOVA_GB_INCB, cols = r >> KOVA_GB_COLUMNS_SHIFT;
        if (cols > most) most = cols;
        if (u.code_point == 0xFE0F) most = 2;
        ris = c == KOVA_GB_RI ? ris + 1 : 0;
        if (r & KOVA_GB_PICTOGRAPHIC) emoji = 1;
        else if (emoji == 1 && c == KOVA_GB_ZWJ) emoji = 2;
        else if (!(emoji == 1 && c == KOVA_GB_EXTEND)) emoji = 0;
        if (incb == KOVA_INCB_LINKER) linker = true;
        else if (incb != KOVA_INCB_EXTEND) linker = false;
        prev = c;
        i += u.length;
    }
    *columns = most;
    return i;
}

// Whether the eight bytes of `x` are printable ASCII, 0x20 to 0x7E: none has its top bit set, is
// below 0x20 (borrowing from it sets a top bit; a borrow into the next byte only makes the test
// fail where it could pass), or is 0x7F (adding 1 sets its top bit).
KOVA_FN bool kova_printable8(uint64_t x) {
    const uint64_t ones = 0x0101010101010101u;
    return ((x | (x + ones) | ((x - 0x20 * ones) & ~x)) & (0x80 * ones)) == 0;
}

// How many bytes `p[0..n)` starts with that are printable ASCII, eight at a time.
KOVA_FN size_t kova_printable_prefix(const uint8_t *p, size_t n) {
    size_t i = 0;
    for (; i + 8 <= n; i += 8) {
        uint64_t x;
        memcpy(&x, p + i, 8);
        if (!kova_printable8(x)) break;
    }
    while (i < n && (uint8_t)(p[i] - 0x20) < 0x5F) i++;
    return i;
}

// The columns of the longest prefix of `p[0..n)` of whole clusters that takes at most `limit`,
// and its length in `*end`: all of it, and its width, under a `limit` as large as its length
// times two. Printable ASCII before ASCII, or before the end, is a cluster of one column; the
// text a width pads is most often all of it. Other ASCII before ASCII is a cluster of 0, a CR
// before an LF counted apart from it, as both are 0.
KOVA_FN size_t kova_columns(const uint8_t *p, size_t n, size_t limit, size_t *end) {
    size_t i = kova_printable_prefix(p, n);
    if (i < n && i > 0) i--;  // the last may start a cluster that goes on
    if (i > limit) i = limit;
    size_t total = i;
    while (i < n) {
        const uint8_t b = p[i];
        if (b < 0x80 && (i + 1 == n || p[i + 1] < 0x80)) {
            const size_t w = (uint8_t)(b - 0x20) < 0x5F;
            if (w > limit - total) break;
            total += w;
            i++;
            continue;
        }
        size_t w;
        const size_t next = kova_cluster(p, n, i, &w);
        if (w > limit - total) break;
        total += w;
        i = next;
    }
    *end = i;
    return total;
}

// `os::grapheme_end(s, at)`: the end of the cluster of `s` that starts at `at`, before its end.
KOVA_RT size_t kova_os_grapheme_end(const struct kova_native_bytes *s, size_t at, const char *site) {
    (void)site;
    size_t columns;
    return kova_cluster(s->items, s->count, at, &columns);
}

// `os::column_prefix(s, limit, end)`: `kova_columns` of `s`.
KOVA_RT size_t kova_os_column_prefix(const struct kova_native_bytes *s, size_t limit, size_t *end, const char *site) {
    (void)site;
    return kova_columns(s->items, s->count, limit, end);
}
