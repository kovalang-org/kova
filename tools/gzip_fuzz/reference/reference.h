#pragma once
#include <stddef.h>
#include <stdint.h>

// The outcome of a decoder: OK, or why it refused.
enum { REFERENCE_OK, REFERENCE_CORRUPT, REFERENCE_TRUNCATED };

// What an input holds, counted over a run.
enum {
    SEEN_STORED, SEEN_FIXED, SEEN_DYNAMIC, SEEN_WRITTEN, SEEN_ZLIB, SEEN_DAMAGED, SEEN_MENDED,
    SEEN_JOINED, SEEN_KINDS
};

// Puts input number `seed` in `out`, which has room for `room` bytes, and gives its length.
// Adds what it holds to `seen`, which has SEEN_KINDS counts.
size_t fuzz_input(uint64_t seed, uint8_t *out, size_t room, uint64_t *seen);

// What zlib makes of `input`, one gzip member after another to its end: an outcome above. The
// bytes it gave before that are in `out`, their number in `size`.
int32_t fuzz_reference(const uint8_t *input, size_t length, uint8_t *out, size_t room, size_t *size);
