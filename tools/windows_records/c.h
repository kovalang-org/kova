// Records whose layout Windows' C compilers and Linux's don't share, and one of each size a call treats apart.
#include <stdbool.h>
#include <stdint.h>

// Bit-fields fill a whole unit of their type, and another size of type starts another.
struct bits { char tag; int a : 5; unsigned b : 20; short c : 3; long long d : 40; int : 0; char e : 3; bool f : 1; long last; };
struct zeros { char a; long long : 0; char b; int c : 3; int : 0; char d; };
#pragma pack(push, 2)
struct tight { char tag; int a : 3; int : 4; long long n; };
#pragma pack(pop)
union shared { float value; long long : 7; int low : 9; };
struct far { char tag; _Alignas(32) int32_t n; };
// MinGW has 16 bytes for `long double` on x86-64, 8 on arm64.
struct exact { char tag; long double value; };

struct one { int8_t a; };
struct two { int16_t a; };
struct three { int8_t a[3]; };
struct four { float a; };
struct eight { float a, b; };
struct twelve { int32_t a, b, c; };
struct sixteen { double a, b; };

enum small { SMALL = -1 };
enum wide { WIDE = 0x100000000 };

// As the reader of this header has them, and `measure` as the C compiler has.
enum measure {
    BITS_SIZE = sizeof(struct bits), BITS_LAST = __builtin_offsetof(struct bits, last),
    ZEROS_SIZE = sizeof(struct zeros), ZEROS_B = __builtin_offsetof(struct zeros, b), ZEROS_D = __builtin_offsetof(struct zeros, d),
    TIGHT_SIZE = sizeof(struct tight), TIGHT_N = __builtin_offsetof(struct tight, n),
    SHARED_SIZE = sizeof(union shared), SHARED_ALIGNMENT = _Alignof(union shared),
    FAR_SIZE = sizeof(struct far), EXACT_SIZE = sizeof(struct exact), WIDE_SIZE = sizeof(enum wide), LONG_SIZE = sizeof(long),
};
int32_t measure(int32_t which);

struct bits bits_make(int32_t seed);
// The sum of its fields, by their names in C.
int64_t bits_sum(struct bits v);
struct zeros zeros_step(struct zeros v);
struct tight tight_step(struct tight v);
union shared shared_step(union shared v);
struct far far_step(struct far v);
struct exact exact_step(struct exact v);
double exact_value(const struct exact *v);
enum wide wide_step(enum small a, enum wide b);

typedef struct bits (*bits_fn)(int32_t before, struct bits v);
typedef struct exact (*exact_fn)(struct exact v, double after);
typedef struct one (__cdecl *one_fn)(struct one v);
typedef struct two (__stdcall *two_fn)(struct two v);
typedef struct three (*three_fn)(struct three v);
typedef struct four (*four_fn)(struct four v);
typedef struct eight (*eight_fn)(struct eight v);
typedef struct twelve (*twelve_fn)(struct twelve v);
typedef struct sixteen (*sixteen_fn)(struct sixteen v);

// Each calls back with a record and adds up what comes.
int64_t call_bits(bits_fn f);
double call_exact(exact_fn f);
double __stdcall call_sizes(one_fn f1, two_fn f2, three_fn f3, four_fn f4, eight_fn f8, twelve_fn f12, sixteen_fn f16);

// `n` pairs of an `int` and a `double`.
double sum_pairs(int32_t n, ...);

// A record of each size up to 17 bytes, one more than any register holds, and one that `fill` numbers from `first` on.
#define SIZED(n) struct b##n { uint8_t a[n]; }; struct b##n fill##n(uint8_t first)
SIZED(1); SIZED(2); SIZED(3); SIZED(4); SIZED(5); SIZED(6); SIZED(7); SIZED(8); SIZED(9);
SIZED(10); SIZED(11); SIZED(12); SIZED(13); SIZED(14); SIZED(15); SIZED(16); SIZED(17);

// How many of the records, filled from their size on, came with a wrong byte. The first four arguments travel in registers.
int32_t rising(struct b1 v1, struct b2 v2, struct b3 v3, struct b4 v4, struct b5 v5, struct b6 v6, struct b7 v7,
    struct b8 v8, struct b9 v9, struct b10 v10, struct b11 v11, struct b12 v12, struct b13 v13, struct b14 v14,
    struct b15 v15, struct b16 v16, struct b17 v17);
int32_t falling(struct b17 v17, struct b16 v16, struct b15 v15, struct b14 v14, struct b13 v13, struct b12 v12,
    struct b11 v11, struct b10 v10, struct b9 v9, struct b8 v8, struct b7 v7, struct b6 v6, struct b5 v5,
    struct b4 v4, struct b3 v3, struct b2 v2, struct b1 v1);
typedef int32_t (*sized_fn)(struct b1 v1, struct b2 v2, struct b3 v3, struct b4 v4, struct b5 v5, struct b6 v6,
    struct b7 v7, struct b8 v8, struct b9 v9, struct b10 v10, struct b11 v11, struct b12 v12, struct b13 v13,
    struct b14 v14, struct b15 v15, struct b16 v16, struct b17 v17);
int32_t call_rising(sized_fn f);
