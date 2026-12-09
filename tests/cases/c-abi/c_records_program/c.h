// The records this package passes by value, and the C that takes, returns and calls back with them.
#include <stdint.h>
#include <stdbool.h>
struct hfa3 { float a, b, c; };
struct hfa4d { double a, b, c, d; };
struct mixed { int64_t a; int32_t b; };
struct fi { double d; int32_t i; };
struct bytes3 { uint8_t a, b, c; };
struct big { int64_t a, b, c, d, e; };
struct hfa2f { float a, b; };

struct hfa3 hfa3_step(struct hfa3 v);
struct hfa4d hfa4d_step(struct hfa4d v);
struct mixed mixed_step(struct mixed v);
struct fi fi_step(struct fi v);
struct bytes3 bytes3_step(struct bytes3 v);
struct big big_step(struct big v);
struct hfa2f hfa2f_step(struct hfa2f v);
// Registers run out: records and scalars spill to the stack.
double spill(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g,
             struct mixed m, double x0, double x1, double x2, double x3, double x4, double x5,
             double x6, struct hfa3 h, struct bytes3 t, struct big big, float last, int8_t small);
double sum_doubles(int n, ...);
int8_t neg_byte(void);
uint16_t big_short(void);
char plain_char(void);

typedef struct hfa3 (*hfa3_fn)(struct hfa3);
typedef struct big (*big_fn)(struct big);
typedef struct mixed (*mixed_fn)(struct mixed);
typedef struct fi (*fi_fn)(struct fi);
typedef double (*spill_fn)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
             struct mixed, double, double, double, double, double, double,
             double, struct hfa3, struct bytes3, struct big, float, int8_t);
bool drive_hfa3(hfa3_fn f);
bool drive_big(big_fn f);
bool drive_mixed(mixed_fn f);
bool drive_fi(fi_fn f);
bool drive_spill(spill_fn f);
