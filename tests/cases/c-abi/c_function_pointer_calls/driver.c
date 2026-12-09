#include "c.h"

#define DRIVE(name, in, want) bool drive_##name(name##_fn f) { return f(in) == (want); }
DRIVE(s8, -100, -103)
DRIVE(u8, 240, 243)
DRIVE(s16, -30000, -30003)
DRIVE(u16, 60000, 60003)
DRIVE(s32, INT32_C(-2000000000), INT32_C(-2000000003))
DRIVE(u32, UINT32_C(4000000000), UINT32_C(4000000003))
DRIVE(s64, INT64_C(-8000000000000000000), INT64_C(-8000000000000000003))
DRIVE(u64, UINT64_C(16000000000000000000), UINT64_C(16000000000000000003))
DRIVE(size, UINT64_C(10000000000), UINT64_C(10000000003))
DRIVE(byte, (char)254, (char)255)
DRIVE(real32, -3.25f, -2.75f)
DRIVE(real64, 23.0625, 23.5625)
#undef DRIVE

bool drive_flag(flag_fn f) { return f(false) && !f(true); }
bool drive_pointer(void (*f)(uint16_t *)) {
    uint16_t n = 13;
    f(&n);
    f(NULL);
    return n == 20;
}
bool drive_code(uint16_t (*f)(u16_fn)) { return f(u16_step) == 65003; }
bool drive_mixed(mixed_fn f) {
    struct mixed r = f((struct mixed){12.5, 13});
    return r.f == 25.0 && r.n == 18;
}
bool drive_large(large_fn f) {
    struct large r = f(1, 2, 3, 4, 5, 1, 2, 3, 4, 5, 6, 7, 8,
                       (struct mixed){12.5, 13}, (struct large){17, 21, 24}, (struct unaligned){2, 100}, -4, 0.5f);
    return r.a == 85 && r.b == 238 && r.c == 130;
}
bool drive_packed(packed_fn f) {
    struct unaligned r = f((struct unaligned){2, 100});
    return r.a == 2 && r.b == 102;
}
bool drive_union(union_fn f) { return f((union number){.as_int = 24}).as_int == 33; }
bool drive_extended(extended_fn f) { return f(make_extended()).x == 1.75L; }

#define RECORD(name, body) \
    static struct name step_##name(struct name v) { body; return v; } \
    name##_fn get_##name(void) { return step_##name; }
RECORD(reversed, v.n += 5; v.f *= 2)
RECORD(integers, v.a -= 21; v.b += 31)
RECORD(reals, v.a *= 2; v.b -= 3; v.c += 0.5)
RECORD(merged, v.f += 0.5f; v.n += 72)
#undef RECORD

bool drive_reversed(reversed_fn f) {
    struct reversed r = f((struct reversed){13, 12.5});
    return r.n == 18 && r.f == 25.0;
}
bool drive_integers(integers_fn f) {
    struct integers r = f((struct integers){-70000000000, 100000000000});
    return r.a == -70000000021 && r.b == 100000000031;
}
bool drive_reals(reals_fn f) {
    struct reals r = f((struct reals){1.25f, -5.5f, 7.25});
    return r.a == 2.5f && r.b == -8.5f && r.c == 7.75;
}
bool drive_merged(merged_fn f) {
    struct merged r = f((struct merged){-7.25f, 19});
    return r.f == -6.75f && r.n == 91;
}

// Hand C ABI values to the caller with known garbage above their widths. Apple's arm64 ABI has
// the callee extend a narrow result to 32 bits, so only the bits above those are garbage there.
// Instructions are separated by newlines: Apple's assembler reads `;` as the start of a comment,
// which would leave each function its first instruction and fall through into the next.
#if defined(__aarch64__) && defined(__APPLE__)
__attribute__((naked)) static int8_t dirty_signed(void) {
    __asm__("movz x0, #0xff80\n movk x0, #0xffff, lsl #16\n movk x0, #0x89ab, lsl #32\n movk x0, #0x4267, lsl #48\n ret");
}
__attribute__((naked)) static uint16_t dirty_unsigned(void) {
    __asm__("movz x0, #0xef42\n movk x0, #0x89ab, lsl #32\n movk x0, #0x4267, lsl #48\n ret");
}
#elif defined(__aarch64__)
__attribute__((naked)) static int8_t dirty_signed(void) {
    __asm__("movz x0, #0x1280; movk x0, #0xcdef, lsl #16; movk x0, #0x89ab, lsl #32; movk x0, #0x4267, lsl #48; ret");
}
__attribute__((naked)) static uint16_t dirty_unsigned(void) {
    __asm__("movz x0, #0xef42; movk x0, #0xcdef, lsl #16; movk x0, #0x89ab, lsl #32; movk x0, #0x4267, lsl #48; ret");
}
#else
__attribute__((naked)) static int8_t dirty_signed(void) {
    __asm__("movabs $0x426789abcdef1280, %rax; ret");
}
__attribute__((naked)) static uint16_t dirty_unsigned(void) {
    __asm__("movabs $0x426789abcdefef42, %rax; ret");
}
#endif
narrow_signed_fn get_narrow_signed(void) { return dirty_signed; }
narrow_unsigned_fn get_narrow_unsigned(void) { return dirty_unsigned; }

bool drive_fill(fill_fn f) {
    uint8_t bytes[] = {42, 0, 0, 0, 61};
    return f(1, 2, 3, 4, 5, bytes + 1, 3) == 15 && bytes[0] == 42 &&
        bytes[1] == 15 && bytes[2] == 3 && bytes[4] == 61;
}

static uint8_t fill_items(uint8_t a, uint8_t b, uint8_t c, uint8_t d, uint8_t e, uint8_t *out, size_t len) {
    if (len != 3) return 0;
    out[0] = a + b + c + d + e;
    out[1] = (uint8_t)len;
    return out[0];
}
fill_fn get_fill(void) { return fill_items; }

void drive_copy(void *ctx, void (*copy)(void *, const uint8_t *, size_t)) {
    uint8_t bytes[] = {11, 22};
    copy(ctx, bytes, sizeof bytes);
    bytes[0] = 31;
    bytes[1] = 42;
    copy(ctx, bytes, sizeof bytes);
    copy(ctx, NULL, 0);
}
