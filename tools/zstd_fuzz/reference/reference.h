#pragma once
#include <stddef.h>
#include <stdint.h>

// The outcome of a decoder: OK, or why it refused.
enum { REFERENCE_OK, REFERENCE_CORRUPT, REFERENCE_TRUNCATED, REFERENCE_TOO_LARGE, REFERENCE_UNSUPPORTED };

// What an input holds, counted over a run.
enum {
    SEEN_COMPRESSED, SEEN_COMPOSED, SEEN_DAMAGED, SEEN_JOINED, SEEN_SKIPPED, SEEN_RAW, SEEN_REPEATED, SEEN_BLOCKS,
    SEEN_AT_WINDOW, SEEN_PAST_WINDOW, SEEN_KINDS
};

// Puts input number `seed` in `out`, which has room for `room` bytes, and gives its length.
size_t fuzz_input(uint64_t seed, uint8_t *out, size_t room);

// Decodes `input`, one frame after another to its end, with libzstd; the bytes it gave are in `out`, their number is
// the result. What it found is kept for `fuzz_expect`.
size_t fuzz_reference(const uint8_t *input, size_t length, uint8_t *out, size_t room);

// The outcome that a decoder should have for the last input with this `limit`, which refuses a window over `widest`,
// and in `due` how many bytes it should give before that. `also` is a second outcome that is right.
int32_t fuzz_expect(uint64_t limit, uint64_t widest, uint64_t *due, int32_t *also);

// How often each kind above was seen.
uint64_t fuzz_seen(int32_t kind);

// Puts plain data number `seed`, for an encoder, in `out`, and gives its length.
size_t fuzz_plain(uint64_t seed, uint8_t *out, size_t room);
