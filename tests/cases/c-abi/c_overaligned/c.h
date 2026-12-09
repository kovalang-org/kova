#ifndef KOVA_OVERALIGNED_H
#define KOVA_OVERALIGNED_H
#include <stdbool.h>
#include <stdint.h>

struct __attribute__((aligned(32))) wide32 { uint64_t n; };
struct __attribute__((aligned(64))) wide64 { uint64_t n; };
struct __attribute__((aligned(8192))) wide_page { uint64_t n; };

typedef struct wide64 (*wide_fn)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                                 uint64_t, uint64_t, struct wide32, struct wide64, uint64_t);
typedef struct wide32 (*small_wide_fn)(struct wide32);

struct wide64 wide_step(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                        uint64_t, struct wide32, struct wide64, uint64_t);
struct wide32 wide_step32(struct wide32);
struct wide_page wide_step_page(struct wide_page);
bool wide_check_page(const struct wide_page *value, uint64_t n);
wide_fn wide_get(void);
uint64_t wide_inbound(wide_fn, small_wide_fn);
bool wide_backtrace(void);
bool wide_check32(const struct wide32 *value, uint64_t n);
bool wide_check64(const struct wide64 *value, uint64_t n);
const struct wide32 *wide_global32(void);
const struct wide64 *wide_global64(void);
#endif
