#include <stdint.h>
#define BIG (((unsigned __int128)1 << 100) | 3)
#define DEBT (-((__int128)1 << 100))
void log_more(int count, ...);
void array_only(uint64_t words[4]);
struct kova_u256 { uint64_t words[4]; };
void wrong_layout(struct kova_u256 x);
void bad_callback(struct kova_u256 (*f)(struct kova_u256));
struct __attribute__((packed)) packet { uint8_t tag; __int128 value; };
typedef struct kova_i256 { _Alignas(16) uint64_t words[4]; } balance;
typedef balance (*adjust)(balance);
