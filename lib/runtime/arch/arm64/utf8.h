#define KOVA_UTF8_TARGET
#define kova_utf8_lookup kova_teddy_tbl
static inline int kova_utf8_runs(void) { return 1; }
static inline int kova_utf8_high(kova_u8x16 x) {
    kova_u8x16 high;
    __asm__("umaxv %b0, %1.16b" : "=w"(high) : "w"(x));
    return high[0] >> 7;
}
