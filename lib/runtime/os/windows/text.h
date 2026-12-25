// Windows' text is UTF-16 that nobody checks: a file's name, or an argument, may hold half of a surrogate
// pair. Kova's is bytes, in WTF-8: UTF-8, in which such a half is the three bytes its number takes, so
// each name comes back as it was.

// Writes the `n` units at `from` into `to`, unless it is NULL, and gives the bytes, at most three a unit.
KOVA_SYS size_t kova_wide_bytes(const wchar_t *from, size_t n, uint8_t *to) {
    size_t size = 0;
    for (size_t i = 0; i < n; i++) {
        uint32_t c = from[i];
        if (c >= 0xd800 && c < 0xdc00 && i + 1 < n && from[i + 1] >= 0xdc00 && from[i + 1] < 0xe000)
            c = 0x10000 + ((c - 0xd800) << 10) + (from[++i] - 0xdc00u);
        const int more = c < 0x80 ? 0 : c < 0x800 ? 1 : c < 0x10000 ? 2 : 3;
        if (to != NULL) {
            static const uint8_t first[] = {0, 0xc0, 0xe0, 0xf0};
            to[size] = (uint8_t)(first[more] | c >> 6 * more);
            for (int k = 1; k <= more; k++) to[size + (size_t)k] = (uint8_t)(0x80 | (c >> 6 * (more - k) & 0x3f));
        }
        size += (size_t)more + 1;
    }
    return size;
}

// The `size` bytes at `p` as Windows takes them, in the `room` units at `to` with a NUL after them, and how many
// they are without it. `SIZE_MAX` where there is no room, one is a NUL, or they aren't WTF-8: Windows would put
// U+FFFD for what is wrong, and so take one name for another.
KOVA_SYS size_t kova_wide_units(const uint8_t *p, size_t size, wchar_t *to, size_t room) {
    size_t n = 0;
    uint32_t before = 0;
    for (const uint8_t *const end = p + size; p != end;) {
        const uint32_t b = *p++;
        const int more = b < 0x80 ? 0 : b >= 0xc2 && b < 0xe0 ? 1 : b >= 0xe0 && b < 0xf0 ? 2 : b >= 0xf0 && b < 0xf5 ? 3 : -1;
        if (b == 0 || more < 0 || end - p < more) return SIZE_MAX;
        uint32_t c = more == 0 ? b : b & (0x3fu >> more);
        for (int k = 0; k < more; k++, p++) {
            if ((*p & 0xc0) != 0x80) return SIZE_MAX;
            c = c << 6 | (*p & 0x3f);
        }
        static const uint32_t least[] = {0, 0x80, 0x800, 0x10000};
        // Two halves that make a pair have one spelling, the pair's four bytes.
        const bool half_twice = before >= 0xd800 && before < 0xdc00 && c >= 0xdc00 && c < 0xe000;
        if (c < least[more] || c > 0x10ffff || half_twice || n + (more == 3) + 1 >= room) return SIZE_MAX;
        if (more == 3) {
            to[n++] = (wchar_t)(0xd800 + ((c - 0x10000) >> 10));
            to[n++] = (wchar_t)(0xdc00 + ((c - 0x10000) & 0x3ff));
        } else {
            to[n++] = (wchar_t)c;
        }
        before = c;
    }
    if (room == 0) return SIZE_MAX;
    to[n] = 0;
    return n;
}

// The same of C's text, up to its NUL: whether it could be done.
KOVA_SYS bool kova_wide(const char *from, wchar_t *to, size_t size) {
    return kova_wide_units((const uint8_t *)from, strlen(from), to, size) != SIZE_MAX;
}
