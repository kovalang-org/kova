#include <stdint.h>
typedef unsigned __int128 amount;
struct kova_u256 { _Alignas(16) uint64_t words[4]; };
struct batch { uint8_t tag; amount ids[2]; struct kova_u256 values[2]; };
amount echo_pair(amount x);
struct kova_u256 echo_words(struct kova_u256 x);
void write_words(struct kova_u256 *out, const struct kova_u256 *x);
struct batch echo_batch(struct batch x);
amount spilled(uint8_t, uint16_t, uint32_t, uint64_t, uint64_t, uint64_t, amount, double, uint8_t);
amount callback(amount (*f)(amount), amount x);
struct kova_u256 apply(struct kova_u256 (*f)(struct kova_u256), struct kova_u256 x);
struct kova_u256 words_on_stack(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                                uint64_t, uint64_t, uint8_t, struct kova_u256, uint16_t);
#define TOP (((amount)1 << 100) | 3)
#define ALL ((amount)-1)

typedef __int128 delta;
struct kova_i256 { _Alignas(16) uint64_t words[4]; };
struct kova_i256 increment(struct kova_i256 x);
delta subtract(delta x, delta y);
delta packed(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
             uint64_t, uint64_t, uint8_t, uint8_t, delta, uint16_t, uint8_t, delta);
#define DEBT (-((delta)1 << 100))
struct token { amount id; };
struct fields { struct kova_u256 x; };
struct record { struct fields fields; };
struct token echo_token(struct token x);
struct record echo_record(struct record x);
struct token token_call(struct token (*f)(struct token), struct token x);
