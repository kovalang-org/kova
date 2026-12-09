// Declared, defined nowhere: its library isn't linked.
int checksum_of(int seed);
// Defined `inline` without `static`: C makes no symbol of it, which a source would declare `extern`.
inline __attribute__((noinline)) int checksum_inline(int seed) { return seed + 1; }
