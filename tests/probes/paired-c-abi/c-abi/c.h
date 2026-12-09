#include <stdbool.h>
#include <stdint.h>

int narrow_args(char, signed char, unsigned char, short, unsigned short, bool);
signed char dirty_s8(void);
unsigned char dirty_u8(void);
short dirty_s16(void);
unsigned short dirty_u16(void);
char dirty_char(void);
bool dirty_bool(void);
bool dirty_false(void);

struct is { int64_t i; double f; };
struct si { double f; int64_t i; };
struct wide { int64_t i; double f; int64_t j; };
struct is make_is(int64_t, double);
struct si make_si(double, int64_t);
struct wide spill(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
                  double, double, double, double, double, double, double, double, float, double,
                  struct is, struct si);
int mixed_args(struct is, struct si);
int spill_gpr(long, long, long, long, long, long, struct is, double);
int spill_sse(double, double, double, double, double, double, double, double, struct si, long);

uint32_t clobber(uint32_t);
void *construct(void);
void *absent(void);
int takes(const void *, const char *, const void *);
void dispose(void *);

__attribute__((visibility("hidden"))) int hidden_symbol(void);
float kova_native_rem_f32(float, float);

int va_banks(int, ...);
double va_mix(int, ...);
int32_t callback_roundtrip(int32_t (*cb)(int32_t));
int32_t inbound_narrow(void);
int32_t inbound_unaligned(void);

struct __attribute__((packed)) packed_arg { uint8_t tag; uint32_t word; };
uint32_t packed_change(uint32_t *);
uint32_t packed_read(struct packed_arg);
int call_converted(int null_nonempty);

// The bit-field starts at bit 63, so its storage touches both eightbytes.
struct __attribute__((packed, aligned(8))) abi_cross {
    uint8_t bytes[7];
    unsigned : 7;
    unsigned value : 9;
};
// The base type could extend past the first eightbyte, but the actual bits don't.
struct __attribute__((packed)) abi_mixed {
    uint8_t bytes[7];
    unsigned value : 3;
    double fraction;
};
struct __attribute__((packed)) abi_packed { uint8_t tag; uint32_t word; };
typedef long double abi_extended;
struct abi_fp80 { abi_extended value; };
struct abi_wide { unsigned flag : 3; uint32_t word; long double value; };

#define ABI_ROUNDTRIP(name) \
    struct abi_##name abi_##name##_make(void); \
    struct abi_##name abi_##name##_echo(struct abi_##name); \
    bool abi_##name##_ok(struct abi_##name); \
    bool abi_##name##_in(struct abi_##name (*)(struct abi_##name));
ABI_ROUNDTRIP(cross)
ABI_ROUNDTRIP(mixed)
ABI_ROUNDTRIP(packed)
ABI_ROUNDTRIP(wide)
#undef ABI_ROUNDTRIP

struct abi_fp80 abi_fp80_make(void);
struct abi_fp80 abi_fp80_echo(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, struct abi_fp80, uint64_t);
bool abi_fp80_ok(struct abi_fp80);
bool abi_fp80_in(struct abi_fp80 (*)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, struct abi_fp80, uint64_t));

struct abi_zero_width { float first; unsigned long : 0; float second; };
struct abi_zero_width abi_zero_width_shift(struct abi_zero_width);
bool abi_zero_width_in(struct abi_zero_width (*)(struct abi_zero_width));

struct __attribute__((packed)) abi_packed_fp80 { long double value; };
struct abi_packed_fp80 abi_packed_fp80_make(void);
bool abi_packed_fp80_ok(struct abi_packed_fp80);
struct abi_packed_fp80 abi_packed_fp80_echo(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, struct abi_packed_fp80, uint64_t);
bool abi_packed_fp80_in(struct abi_packed_fp80 (*)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, struct abi_packed_fp80, uint64_t));

// Past the eight registers of each bank: Apple's arm64 packs these by their own size and
// alignment, AAPCS64 and SysV give each an eight-byte slot.
int32_t stack_narrow(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
                     double, double, double, double, double, double, double, double,
                     int8_t, float, int16_t, float, int8_t);
int32_t stack_narrow_in(int32_t (*)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
                                    double, double, double, double, double, double, double, double,
                                    int8_t, float, int16_t, float, int8_t));
