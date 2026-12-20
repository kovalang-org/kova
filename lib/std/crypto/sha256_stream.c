#include "c.h"
#include "hacl/internal/Hacl_Hash_SHA2.h"
#include "hacl/internal/Vale.h"

#include "cpu.h"
#include "hash.h"

#define sha256_init Hacl_Hash_SHA2_sha256_init

static Hacl_Streaming_Types_error_code sha256_stream_update(Hacl_Streaming_MD_state_32 *h, uint8_t *in, uint32_t n) {
#if HACL_CAN_COMPILE_VALE
    if (kova__crypto_sha256_cpu()) {
        // Like HACL*, keep the last block even when full. STREAM has checked
        // the total and supplies a nonempty chunk. Vale takes blocks, not bytes.
        uint32_t used = h->total_len == 0 ? 0 : 1 + (h->total_len - 1) % 64;
        h->total_len += n;
        if (used && n > 64 - used) {
            memcpy(h->buf + used, in, 64 - used);
            sha256_update(h->block_state, h->buf, 1, (uint32_t *)Hacl_Hash_SHA2_k224_256);
            in += 64 - used;
            n -= 64 - used;
            used = 0;
        }
        uint32_t blocks = (n - 1) / 64;
        if (blocks) {
            sha256_update(h->block_state, in, blocks, (uint32_t *)Hacl_Hash_SHA2_k224_256);
            in += blocks * 64;
            n -= blocks * 64;
        }
        memcpy(h->buf + used, in, n);
        return Hacl_Streaming_Types_Success;
    }
#endif
    return Hacl_Hash_SHA2_update_256(h, in, n);
}

STREAM(sha256, uint32_t, Hacl_Streaming_MD_state_32, sha256_stream_update, Hacl_Hash_SHA2_digest_256)
