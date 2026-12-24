// Runs one library over some inputs, on one thread:
//
//   driver encode|decode|decode-raw fresh|reused|stream LEVEL ROUNDS OUT INPUT...
//
// `encode` and `decode` are of the library's own format, gzip or zstd. `decode-raw` is of deflate data without gzip's
// header and checksum. That doesn't state its decoded size, so each input is then given as PATH:SIZE.
//
// A round codes every input once. After ROUNDS rounds comes one more whose results are written to OUT/0, OUT/1, …,
// in the order of the inputs, so that every run is checked. The caller takes a run of 0 rounds from a run of n:
// what is left is n rounds alone, without the start of the process, the reading, the writing or the first touch.
//
//   fresh    a new context and output buffer for each input, which is in memory
//   reused   one context and one output buffer for all
//   stream   a new context for each input, a file that is read and decoded piece by piece (decode only)
#include "driver.h"
#include <fcntl.h>
#include <unistd.h>

struct input {
    char *path;
    byte *data;
    size_t size;
    size_t decoded;  // for raw deflate
};

static int in_file;
static FILE *out_file;

const byte *next_input(size_t *size) {
    static byte buffer[PIECE_IN];
    ssize_t got = read(in_file, buffer, PIECE_IN);
    CHECK(got >= 0);
    *size = got;
    return buffer;
}

void put(const byte *data, size_t size) {
    if (out_file) CHECK(fwrite(data, 1, size, out_file) == size);
}

static void load(struct input *input) {
    FILE *file = fopen(input->path, "rb");
    CHECK(file && fseek(file, 0, SEEK_END) == 0);
    input->size = ftell(file);
    rewind(file);
    CHECK(input->data = malloc(input->size + 1));
    CHECK(fread(input->data, 1, input->size, file) == input->size && fclose(file) == 0);
}

// How much room the output of an input needs.
static size_t output_room(enum task task, void *codec, const struct input *input) {
    if (task == ENCODE) return codec_bound(codec, input->size);
    return task == DECODE_RAW ? input->decoded : codec_decoded_size(input->data, input->size);
}

int main(int count, char **args) {
    CHECK(count > 6);
    enum task task = !strcmp(args[1], "encode") ? ENCODE : !strcmp(args[1], "decode") ? DECODE : DECODE_RAW;
    CHECK(task != DECODE_RAW || !strcmp(args[1], "decode-raw"));
    bool reused = !strcmp(args[2], "reused"), stream = !strcmp(args[2], "stream");
    CHECK(reused || stream || !strcmp(args[2], "fresh"));
    CHECK(task != ENCODE || !stream);
    int level = atoi(args[3]), inputs = count - 6;
    long rounds = atol(args[4]);

    struct input *in = calloc(inputs, sizeof *in);
    CHECK(in);
    void *shared = reused ? codec_new(task, level) : NULL;
    size_t shared_room = 1;
    for (int i = 0; i < inputs; i++) {
        in[i].path = args[6 + i];
        if (task == DECODE_RAW) {
            char *size = strrchr(in[i].path, ':');
            CHECK(size);
            *size = 0;
            in[i].decoded = strtoull(size + 1, NULL, 10);
        }
        if (!stream) load(&in[i]);
        if (reused) {
            size_t room = output_room(task, shared, &in[i]);
            if (room > shared_room) shared_room = room;
        }
    }
    byte *shared_out = reused ? malloc(shared_room) : NULL;

    for (long round = 0; round <= rounds; round++) {
        for (int i = 0; i < inputs; i++) {
            if (round == rounds) {
                char path[4096];
                CHECK(snprintf(path, sizeof path, "%s/%d", args[5], i) < (int)sizeof path);
                CHECK(out_file = fopen(path, "wb"));
            }
            void *codec = reused ? shared : codec_new(task, level);
            if (stream) {
                CHECK((in_file = open(in[i].path, O_RDONLY)) >= 0);
                codec_stream(codec);
                CHECK(close(in_file) == 0);
            } else {
                size_t room = output_room(task, codec, &in[i]);
                byte *out = reused ? shared_out : malloc(room + 1);
                CHECK(out);
                size_t size = task == ENCODE ? codec_encode(codec, in[i].data, in[i].size, out, room)
                                             : codec_decode(codec, in[i].data, in[i].size, out, room);
                put(out, size);
                if (!reused) free(out);
            }
            if (!reused) codec_free(codec);
            if (out_file) {
                CHECK(fclose(out_file) == 0);
                out_file = NULL;
            }
        }
    }
}
