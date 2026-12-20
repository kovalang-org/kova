#include "c.h"
#include "hacl/internal/Hacl_Hash_SHA1.h"

#include "hash.h"

#define sha1_init Hacl_Hash_SHA1_init
#define sha1_blocks(m, in, st) Hacl_Hash_SHA1_update_multi(st, in, (uint32_t)(m) / 64)
#define sha1_last(total, m, in, st) Hacl_Hash_SHA1_update_last(st, (total) - (m), in, m)
#define sha1_finish Hacl_Hash_SHA1_finish

HASH(sha1, uint32_t, 5, 64)
HMAC(sha1, uint32_t, 5, 64, 20)
STREAM(sha1, uint32_t, Hacl_Streaming_MD_state_32, Hacl_Hash_SHA1_update, Hacl_Hash_SHA1_digest)
