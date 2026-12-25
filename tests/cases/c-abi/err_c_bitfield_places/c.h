// GCC starts the bit-field at the 8 bytes its type is aligned to, Clang right after `tag`: `esi` or `edi`.
typedef int wide_int __attribute__((aligned(8)));
struct placed { char tag; wide_int bits : 3; } __attribute__((aligned(16)));
int placed_bits(struct placed v);

struct huge { __int128 bits : 100; };
int huge_bits(const struct huge *v);
