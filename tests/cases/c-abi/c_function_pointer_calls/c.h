#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Drive the imported C ABI, without a Kova-to-C bridge preparing the call frame.
#define SCALAR(name, type, delta)                         \
    typedef type (*name##_fn)(type);                      \
    static inline type name##_step(type x) {             \
        return (type)(x + (delta));                       \
    }                                                    \
    static inline name##_fn get_##name(void) {            \
        return name##_step;                              \
    }
SCALAR(s8, int8_t, -3)
SCALAR(u8, uint8_t, 3)
SCALAR(s16, int16_t, -3)
SCALAR(u16, uint16_t, 3)
SCALAR(s32, int32_t, -3)
SCALAR(u32, uint32_t, 3)
SCALAR(s64, int64_t, -3)
SCALAR(u64, uint64_t, 3)
SCALAR(size, size_t, 3)
SCALAR(byte, char, 1)
SCALAR(real32, float, 0.5f)
SCALAR(real64, double, 0.5)
#undef SCALAR

typedef bool (*flag_fn)(bool);
static inline bool invert_flag(bool x) { return !x; }
static inline flag_fn get_flag(void) { return invert_flag; }

typedef uint16_t *(*pointer_fn)(uint16_t *);
static inline uint16_t *bump(uint16_t *p) { *p += 7; return p; }
static inline pointer_fn get_pointer(void) { return bump; }

typedef u16_fn (*code_fn)(u16_fn);
static inline u16_fn identity_code(u16_fn f) { return f; }
static inline code_fn get_code(void) { return identity_code; }

struct mixed { double f; uint64_t n; };
struct large { uint64_t a, b, c; };
struct __attribute__((packed)) unaligned { uint8_t a; uint64_t b; };

// Independent XMM and integer register banks, both exhausted before `m`.
// `large` also uses the hidden return pointer, ahead of the first integer.
typedef struct large (*large_fn)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                                double, double, double, double, double, double, double, double,
                                struct mixed, struct large, struct unaligned, int16_t, float);
static inline struct large stack_and_sret(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e,
                                          double f, double g, double h, double i, double j, double k, double l, double m,
                                          struct mixed pair, struct large big, struct unaligned packed, int16_t n, float o) {
    return (struct large){
        a + 2*b + 3*c + 4*d + 5*e + pair.n + big.a,
        (uint64_t)(f + 2*g + 3*h + 4*i + 5*j + 6*k + 7*l + 8*m + pair.f + o) + big.b,
        packed.b + big.c + packed.a - (uint64_t)n,
    };
}
static inline large_fn get_large(void) { return stack_and_sret; }

typedef struct unaligned (*packed_fn)(struct unaligned);
static inline struct unaligned step_packed(struct unaligned p) { p.b += p.a; return p; }
static inline packed_fn get_packed(void) { return step_packed; }

typedef struct mixed (*mixed_fn)(struct mixed);
static inline struct mixed step_mixed(struct mixed p) { p.f *= 2; p.n += 5; return p; }
static inline mixed_fn get_mixed(void) { return step_mixed; }

union number { uint64_t as_int; double as_float; };
typedef union number (*union_fn)(union number);
static inline union number step_union(union number n) { n.as_int += 9; return n; }
static inline union_fn get_union(void) { return step_union; }

// A bare long double is not a Kova type; a C record still carries it by value.
struct extended { long double x; };
typedef struct extended (*extended_fn)(struct extended);
static inline struct extended step_extended(struct extended v) { v.x += 0.5L; return v; }
static inline extended_fn get_extended(void) { return step_extended; }
static inline struct extended make_extended(void) { return (struct extended){ 1.25L }; }
static inline double read_extended(struct extended v) { return (double)v.x; }

// C builds the input independently and checks the return from the export.
#define INBOUND(name) bool drive_##name(name##_fn);
INBOUND(s8) INBOUND(u8) INBOUND(s16) INBOUND(u16) INBOUND(s32) INBOUND(u32)
INBOUND(s64) INBOUND(u64) INBOUND(size) INBOUND(byte) INBOUND(flag)
INBOUND(real32) INBOUND(real64)
bool drive_pointer(void (*f)(uint16_t *));
bool drive_code(uint16_t (*f)(u16_fn));
INBOUND(mixed) INBOUND(large) INBOUND(packed) INBOUND(union) INBOUND(extended)

struct reversed { uint64_t n; double f; };
struct integers { int64_t a; uint64_t b; };
struct reals { float a, b; double c; };
struct merged { float f; uint32_t n; };
#define RECORD(name) \
    typedef struct name (*name##_fn)(struct name); \
    name##_fn get_##name(void); \
    INBOUND(name)
RECORD(reversed) RECORD(integers) RECORD(reals) RECORD(merged)
#undef RECORD
#undef INBOUND

typedef int8_t (*narrow_signed_fn)(void);
typedef uint16_t (*narrow_unsigned_fn)(void);
narrow_signed_fn get_narrow_signed(void);
narrow_unsigned_fn get_narrow_unsigned(void);

typedef uint8_t (*fill_fn)(uint8_t, uint8_t, uint8_t, uint8_t, uint8_t, uint8_t *, size_t);
bool drive_fill(fill_fn);
fill_fn get_fill(void);
void drive_copy(void *, void (*)(void *, const uint8_t *, size_t));
