#include "c.h"
#include "hacl/internal/Hacl_Hash_SHA2.h"

#include "hash.h"

#define sha256_init Hacl_Hash_SHA2_sha256_init
#define sha256_blocks Hacl_Hash_SHA2_sha256_update_nblocks
#define sha256_last Hacl_Hash_SHA2_sha256_update_last
#define sha256_finish Hacl_Hash_SHA2_sha256_finish
#define sha384_init Hacl_Hash_SHA2_sha384_init
#define sha384_blocks Hacl_Hash_SHA2_sha384_update_nblocks
#define sha384_last(total, m, in, st) Hacl_Hash_SHA2_sha384_update_last(FStar_UInt128_uint64_to_uint128(total), m, in, st)
#define sha384_finish Hacl_Hash_SHA2_sha384_finish
#define sha512_init Hacl_Hash_SHA2_sha512_init
#define sha512_blocks Hacl_Hash_SHA2_sha512_update_nblocks
#define sha512_last(total, m, in, st) Hacl_Hash_SHA2_sha512_update_last(FStar_UInt128_uint64_to_uint128(total), m, in, st)
#define sha512_finish Hacl_Hash_SHA2_sha512_finish

HASH(sha256, uint32_t, 8, 64)
HMAC(sha256, uint32_t, 8, 64, 32)
HASH(sha384, uint64_t, 8, 128)
HMAC(sha384, uint64_t, 8, 128, 48)
HASH(sha512, uint64_t, 8, 128)
HMAC(sha512, uint64_t, 8, 128, 64)
STREAM(sha384, uint64_t, Hacl_Streaming_MD_state_64, Hacl_Hash_SHA2_update_384, Hacl_Hash_SHA2_digest_384)
STREAM(sha512, uint64_t, Hacl_Streaming_MD_state_64, Hacl_Hash_SHA2_update_512, Hacl_Hash_SHA2_digest_512)
