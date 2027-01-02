typedef unsigned __int128 amount;
static inline amount total(void) { return (amount)1 << 70; }

#include <stdint.h>
typedef struct kova_u256 { _Alignas(16) uint64_t words[4]; } quantity;
typedef quantity total_amount;
typedef struct kova_i256 { _Alignas(16) uint64_t words[4]; } balance;
