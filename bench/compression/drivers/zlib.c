// For zlib and the two libraries with its interface, zlib-ng and zlib-rs.
#include "driver.h"
#include <zlib.h>

static bool is_encoder;

void *codec_new(enum task task, int level) {
    is_encoder = task == ENCODE;
    z_stream *s = calloc(1, sizeof *s);
    CHECK(s);
    // The window has 15 bits. 16 more asks for gzip, and a negative number for raw deflate.
    CHECK((is_encoder ? deflateInit2(s, level, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY)
                      : inflateInit2(s, task == DECODE_RAW ? -15 : 15 + 16)) == Z_OK);
    return s;
}

void codec_free(void *codec) {
    CHECK((is_encoder ? deflateEnd(codec) : inflateEnd(codec)) == Z_OK);
    free(codec);
}

size_t codec_bound(void *codec, size_t size) { return deflateBound(codec, size); }

static void point(z_stream *s, const byte *in, size_t size, byte *out, size_t room) {
    s->next_in = (byte *)in;
    s->avail_in = size;
    s->next_out = out;
    s->avail_out = room;
}

size_t codec_encode(void *codec, const byte *in, size_t size, byte *out, size_t room) {
    CHECK(deflateReset(codec) == Z_OK);
    point(codec, in, size, out, room);
    CHECK(deflate(codec, Z_FINISH) == Z_STREAM_END);
    return ((z_stream *)codec)->total_out;
}

size_t codec_decoded_size(const byte *in, size_t size) { return gzip_decoded_size(in, size); }

size_t codec_decode(void *codec, const byte *in, size_t size, byte *out, size_t room) {
    CHECK(inflateReset(codec) == Z_OK);
    // zlib takes no null output, and an empty one needs no room.
    point(codec, in, size, out, room);
    CHECK(inflate(codec, Z_FINISH) == Z_STREAM_END);
    return ((z_stream *)codec)->total_out;
}

void codec_stream(void *codec) {
    static byte out[PIECE_OUT];
    z_stream *s = codec;
    for (int status = Z_OK; status != Z_STREAM_END;) {
        if (s->avail_in == 0) {
            size_t size;
            s->next_in = (byte *)next_input(&size);
            s->avail_in = size;
        }
        s->next_out = out;
        s->avail_out = PIECE_OUT;
        // Out of input as well as output is Z_BUF_ERROR, and so an error here.
        status = inflate(s, Z_NO_FLUSH);
        CHECK(status == Z_OK || status == Z_STREAM_END);
        put(out, PIECE_OUT - s->avail_out);
    }
}
