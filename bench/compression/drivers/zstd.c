#include "driver.h"
#include <zstd.h>

static bool is_encoder;

void *codec_new(enum task task, int level) {
    CHECK(task != DECODE_RAW);
    is_encoder = task == ENCODE;
    if (!is_encoder) {
        ZSTD_DCtx *decoder = ZSTD_createDCtx();
        CHECK(decoder);
        return decoder;
    }
    ZSTD_CCtx *encoder = ZSTD_createCCtx();
    CHECK(encoder);
    // The checksum is what the `zstd` command writes.
    CHECK(!ZSTD_isError(ZSTD_CCtx_setParameter(encoder, ZSTD_c_compressionLevel, level)));
    CHECK(!ZSTD_isError(ZSTD_CCtx_setParameter(encoder, ZSTD_c_checksumFlag, 1)));
    return encoder;
}

void codec_free(void *codec) {
    if (is_encoder) ZSTD_freeCCtx(codec);
    else ZSTD_freeDCtx(codec);
}

size_t codec_bound(void *, size_t size) { return ZSTD_compressBound(size); }

size_t codec_encode(void *codec, const byte *in, size_t size, byte *out, size_t room) {
    size_t written = ZSTD_compress2(codec, out, room, in, size);
    CHECK(!ZSTD_isError(written));
    return written;
}

size_t codec_decoded_size(const byte *in, size_t size) {
    unsigned long long decoded = ZSTD_getFrameContentSize(in, size);
    CHECK(decoded < ZSTD_CONTENTSIZE_ERROR);
    return decoded;
}

size_t codec_decode(void *codec, const byte *in, size_t size, byte *out, size_t room) {
    size_t written = ZSTD_decompressDCtx(codec, out, room, in, size);
    CHECK(!ZSTD_isError(written));
    return written;
}

void codec_stream(void *codec) {
    static byte out[PIECE_OUT];
    ZSTD_inBuffer from = {0};
    for (size_t status = 1; status != 0;) {
        if (from.pos == from.size) {
            size_t size;
            from.src = next_input(&size);
            from.size = size;
            from.pos = 0;
        }
        ZSTD_outBuffer to = {out, PIECE_OUT, 0};
        size_t before = from.pos;
        status = ZSTD_decompressStream(codec, &to, &from);
        CHECK(!ZSTD_isError(status));
        CHECK(status == 0 || to.pos || from.pos > before);
        put(out, to.pos);
    }
}
