// Writing to a console, which takes UTF-16: given bytes it reads them by a code page that every program
// in the console shares, and that outlives the one that sets it.

#define KOVA_CONSOLE_PIECE 512

// How many of the `n` bytes at `p` end a character that is cut short: 0 to 3.
static size_t kova_utf8_cut(const uint8_t *p, size_t n) {
    for (size_t back = 1; back <= 3 && back <= n; back++) {
        const uint8_t b = p[n - back];
        if ((b & 0xc0) == 0x80) continue;
        const size_t whole = b >= 0xf0 ? 4 : b >= 0xe0 ? 3 : b >= 0xc0 ? 2 : 1;
        return whole > back ? back : 0;
    }
    return 0;
}

static bool kova_console_units(HANDLE console, const wchar_t *wide, int units) {
    DWORD wrote;
    for (int done = 0; done < units; done += (int)wrote)
        if (!WriteConsoleW(console, wide + done, (DWORD)(units - done), &wrote, NULL) || wrote == 0) return false;
    return true;
}

// Writes the bytes, U+FFFD for each that isn't UTF-8; false once the console fails, its error in
// `GetLastError()`. No lock or allocation: a fault's handler writes too.
static bool kova_console_write(HANDLE console, const uint8_t *p, size_t n) {
    wchar_t wide[KOVA_CONSOLE_PIECE]; // as many units as bytes, at the most
    while (n != 0) {
        size_t piece = n;
        if (n > KOVA_CONSOLE_PIECE) piece = KOVA_CONSOLE_PIECE - kova_utf8_cut(p, KOVA_CONSOLE_PIECE);
        const int units = MultiByteToWideChar(CP_UTF8, 0, (const char *)p, (int)piece, wide, KOVA_CONSOLE_PIECE);
        if (!kova_console_units(console, wide, units)) return false;
        p += piece;
        n -= piece;
    }
    return true;
}
