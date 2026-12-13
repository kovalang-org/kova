// kstash.h: the C API of `kstash`, written by `kova build` with libkstash.a and libkstash.dylib.
// Link libkstash.a with -lm, or libkstash.dylib.
#ifndef LIBKSTASH_H
#define LIBKSTASH_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define KSTASH_FORMAT_VERSION UINT32_C(1)
#define KSTASH_OK INT32_C(0)
#define KSTASH_ERR_ARG (-INT32_C(1))
#define KSTASH_ERR_IO (-INT32_C(2))
#define KSTASH_ERR_NOSPACE (-INT32_C(3))
#define KSTASH_ERR_PERM (-INT32_C(4))
#define KSTASH_ERR_BUSY (-INT32_C(5))
#define KSTASH_MISS UINT32_C(4294967295)
#define KSTASH_MAX_VALUE UINT32_C(1048575)
#define KSTASH_SYNC_SEAL UINT32_C(1)

typedef struct Kstash Kstash;

typedef struct KstashOptions {
    uint64_t budget;
    uint32_t lock_timeout_ms;
    uint32_t flags;
} KstashOptions;

typedef struct KstashStats {
    uint64_t gets;
    uint64_t hits;
    uint64_t misses;
    uint64_t verify_failures;
    uint64_t written;
    uint64_t present;
    uint64_t too_large;
    uint64_t dropped;
    uint64_t promoted;
    uint64_t rolls;
    uint64_t evicted;
    uint64_t rebuilds;
    uint64_t wipes;
    uint64_t lock_wait_ns;
    uint64_t locked_ns;
    uint64_t bytes_written;
} KstashStats;

// Opens or creates a store. One thread at a time per handle. On failure returns NULL and sets status.
Kstash *kstash_open(const char *path, size_t path_len, KstashOptions opts, int32_t *status); /* NULL if there is none */

// Returns keys answered or KSTASH_ERR_ARG. One lens entry per 32-byte key: byte length or KSTASH_MISS.
// Hits are packed into out in key order. Retry the suffix if full; KSTASH_MAX_VALUE bytes guarantee progress.
int64_t kstash_get_many(Kstash *s, const uint8_t *keys, size_t keys_len, uint8_t *out, size_t out_len, uint32_t *lens, size_t lens_len);

// One length per 32-byte key, values packed in key order. Best effort; see stats for per-item outcomes.
int32_t kstash_put_many(Kstash *s, const uint8_t *keys, size_t keys_len, const uint8_t *values, size_t values_len, const uint32_t *lens, size_t lens_len);

// Cumulative counters for this handle.
void kstash_stats(const Kstash *s, KstashStats *out);

void kstash_close(Kstash *s); /* s may be NULL */

#ifdef __cplusplus
}
#endif

#endif
