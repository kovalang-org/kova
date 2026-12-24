#include "driver.h"
#include <igzip_lib.h>

struct codec {
    struct isal_zstream encoder;
    struct inflate_state decoder;
    byte *level_buffer;
    int level;
    int format;  // the decoder's
};

static const int LEVEL_SIZES[] = {ISAL_DEF_LVL0_DEFAULT, ISAL_DEF_LVL1_DEFAULT, ISAL_DEF_LVL2_DEFAULT,
                                  ISAL_DEF_LVL3_DEFAULT};

void *codec_new(enum task task, int level) {
    struct codec *codec = malloc(sizeof *codec);
    CHECK(codec);
    codec->level = level;
    codec->format = task == DECODE_RAW ? ISAL_DEFLATE : ISAL_GZIP;
    codec->level_buffer = task == ENCODE ? malloc(LEVEL_SIZES[level] + 1) : NULL;
    return codec;
}

void codec_free(void *codec) {
    free(((struct codec *)codec)->level_buffer);
    free(codec);
}

// The library names no bound. It stores a block that would grow, given room to try.
size_t codec_bound(void *, size_t size) { return size + size / 8 + 1024; }

size_t codec_encode(void *codec, const byte *in, size_t size, byte *out, size_t room) {
    struct codec *c = codec;
    struct isal_zstream *s = &c->encoder;
    isal_deflate_stateless_init(s);
    s->level = c->level;
    s->level_buf = c->level_buffer;
    s->level_buf_size = LEVEL_SIZES[c->level];
    s->gzip_flag = IGZIP_GZIP;
    s->end_of_stream = 1;
    s->next_in = (byte *)in;
    s->avail_in = size;
    s->next_out = out;
    s->avail_out = room;
    CHECK(isal_deflate_stateless(s) == COMP_OK && s->avail_in == 0);
    return s->total_out;
}

size_t codec_decoded_size(const byte *in, size_t size) { return gzip_decoded_size(in, size); }

size_t codec_decode(void *codec, const byte *in, size_t size, byte *out, size_t room) {
    struct inflate_state *s = &((struct codec *)codec)->decoder;
    isal_inflate_init(s);
    s->crc_flag = ((struct codec *)codec)->format;
    s->next_in = (byte *)in;
    s->avail_in = size;
    s->next_out = out;
    s->avail_out = room;
    CHECK(isal_inflate_stateless(s) == ISAL_DECOMP_OK);
    return s->total_out;
}

void codec_stream(void *codec) {
    static byte out[PIECE_OUT];
    struct inflate_state *s = &((struct codec *)codec)->decoder;
    isal_inflate_init(s);
    s->crc_flag = ((struct codec *)codec)->format;
    while (s->block_state != ISAL_BLOCK_FINISH) {
        if (s->avail_in == 0) {
            size_t size;
            s->next_in = (byte *)next_input(&size);
            s->avail_in = size;
        }
        s->next_out = out;
        s->avail_out = PIECE_OUT;
        uint32_t before = s->avail_in;
        CHECK(isal_inflate(s) == ISAL_DECOMP_OK);
        size_t written = PIECE_OUT - s->avail_out;
        CHECK(written || s->avail_in < before || s->block_state == ISAL_BLOCK_FINISH);
        put(out, written);
    }
}
