#include <stddef.h>
#include <stdint.h>

// Packed, as a wire format: `len` lies off its alignment, and in a packed
// record inside another so do `inner.len` and `stamp`.
struct __attribute__((packed)) header {
    uint8_t tag;
    uint32_t len;
};
struct __attribute__((packed)) frame {
    uint16_t kind;
    struct header inner;
    uint64_t stamp;
};

// Each aborts on a misaligned address; they return the value they found.
uint32_t bump(uint32_t *len, uint32_t by);
void swap_pair(uint32_t *a, uint64_t *b);
void add_ten(uint32_t *n);

// Counted operands: an address, as it is, and a count; nothing is read at count 0.
uint64_t sum_words(const uint32_t *items, size_t count);
size_t text_length(const char *bytes, size_t count);
void raise_words(uint32_t *items, size_t count);
