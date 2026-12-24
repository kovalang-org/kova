#include "driver.h"
#include <libdeflate.h>

#ifdef BASELINE
// The library is linked without the file that asks the processor what it has. These stand in for it: SSE2 alone.
uint32_t libdeflate_x86_cpu_features = 1u << 31 | 1u << 0;
void libdeflate_init_x86_cpu_features(void) {}
#endif

// A context is a compressor or a decompressor, and each has its own way to be freed.
static enum task task_now;

void *codec_new(enum task task, int level) {
    task_now = task;
    void *codec = task == ENCODE ? (void *)libdeflate_alloc_compressor(level) : libdeflate_alloc_decompressor();
    CHECK(codec);
    return codec;
}

void codec_free(void *codec) {
    if (task_now == ENCODE) libdeflate_free_compressor(codec);
    else libdeflate_free_decompressor(codec);
}

size_t codec_bound(void *codec, size_t size) { return libdeflate_gzip_compress_bound(codec, size); }

size_t codec_encode(void *codec, const byte *in, size_t size, byte *out, size_t room) {
    size_t written = libdeflate_gzip_compress(codec, in, size, out, room);
    CHECK(written > 0);
    return written;
}

size_t codec_decoded_size(const byte *in, size_t size) { return gzip_decoded_size(in, size); }

size_t codec_decode(void *codec, const byte *in, size_t size, byte *out, size_t room) {
    size_t written;
    CHECK((task_now == DECODE_RAW ? libdeflate_deflate_decompress : libdeflate_gzip_decompress)(
              codec, in, size, out, room, &written) == LIBDEFLATE_SUCCESS);
    return written;
}

void codec_stream(void *) { CHECK(!"libdeflate has no streaming decoder"); }
