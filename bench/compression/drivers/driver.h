// What a library gives the driver. Each library's file here implements these; driver.c does the rest.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned char byte;

#define CHECK(ok) \
    do { \
        if (!(ok)) { \
            fprintf(stderr, "%s:%d: failed: %s\n", __FILE__, __LINE__, #ok); \
            exit(1); \
        } \
    } while (0)

enum task { ENCODE, DECODE, DECODE_RAW };

// A context for one task. `codec_encode` or `codec_decode` may be called on it again and again.
void *codec_new(enum task task, int level);
void codec_free(void *codec);
size_t codec_bound(void *codec, size_t size);
size_t codec_encode(void *codec, const byte *in, size_t size, byte *out, size_t room);
size_t codec_decode(void *codec, const byte *in, size_t size, byte *out, size_t room);

// The decoded size that a compressed input states. Raw deflate has none, and the driver is told it.
size_t codec_decoded_size(const byte *in, size_t size);

// Decodes all of `next_input` into pieces of at most PIECE_OUT bytes, giving each to `put`.
void codec_stream(void *codec);

enum { PIECE_IN = 16 * 1024, PIECE_OUT = 64 * 1024 };

// The next piece of the input, read from its file. Size 0 at the end.
const byte *next_input(size_t *size);
void put(const byte *data, size_t size);

// gzip's last four bytes are the size, modulo 2^32.
static inline size_t gzip_decoded_size(const byte *in, size_t size) {
    CHECK(size >= 18);
    uint32_t decoded;
    memcpy(&decoded, in + size - 4, 4);
    return decoded;
}
