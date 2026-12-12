#include <stddef.h>
#include <stdint.h>

#include "c.h"

int64_t stash_size(const char *dir, size_t dir_len, const char *key, size_t key_len);

int64_t stash_call_size(const char *dir, size_t dir_len, const char *key, size_t key_len) {
    return stash_size(dir, dir_len, key, key_len);
}
