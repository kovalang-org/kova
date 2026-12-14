// A record of two words aligned to 16 bytes by its first member.
#include <stdint.h>
#include <stdbool.h>
struct member16 { _Alignas(16) int64_t a; int64_t b; };

int64_t in_registers(int32_t k, struct member16 r, int32_t j);
int64_t on_stack(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, int64_t h,
                 int32_t k, struct member16 r, int32_t j);
struct member16 step(int32_t k, struct member16 r);

typedef int64_t (*registers_fn)(int32_t, struct member16, int32_t);
typedef int64_t (*stack_fn)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
                            int32_t, struct member16, int32_t);
typedef struct member16 (*step_fn)(int32_t, struct member16);
bool drive_registers(registers_fn f);
bool drive_stack(stack_fn f);
bool drive_step(step_fn f);
