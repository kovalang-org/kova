// Byte lookup for UTF-8 validation. Like Teddy, use the cached feature check.
#define KOVA_UTF8_TARGET __attribute__((target("ssse3")))
static inline int kova_utf8_runs(void) {
    return kova_find_cpu() & KOVA_CPU_SSSE3;
}
static inline KOVA_UTF8_TARGET kova_u8x16 kova_utf8_lookup(kova_u8x16 table, kova_u8x16 index) {
    return (kova_u8x16)__builtin_ia32_pshufb128((kova_i8x16)table, (kova_i8x16)index);
}
static inline int kova_utf8_high(kova_u8x16 x) {
    return __builtin_ia32_pmovmskb128((kova_i8x16)x);
}
