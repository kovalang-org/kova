#define _GNU_SOURCE
#include "c.h"

#include <malloc.h>
#include <string.h>

void __real_free(void *p);

static const uint8_t *watched;
static size_t watched_n;
static int32_t wiped = -1;
static int32_t keys_freed = 0;
static int32_t aes_keys_freed = 0;
static uint8_t keystream[32];
static int32_t keystream_set = 0;
static int32_t keystreams_freed = 0;

void probe_watch(const uint8_t *p, size_t n) {
    watched = p;
    watched_n = n;
}

int32_t probe_wiped(void) {
    return wiped;
}

int32_t probe_keys_freed(void) {
    return keys_freed;
}

int32_t probe_aes_keys_freed(void) {
    return aes_keys_freed;
}

void probe_keystream(const uint8_t *p) {
    memcpy(keystream, p, sizeof keystream);
    keystream_set = 1;
}

int32_t probe_keystreams_freed(void) {
    return keystreams_freed;
}

void __wrap_free(void *p) {
    uint8_t key[32];
    memset(key, 0xa5, sizeof key);
    if (p != NULL && memmem(p, malloc_usable_size(p), key, sizeof key) != NULL) keys_freed++;
    memset(key, 0x3c, sizeof key);
    if (p != NULL && memmem(p, malloc_usable_size(p), key, sizeof key) != NULL) aes_keys_freed++;
    if (p != NULL && keystream_set && memmem(p, malloc_usable_size(p), keystream, sizeof keystream) != NULL) keystreams_freed++;
    if (p != NULL && p == watched) {
        wiped = 1;
        for (size_t i = 0; i < watched_n; i++) if (watched[i] != 0) wiped = 0;
        watched = NULL;
    }
    __real_free(p);
}
