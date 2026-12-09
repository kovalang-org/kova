// A C program that uses the library through cabi.h, as cache.kova's header comment says: the
// codes by their names in cabi.h, the length asked for first with no buffer, copies on both sides,
// NULL to free.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(address_sanitizer)
#include <sanitizer/lsan_interface.h>
#endif

#include "cabi.h"

// A code by its name in cabi.h.
static const char *said(int32_t rc) {
    switch (rc) {
    case CABI_OK:
        return "CABI_OK";
    case CABI_NOT_FOUND:
        return "CABI_NOT_FOUND";
    case CABI_FULL:
        return "CABI_FULL";
    case CABI_TOO_SMALL:
        return "CABI_TOO_SMALL";
    }
    return "unknown";
}

static int32_t put(Cache *cache, const char *key, const char *val) {
    return cabi_cache_put(cache, key, strlen(key), val, strlen(val));
}

// Asks whether the key is there and the length of its value with no buffer, then reads the value
// into a buffer of that length.
static void show(const Cache *cache, const char *key) {
    size_t len = 0;
    int32_t rc = cabi_cache_get(cache, key, strlen(key), NULL, 0, &len);
    if (rc == CABI_NOT_FOUND) {
        printf("get %s: not found\n", key);
        return;
    }
    char *buf = malloc(len + 1);  // + 1: never malloc(0)
    rc = cabi_cache_get(cache, key, strlen(key), (uint8_t *)buf, len, &len);
    printf("get %s: %s, %zu bytes, \"%.*s\"\n", key, said(rc), len, (int)len, buf);
    free(buf);
}

int main(void) {
    printf("cabi_cache_new(0) is NULL: %d\n", cabi_cache_new(0) == NULL);
    Cache *cache = cabi_cache_new(2);

    // put copies: the key and value buffers are the caller's to change at once.
    char key[] = "alpha";
    char val[] = "first";
    printf("put alpha: %s\n", said(put(cache, key, val)));
    memcpy(key, "gamma", 5);
    memcpy(val, "THIRD", 5);
    show(cache, "alpha");

    printf("put beta: %s\n", said(put(cache, "beta", "second")));
    printf("put gamma, full: %s\n", said(put(cache, "gamma", "third")));
    printf("put alpha again: %s\n", said(put(cache, "alpha", "one")));
    printf("put empty value: %s\n", said(put(cache, "beta", "")));
    show(cache, "alpha");
    show(cache, "beta");
    show(cache, "gamma");
    printf("size: %zu\n", cabi_cache_size(cache));

    // A buffer one byte short.
    size_t len = 0;
    uint8_t small[2];
    int32_t rc = cabi_cache_get(cache, "alpha", 5, small, sizeof small, &len);
    printf("get alpha into 2 bytes: %s, %zu\n", said(rc), len);

    printf("remove alpha: %s\n", said(cabi_cache_remove(cache, "alpha", 5)));
    printf("remove alpha again: %s\n", said(cabi_cache_remove(cache, "alpha", 5)));
    printf("size: %zu\n", cabi_cache_size(cache));
    cabi_cache_free(cache);
    cabi_cache_free(NULL);

    printf("crc32(\"123456789\"): %08x\n", cabi_crc32((const uint8_t *)"123456789", 9));
    printf("crc32 of nothing: %08x\n", cabi_crc32(NULL, 0));
    fflush(stdout);

    // Every cache freed: the panic below ends the run before the leak check at exit.
#if __has_feature(address_sanitizer)
    __lsan_do_leak_check();
#endif

    // A NULL cache where one is expected panics at the entry point.
    return cabi_cache_put(NULL, "k", 1, "v", 1);
}
