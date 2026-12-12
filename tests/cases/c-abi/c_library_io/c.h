#include <stddef.h>
#include <stdint.h>

// Calls the library's own `stash_size` by name, as a C host does: a call of the library inside
// one of its own calls.
int64_t stash_call_size(const char *dir, size_t dir_len, const char *key, size_t key_len);
