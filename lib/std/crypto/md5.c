#include "c.h"
#include "hacl/internal/Hacl_Hash_MD5.h"

#include "hash.h"

#define md5_init Hacl_Hash_MD5_init
#define md5_blocks(m, in, st) Hacl_Hash_MD5_update_multi(st, in, (uint32_t)(m) / 64)
#define md5_last(total, m, in, st) Hacl_Hash_MD5_update_last(st, (total) - (m), in, m)
#define md5_finish Hacl_Hash_MD5_finish

HASH(md5, uint32_t, 4, 64)
STREAM(md5, uint32_t, Hacl_Streaming_MD_state_32, Hacl_Hash_MD5_update, Hacl_Hash_MD5_digest)
