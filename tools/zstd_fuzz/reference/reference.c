// Makes inputs for a zstd decoder and says what libzstd makes of them.
//
// An input is one or more frames, with frames to be skipped among them. A frame comes from libzstd's own compressor,
// with any of its parameters, or from `compose`, which writes blocks that no compressor makes: random codes in every
// mode, any lengths, offsets at the edges of what is allowed and past them. Then some are damaged.
//
// `fuzz.py` adds a line to libzstd's decoder at two places, which call `fuzz_offset` and `fuzz_code_bits`: libzstd
// takes some frames that the format forbids, and those calls say so.
#include "reference.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ZSTD_STATIC_LINKING_ONLY
#define FSE_STATIC_LINKING_ONLY
#include "common/fse.h"
#include "common/huf.h"
#include "compress/zstd_compress_internal.h"
#include "compress/zstd_compress_sequences.h"
#include "zstd.h"
#include "zstd_errors.h"

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "reference.c:%d: %s\n", __LINE__, #x); abort(); } } while (0)

static uint64_t seen[SEEN_KINDS];

uint64_t fuzz_seen(int32_t kind)
{
    return seen[kind];
}

static uint64_t state;

static uint64_t draw(void)
{
    uint64_t z = (state += 0x9E3779B97F4A7C15u);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9u;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBu;
    return z ^ (z >> 31);
}

static uint32_t below(uint32_t n)
{
    return (uint32_t)(draw() % n);
}

// Small numbers more often than large ones, up to `most`.
static size_t skewed(size_t most)
{
    uint32_t bits = 0;
    while (((size_t)2 << bits) <= most) {
        bits++;
    }
    size_t n = draw() & (((size_t)2 << below(bits + 1)) - 1);
    return n > most ? most : n;
}

#define PLAIN_ROOM (1u << 20)
#define BLOCK_ROOM (1u << 17)
static uint8_t plain[PLAIN_ROOM];

static size_t make_plain(void)
{
    size_t size = below(12) == 0 ? skewed(PLAIN_ROOM - 1) : skewed(20000);
    uint32_t kind = below(6);
    uint32_t letters = 1 + below(kind == 0 ? 256 : 60);
    size_t at = 0;
    while (at < size) {
        if (kind >= 2 && at > 0 && below(kind) != 0) {
            size_t back = below(3) == 0 ? 1 + below(20) : 1 + skewed(at);
            size_t n = 3 + (below(8) == 0 ? below(600) : below(20));
            if (below(2000) == 0) {
                n = below(200000);
            }
            if (back > at) {
                back = at;
            }
            for (; n > 0 && at < size; n--, at++) {
                plain[at] = plain[at - back];
            }
        } else {
            size_t n = 1 + below(30);
            uint8_t from = kind == 1 ? (uint8_t)draw() : 40;
            for (; n > 0 && at < size; n--, at++) {
                plain[at] = (uint8_t)(from + below(letters));
            }
        }
    }
    return size;
}

static void set(ZSTD_CCtx *encoder, ZSTD_cParameter parameter, int value)
{
    CHECK(!ZSTD_isError(ZSTD_CCtx_setParameter(encoder, parameter, value)));
}

// A frame by libzstd's compressor.
static size_t compress(uint8_t *out, size_t room)
{
    static ZSTD_CCtx *encoder;
    if (encoder == NULL) {
        CHECK(encoder = ZSTD_createCCtx());
    }
    size_t size = make_plain();
    CHECK(!ZSTD_isError(ZSTD_CCtx_reset(encoder, ZSTD_reset_session_and_parameters)));
    set(encoder, ZSTD_c_compressionLevel, size > 100000 ? (int)below(8) - 2 : (int)below(22) - 2);
    set(encoder, ZSTD_c_checksumFlag, below(4) == 0);
    set(encoder, ZSTD_c_contentSizeFlag, (int)below(2));
    if (below(3) == 0) {
        set(encoder, ZSTD_c_windowLog, 10 + (int)below(11));
    }
    if (below(4) == 0) {
        set(encoder, ZSTD_c_minMatch, 3 + (int)below(5));
    }
    if (below(4) == 0) {
        set(encoder, ZSTD_c_literalCompressionMode, (int)below(3));
    }
    if (below(4) == 0) {
        set(encoder, ZSTD_c_targetCBlockSize, 1340 + (int)below(4000));
    }
    if (below(4) == 0) {
        set(encoder, ZSTD_c_splitAfterSequences, (int)below(3));
    }
    if (below(8) == 0) {
        set(encoder, ZSTD_c_enableLongDistanceMatching, 1);
    }
    if (below(2) == 0) {
        CHECK(!ZSTD_isError(ZSTD_CCtx_setPledgedSrcSize(encoder, size)));
    }
    ZSTD_outBuffer to = {out, room, 0};
    size_t at = 0;
    while (at < size && below(8) != 0) {
        size_t n = 1 + skewed(size - at);
        if (n > size - at) {
            n = size - at;
        }
        ZSTD_inBuffer from = {plain + at, n, 0};
        ZSTD_EndDirective how = below(3) == 0 ? ZSTD_e_flush : ZSTD_e_continue;
        size_t left;
        do {
            left = ZSTD_compressStream2(encoder, &to, &from, how);
            CHECK(!ZSTD_isError(left) && to.pos < room);
        } while (from.pos < n || (how == ZSTD_e_flush && left != 0));
        at += n;
    }
    ZSTD_inBuffer from = {plain + at, size - at, 0};
    size_t left;
    do {
        left = ZSTD_compressStream2(encoder, &to, &from, ZSTD_e_end);
        CHECK(!ZSTD_isError(left) && to.pos < room);
    } while (left != 0);
    return to.pos;
}

static void little(uint8_t *to, uint64_t value, uint32_t bytes)
{
    for (uint32_t i = 0; i < bytes; i++) {
        to[i] = (uint8_t)(value >> (8 * i));
    }
}

// One of the three codes of a block's sequences, or that of a Huffman tree's weights.
struct coder {
    FSE_CTable table[FSE_CTABLE_SIZE_U32(9, 52)];
    // The symbols it has.
    uint8_t has[64];
    int any;
};

static uint32_t work[8192];

// Parts for the symbols counted, `1 << log` in all: likely ones, or random.
static void draw_parts(int16_t *parts, const unsigned *counts, uint32_t *most, uint32_t log, uint32_t codes)
{
    uint32_t total = 0;
    int random = below(2);
    unsigned wanted[64] = {0};
    // How many more symbols there is a part for.
    uint32_t spare = 1u << log;
    for (uint32_t i = 0; i < codes; i++) {
        spare -= counts[i] != 0;
    }
    for (uint32_t i = 0; i < codes; i++) {
        int more = counts[i] == 0 && random && spare > 0 && below(4) == 0;
        spare -= more;
        wanted[i] = counts[i] != 0 || more;
        total += wanted[i];
    }
    while (total < 2) {
        uint32_t i = below(codes);
        total += !wanted[i];
        wanted[i] = 1;
    }
    memset(parts, 0, 64 * sizeof *parts);
    uint32_t left = 1u << log;
    for (uint32_t i = 0; i < codes; i++) {
        if (wanted[i]) {
            parts[i] = below(3) == 0 ? -1 : 1;
            left--;
            *most = i;
        }
    }
    while (left > 0) {
        uint32_t i = below(codes);
        if (!wanted[i]) {
            continue;
        }
        uint32_t n = 1 + (uint32_t)skewed(left - 1);
        if (parts[i] == -1) {
            parts[i] = 1;
            if (below(4) != 0) {
                parts[i] = -1;
                if (left > 0 && below(8) != 0) {
                    continue;
                }
                parts[i] = 1;
            }
        }
        parts[i] = (int16_t)(parts[i] + (int)n);
        left -= n;
    }
}

// Writes the code for `symbols` in a mode that fits, and gives the mode.
static uint32_t write_code(struct coder *coder, uint8_t **at, uint8_t *end, const uint8_t *symbols, size_t count,
                           const int16_t *given, uint32_t given_log, uint32_t given_most, uint32_t codes,
                           uint32_t longest)
{
    unsigned counts[64] = {0};
    int same = 1;
    int repeats = coder->any;
    int fits = 1;
    uint32_t kinds = 0;
    for (size_t i = 0; i < count; i++) {
        kinds += counts[symbols[i]]++ == 0;
        same &= symbols[i] == symbols[0];
        repeats &= coder->has[symbols[i]];
        fits &= symbols[i] <= given_most;
    }
    if (repeats && below(3) != 0) {
        return 3;
    }
    if (same && below(4) != 0) {
        CHECK(!ZSTD_isError(FSE_buildCTable_rle(coder->table, symbols[0])));
        *(*at)++ = symbols[0];
        memset(coder->has, 0, sizeof coder->has);
        coder->has[symbols[0]] = 1;
        coder->any = 1;
        return 1;
    }
    coder->any = 1;
    if (fits && below(2) == 0) {
        CHECK(!ZSTD_isError(FSE_buildCTable_wksp(coder->table, given, given_most, given_log, work, sizeof work)));
        for (uint32_t i = 0; i < 64; i++) {
            coder->has[i] = i <= given_most;
        }
        return 0;
    }
    int16_t parts[64];
    uint32_t most = 0;
    uint32_t log = longest - below(below(2) == 0 ? 2 : longest - 4);
    while (1u << log < kinds) {
        log++;
    }
    draw_parts(parts, counts, &most, log, codes);
    CHECK(!ZSTD_isError(FSE_buildCTable_wksp(coder->table, parts, most, log, work, sizeof work)));
    size_t size = FSE_writeNCount(*at, (size_t)(end - *at), parts, most, log);
    CHECK(!ZSTD_isError(size));
    *at += size;
    for (uint32_t i = 0; i < 64; i++) {
        coder->has[i] = i <= most && parts[i] != 0;
    }
    return 2;
}

struct composer {
    struct coder literal, length, offset;
    HUF_CElt tree[HUF_CTABLE_SIZE_ST(255)];
    int any_tree;
    uint32_t offsets[3];
    uint64_t window;
    // How many bytes the frame decodes to so far.
    uint64_t made;
    // Raw blocks fill a buffer to its end, and matches are long and reach as far as they may: see `compose`.
    int tight;
    // How many before the block.
    uint64_t block;
};

#define SEQUENCES_ROOM 40000
static SeqDef sequences[SEQUENCES_ROOM];
static uint8_t literal_codes[SEQUENCES_ROOM], length_codes[SEQUENCES_ROOM], offset_codes[SEQUENCES_ROOM];

// Writes the section of `count` literals, those in `plain`.
static uint8_t *write_literals(struct composer *c, uint8_t *at, uint8_t *end, size_t count)
{
    unsigned counts[256] = {0};
    unsigned most = 0;
    unsigned largest = 0;
    for (size_t i = 0; i < count; i++) {
        counts[plain[i]]++;
        largest = counts[plain[i]] > largest ? counts[plain[i]] : largest;
        most = plain[i] > most ? plain[i] : most;
    }
    uint32_t mode = below(5);
    if (mode >= 2 && count > 1 && largest < count) {
        uint8_t *head = at;
        uint32_t form = count < 1024 ? 1 + below(3) : count < 16384 ? 2 + below(2) : 3;
        if (count < 1024 && (count < 6 || below(2) == 0)) {
            form = 0;
        }
        at += form < 2 ? 3 : form + 2;
        uint8_t *data = at;
        int repeats = c->any_tree && HUF_validateCTable(c->tree, counts, most) && below(3) != 0;
        if (!repeats) {
            uint32_t bits = 11 - below(6);
            uint32_t need = 1;
            while ((1u << need) < most + 1) {
                need++;
            }
            bits = bits < need ? need : bits;
            size_t log = HUF_buildCTable_wksp(c->tree, counts, most, bits, work, sizeof work);
            CHECK(!ZSTD_isError(log));
            size_t size = HUF_writeCTable_wksp(at, (size_t)(end - at), c->tree, most, (unsigned)log, work, sizeof work);
            if (ZSTD_isError(size)) {
                c->any_tree = 0;
                at = head;
                goto plain_literals;
            }
            at += size;
        }
        size_t size = form == 0 ? HUF_compress1X_usingCTable(at, (size_t)(end - at), plain, count, c->tree, 0)
                                : HUF_compress4X_usingCTable(at, (size_t)(end - at), plain, count, c->tree, 0);
        if (ZSTD_isError(size) || size == 0) {
            c->any_tree = repeats && c->any_tree;
            at = head;
            goto plain_literals;
        }
        c->any_tree = 1;
        at += size;
        size = (size_t)(at - data);
        uint32_t width = form < 2 ? 10 : form * 4 + 6;
        if (size >> width != 0) {
            c->any_tree = 0;
            at = head;
            goto plain_literals;
        }
        little(head, (repeats ? 3 : 2) | form << 2 | (uint64_t)count << 4 | (uint64_t)size << (4 + width),
               form < 2 ? 3 : form + 2);
        return at;
    }
plain_literals:;
    if (count == 0 && below(4) == 0) {
        // One stream of no literals, after a code of two symbols with a bit each.
        static const uint8_t none[6] = {2, 3 << 6, 0, 128, 0x10, 1};
        memcpy(at, none, sizeof none);
        c->any_tree = 0;
        return at + sizeof none;
    }
    int same = largest == count && below(8) != 0;
    uint32_t form = count < 32 ? below(4) : count < 4096 ? 1 + 2 * below(2) : 3;
    if (form == 0 || form == 2) {
        *at++ = (uint8_t)(same | form << 2 | count << 3);
    } else {
        uint32_t bytes = form == 1 ? 2 : 3;
        little(at, (uint64_t)same | form << 2 | (uint64_t)count << 4, bytes);
        at += bytes;
    }
    if (same) {
        *at++ = plain[0];
    } else {
        memcpy(at, plain, count);
        at += count;
    }
    return at;
}

static uint32_t draw_length(struct composer *c, size_t most)
{
    if (c->tight && below(6) == 0) {
        size_t n = below(2) == 0 ? most - below(most < 100 ? (uint32_t)most + 1 : 100) : below((uint32_t)most + 1);
        return (uint32_t)n;
    }
    uint32_t n = below(8) == 0 ? (uint32_t)skewed(most) : below(24);
    return n > most ? (uint32_t)most : n;
}

// Draws an offset for a match at `here`, as the format writes it: 1 to 3 for one of the last three, or 3 more.
static uint32_t draw_offset(struct composer *c, uint64_t here, uint32_t literals, uint32_t length)
{
    uint64_t reach = here < c->window ? here : c->window;
    uint32_t value = 0;
    uint32_t offset = 0;
    for (uint32_t tries = 0; tries < 20; tries++) {
        uint32_t kind = below(16);
        if (kind < 6) {
            value = 1 + below(3);
            uint32_t which = value + (literals == 0);
            offset = which < 4 ? c->offsets[which - 1] : c->offsets[0] - 1;
        } else {
            uint64_t far = kind < 9    ? 1 + below(20)
                           : kind < 11 ? reach
                           : kind < 12 ? (reach > 40 ? reach - below(40) : reach)
                                       : 1 + skewed((size_t)reach);
            // A source that ends about where the bytes before the block do.
            uint64_t back = here - c->block + length;
            if (c->tight && kind > 10 && back <= reach) {
                far = back + below(60);
                far = far > reach ? reach : far;
            }
            offset = (uint32_t)far;
            value = offset + 3;
        }
        if (offset != 0 && offset <= reach) {
            break;
        }
        if (below(400) == 0) {
            // Past the window or the frame's start.
            offset = (uint32_t)reach + 1 + (uint32_t)skewed(3000);
            value = offset + 3;
            break;
        }
        offset = 0;
    }
    if (offset == 0) {
        offset = 1;
        value = 4;
    }
    seen[SEEN_AT_WINDOW] += offset == c->window;
    seen[SEEN_PAST_WINDOW] += offset > c->window && offset <= here;
    uint32_t which = value <= 3 ? value + (literals == 0) : 4;
    if (which >= 3) {
        c->offsets[2] = c->offsets[1];
    }
    if (which >= 2) {
        c->offsets[1] = c->offsets[0];
    }
    c->offsets[0] = offset;
    return value;
}

static uint8_t *write_compressed(struct composer *c, uint8_t *at, uint8_t *end, size_t most)
{
    size_t wanted = below(40) == 0 ? (below(3) == 0 ? 33000 : skewed(3000)) : skewed(120);
    size_t count = 0;
    size_t literals = 0;
    size_t size = 0;
    c->block = c->made;
    for (; count < wanted && size + 4 <= most; count++) {
        uint32_t plain_length = wanted > 4000 ? below(2) : draw_length(c, most - size - 3);
        uint32_t length = 3 + (wanted > 4000 ? 0 : draw_length(c, most - size - 3 - plain_length));
        size += plain_length;
        uint32_t offset = draw_offset(c, c->made + size, plain_length, length);
        size += length;
        literals += plain_length;
        sequences[count] = (SeqDef){offset, (U16)plain_length, (U16)(length - 3)};
        literal_codes[count] = plain_length > 0xFFFF ? 35 : (uint8_t)ZSTD_LLcode(plain_length);
        length_codes[count] = length - 3 > 0xFFFF ? 52 : (uint8_t)ZSTD_MLcode(length - 3);
        offset_codes[count] = (uint8_t)ZSTD_highbit32(offset);
    }
    size_t rest = below(2) == 0 ? 0 : skewed(most - size);
    literals += rest;
    size += rest;
    uint32_t letters = 1 + below(below(3) == 0 ? 256 : 40);
    uint8_t from = (uint8_t)draw();
    int uneven = below(2);
    for (size_t i = 0; i < literals; i++) {
        uint32_t letter = below(letters);
        plain[i] = (uint8_t)(from + (uneven ? letter * below(letters) / letters : letter));
    }
    at = write_literals(c, at, end, literals);
    if (count < 128 && below(20) != 0) {
        *at++ = (uint8_t)count;
    } else if (count < 0x7F00) {
        *at++ = (uint8_t)(128 + (count >> 8));
        *at++ = (uint8_t)count;
    } else {
        *at++ = 255;
        little(at, count - 0x7F00, 2);
        at += 2;
    }
    c->made += size;
    if (count == 0) {
        return at;
    }
    uint8_t *modes = at++;
    uint32_t first = write_code(&c->literal, &at, end, literal_codes, count, LL_defaultNorm, 6, 35, 36, 9);
    uint32_t second = write_code(&c->offset, &at, end, offset_codes, count, OF_defaultNorm, 5, 28, 32, 8);
    uint32_t third = write_code(&c->length, &at, end, length_codes, count, ML_defaultNorm, 6, 52, 53, 9);
    *modes = (uint8_t)(first << 6 | second << 4 | third << 2);
    size_t bits = ZSTD_encodeSequences(at, (size_t)(end - at), c->length.table, length_codes, c->offset.table,
                                       offset_codes, c->literal.table, literal_codes, sequences, count, 0, 0);
    CHECK(!ZSTD_isError(bits));
    return at + bits;
}

// A frame block by block.
static size_t compose(uint8_t *out, size_t room)
{
    static struct composer c;
    memset(&c, 0, sizeof c);
    c.offsets[0] = 1;
    c.offsets[1] = 4;
    c.offsets[2] = 8;
    int single = below(4) == 0;
    uint32_t log = below(10) == 0 ? 10 + below(18) : 10 + below(6);
    uint32_t part = below(3) == 0 ? below(8) : 0;
    // For `Reader`, whose buffer has 4 KiB at first and is started over once it is full and holds a window: with one of
    // 2.5 to 3.5 KiB, a match from the older bytes' end may be written over where it is read.
    c.tight = !single && below(4) == 0;
    if (c.tight) {
        int near = below(2);
        log = near ? 11 : 10 + below(4);
        part = near ? 2 + below(5) : below(8);
    }
    c.window = single ? 1u << 30 : ((uint64_t)1 << log) + ((uint64_t)1 << (log - 3)) * part;
    size_t most = c.window < BLOCK_ROOM ? (size_t)c.window : BLOCK_ROOM;
    if (single) {
        most = skewed(BLOCK_ROOM - 1) + 1;
    }
    // The header is written last, before these.
    uint8_t *begin = out + 32;
    uint8_t *at = begin;
    uint8_t *end = out + room;
    uint32_t blocks = below(12) == 0 ? below(100) : 1 + below(8);
    for (uint32_t b = 0; b < blocks && end - at > 1 << 20; b++) {
        uint8_t *head = at;
        uint32_t kind = below(8);
        kind = kind > 2 ? 2 : kind;
        at += 3;
        size_t size = 0;
        if (kind == 2) {
            struct composer saved = c;
            at = write_compressed(&c, at, end, most);
            size = (size_t)(at - head) - 3;
            seen[SEEN_BLOCKS]++;
            if (size > most) {
                // Longer than a block may be: another one instead.
                c = saved;
                at = head + 3;
                kind = 0;
            }
        }
        if (kind < 2) {
            size = skewed(most);
            if (c.tight && below(4) != 0) {
                size_t rest = 4096 - c.made % 4096;
                size = below(3) == 0 || rest > most ? most : rest;
            }
            c.made += size;
            seen[kind == 0 ? SEEN_RAW : SEEN_REPEATED]++;
            for (size_t i = 0; i < (kind == 0 ? size : 1); i++) {
                *at++ = (uint8_t)draw();
            }
        }
        little(head, (b + 1 == blocks) | kind << 1 | (uint64_t)size << 3, 3);
    }
    if (at == begin) {
        *at++ = 1;
        *at++ = 0;
        *at++ = 0;
    }

    uint8_t head[18];
    size_t n = 5;
    uint32_t sized = single || below(2) == 0;
    uint32_t form = 0;
    if (sized) {
        uint32_t smallest = c.made < 256 && single ? 0 : c.made < 256 ? 2 : c.made < 65536 + 256 ? 1 : 2;
        form = below(2) == 0 || smallest > 2 ? smallest : 2 + below(2);
    }
    uint32_t named = below(4);
    uint32_t number = below(60) == 0;
    little(head, ZSTD_MAGICNUMBER, 4);
    head[4] = (uint8_t)(form << 6 | (uint32_t)single << 5 | (below(8) == 0) << 4 | named);
    if (!single) {
        head[n++] = (uint8_t)((log - 10) << 3 | part);
    }
    uint32_t bytes = named == 3 ? 4 : named;
    little(head + n, number, bytes);
    n += bytes;
    if (sized) {
        bytes = 1u << form;
        little(head + n, form == 1 ? c.made - 256 : c.made, bytes);
        n += bytes;
    }
    memmove(out + n, begin, (size_t)(at - begin));
    memcpy(out, head, n);
    return n + (size_t)(at - begin);
}

static size_t damage(uint8_t *bytes, size_t size)
{
    uint32_t times = 1 + below(3);
    for (uint32_t t = 0; t < times && size > 1; t++) {
        // The front is where the heads are.
        size_t at = below(2) == 0 ? below((uint32_t)size) : skewed(size - 1);
        switch (below(6)) {
        case 0:
            bytes[at] ^= (uint8_t)(1u << below(8));
            break;
        case 1:
            bytes[at] = (uint8_t)draw();
            break;
        case 2:
            bytes[at] = below(2) == 0 ? 0 : 0xFF;
            break;
        case 3:
            size = at;
            break;
        case 4:
            memmove(bytes + at, bytes + at + 1, size - at - 1);
            size--;
            break;
        default: {
            size_t n = 1 + below(8);
            size_t from = below((uint32_t)size);
            for (size_t i = 0; i < n && at + i < size && from + i < size; i++) {
                bytes[at + i] = bytes[from + i];
            }
        }
        }
    }
    return size;
}

size_t fuzz_input(uint64_t seed, uint8_t *out, size_t room)
{
    state = seed;
    uint32_t frames = below(4) != 0 ? 1 : below(20) == 0 ? below(150) : below(5);
    size_t at = 0;
    for (uint32_t f = 0; f < frames && at < room / 4; f++) {
        if (below(12) == 0) {
            size_t n = skewed(300);
            little(out + at, ZSTD_MAGIC_SKIPPABLE_START + below(16), 4);
            little(out + at + 4, n, 4);
            for (size_t i = 0; i < n; i++) {
                out[at + 8 + i] = (uint8_t)draw();
            }
            at += 8 + n;
            seen[SEEN_SKIPPED]++;
            continue;
        }
        size_t size;
        if (below(3) == 0) {
            size = compress(out + at, room - at);
            seen[SEEN_COMPRESSED]++;
        } else {
            size = compose(out + at, room - at);
            seen[SEEN_COMPOSED]++;
        }
        if (below(3) == 0) {
            size = damage(out + at, size);
            seen[SEEN_DAMAGED]++;
        }
        at += size;
        seen[SEEN_JOINED] += f == 1;
    }
    if (below(20) == 0) {
        for (uint32_t n = 1 + below(12); n > 0 && at < room; n--) {
            out[at++] = below(2) == 0 ? 0 : (uint8_t)draw();
        }
    }
    if (below(20) == 0 && at > 0) {
        at = below((uint32_t)at);
    }
    return at;
}

// The farthest offset and the longest Huffman code since they were set to 0.
static size_t farthest;
static uint32_t longest_code;

void fuzz_offset(size_t offset)
{
    if (offset > farthest) {
        farthest = offset;
    }
}

void fuzz_code_bits(unsigned bits)
{
    if (bits > longest_code) {
        longest_code = bits;
    }
}

// What the last input held.
struct frame {
    uint64_t begin, end, window, claim;
    int named, claims;
};
static struct frame *frames;
static size_t frame_count, frame_room;
static int32_t outcome;
static uint64_t total;
// The outcome is damage found in a block that may decode to more than what came before it.
static int in_block;

static size_t end_as(int32_t what, uint64_t size, int block)
{
    outcome = what;
    total = size;
    in_block = block;
    if (frame_count > 0) {
        frames[frame_count - 1].end = size;
    }
    return size;
}

// Gives `size` bytes to libzstd, and takes all it makes of them; its last answer.
static size_t feed(ZSTD_DCtx *decoder, const uint8_t *bytes, size_t size, uint8_t *out, size_t room, size_t *made)
{
    ZSTD_inBuffer from = {bytes, size, 0};
    size_t answer;
    size_t before, read;
    do {
        ZSTD_outBuffer to = {out + *made, room - *made, 0};
        read = from.pos;
        answer = ZSTD_decompressStream(decoder, &to, &from);
        if (ZSTD_isError(answer)) {
            return answer;
        }
        CHECK(to.pos < to.size);
        before = *made;
        *made += to.pos;
    } while (answer != 0 && (from.pos < size || *made > before || from.pos > read));
    CHECK(from.pos == size);
    return answer;
}

size_t fuzz_reference(const uint8_t *input, size_t length, uint8_t *out, size_t room)
{
    static ZSTD_DCtx *decoder;
    if (decoder == NULL) {
        CHECK(decoder = ZSTD_createDCtx());
        CHECK(!ZSTD_isError(ZSTD_DCtx_setParameter(decoder, ZSTD_d_windowLogMax, 31)));
    }
    size_t at = 0;
    size_t made = 0;
    size_t whole = 0;
    frame_count = 0;
    while (at < length) {
        uint8_t head[18] = {0};
        size_t have = length - at < 18 ? length - at : 18;
        memcpy(head, input + at, have);
        uint64_t wider = 0;
        if (have >= 6 && ZSTD_isFrame(head, 4) && (head[4] & 0x20) == 0 && head[5] > 21 << 3) {
            // libzstd takes no window this wide; it makes no difference to it but for that.
            uint32_t log = 10 + (head[5] >> 3);
            wider = ((uint64_t)1 << log) + ((uint64_t)1 << (log - 3)) * (head[5] & 7);
            head[5] = 21 << 3;
        }
        ZSTD_FrameHeader h;
        size_t answer = ZSTD_getFrameHeader(&h, head, have);
        if (ZSTD_isError(answer)) {
            return end_as(REFERENCE_CORRUPT, made, 0);
        }
        if (answer != 0) {
            return end_as(REFERENCE_TRUNCATED, made, 0);
        }
        if (h.frameType == ZSTD_skippableFrame) {
            if (h.frameContentSize > length - at - 8) {
                return end_as(REFERENCE_TRUNCATED, made, 0);
            }
            at += 8 + (size_t)h.frameContentSize;
            whole++;
            continue;
        }
        if (frame_count == frame_room) {
            frame_room = frame_room * 2 + 16;
            CHECK(frames = realloc(frames, frame_room * sizeof *frames));
        }
        frames[frame_count++] = (struct frame){
            .begin = made,
            .end = made,
            .window = wider != 0 ? wider : h.windowSize,
            .claim = h.frameContentSize,
            .named = h.dictID != 0,
            .claims = h.frameContentSize != ZSTD_CONTENTSIZE_UNKNOWN,
        };
        struct frame *f = &frames[frame_count - 1];
        if (f->named) {
            return end_as(REFERENCE_UNSUPPORTED, made, 0);
        }
        // Over 2 GiB in one segment: libzstd refuses it for its window, and nothing here is that long.
        if (f->claims && f->claim > (1u << 30)) {
            head[4] = 0;
            head[5] = 21 << 3;
            CHECK(!ZSTD_isError(ZSTD_DCtx_reset(decoder, ZSTD_reset_session_only)));
            answer = feed(decoder, head, 6, out, room, &made);
        } else {
            CHECK(!ZSTD_isError(ZSTD_DCtx_reset(decoder, ZSTD_reset_session_only)));
            answer = feed(decoder, head, h.headerSize, out, room, &made);
        }
        CHECK(!ZSTD_isError(answer));
        at += h.headerSize;
        farthest = 0;
        longest_code = 0;
        for (int last = 0; !last;) {
            size_t before = made;
            if (length - at < 3) {
                return end_as(REFERENCE_TRUNCATED, made, 0);
            }
            uint32_t bits = input[at] | (uint32_t)input[at + 1] << 8 | (uint32_t)input[at + 2] << 16;
            last = bits & 1;
            uint32_t kind = (bits >> 1) & 3;
            uint64_t size = bits >> 3;
            uint64_t left = f->claims ? f->claim - (made - f->begin) : UINT64_MAX;
            // What libzstd finds later, or not at all: a compressed block of no bytes, which it reads as an empty one
            // when it streams and refuses when it doesn't; and a block that says it is longer, or shorter, than what
            // the frame has left.
            if (kind == 2 && size == 0) {
                return end_as(REFERENCE_CORRUPT, made, 0);
            }
            if (kind < 2 && (size > left || (last && f->claims && size != left)) && size <= h.blockSizeMax) {
                return end_as(REFERENCE_CORRUPT, made, 0);
            }
            if (kind == 1 && size > h.blockSizeMax) {
                return end_as(REFERENCE_CORRUPT, made, 0);
            }
            uint8_t start[3] = {input[at], input[at + 1], input[at + 2]};
            answer = feed(decoder, start, 3, out, room, &made);
            if (ZSTD_isError(answer)) {
                return end_as(REFERENCE_CORRUPT, made, 0);
            }
            at += 3;
            if (kind == 1) {
                // The byte that repeats is there even for none of it.
                size = 1;
            }
            size_t n = size < length - at ? (size_t)size : length - at;
            if (n > 0) {
                answer = feed(decoder, input + at, n, out, room, &made);
                if (ZSTD_isError(answer)) {
                    return end_as(REFERENCE_CORRUPT, before, 1);
                }
            }
            at += n;
            if (n < size) {
                return end_as(REFERENCE_TRUNCATED, made, 0);
            }
            if (farthest > f->window || longest_code > 11 || made - before > left ||
                (last && f->claims && made - before != left)) {
                return end_as(REFERENCE_CORRUPT, before, 1);
            }
        }
        if (h.checksumFlag) {
            size_t n = length - at < 4 ? length - at : 4;
            if (f->claims && f->claim > (1u << 30)) {
                abort();
            }
            answer = feed(decoder, input + at, n, out, room, &made);
            if (ZSTD_isError(answer)) {
                return end_as(REFERENCE_CORRUPT, made, 0);
            }
            if (n < 4) {
                return end_as(REFERENCE_TRUNCATED, made, 0);
            }
            at += 4;
        }
        CHECK(answer == 0);
        f->end = made;
        whole++;
    }
    return end_as(whole > 0 ? REFERENCE_OK : REFERENCE_TRUNCATED, made, 0);
}

int32_t fuzz_expect(uint64_t limit, uint64_t widest, uint64_t *due, int32_t *also)
{
    *also = outcome;
    for (size_t i = 0; i < frame_count; i++) {
        const struct frame *f = &frames[i];
        *due = f->begin;
        if (f->named || f->window > widest) {
            *also = REFERENCE_UNSUPPORTED;
            return REFERENCE_UNSUPPORTED;
        }
        if (f->claims && f->claim > limit - f->begin) {
            *also = REFERENCE_TOO_LARGE;
            return REFERENCE_TOO_LARGE;
        }
        if (f->end > limit) {
            *due = limit;
            *also = REFERENCE_TOO_LARGE;
            return REFERENCE_TOO_LARGE;
        }
    }
    *due = total;
    if (in_block && limit - total < ZSTD_BLOCKSIZE_MAX) {
        *also = REFERENCE_TOO_LARGE;
    }
    return outcome;
}

// Bytes copied from any distance up to a little more than `window`, some of them again and again, a few new ones
// between: many matches overlap, begin one after another and reach as far as they may.
static size_t weave(uint8_t *out, size_t size, size_t window)
{
    uint32_t longest = 4 + below(60);
    uint32_t letters = below(3) == 0 ? 1 + below(20) : 256;
    size_t last = 1;
    size_t at = 0;
    while (at < size) {
        for (uint32_t n = below(4); n > 0 && at < size; n--) {
            out[at++] = (uint8_t)below(letters);
        }
        if (at == 0) {
            continue;
        }
        size_t reach = at < window + 200 ? at : window + 200;
        size_t back = 1 + below((uint32_t)reach);
        uint32_t kind = below(6);
        if (kind == 0) {
            back = reach - below(reach < 300 ? (uint32_t)reach : 300);
        } else if (kind < 3) {
            back = last;
        } else if (kind == 3) {
            back = 1 + skewed(reach - 1);
        }
        last = back;
        for (uint32_t n = 3 + below(longest); n > 0 && at < size; n--, at++) {
            out[at] = out[at - back];
        }
    }
    return at;
}

size_t fuzz_plain(uint64_t seed, uint8_t *out, size_t room)
{
    state = seed;
    uint32_t kind = below(400);
    if (kind < 2) {
        // More than the window of either level, and than an encoder holds.
        size_t window = kind == 0 ? 512 << 10 : 2048 << 10;
        size_t size = window + below((uint32_t)window * 5 / 4);
        return weave(out, size < room ? size : room, window);
    }
    if (kind < 60) {
        return weave(out, skewed(400000), 300000);
    }
    uint32_t pieces = below(20) == 0 ? 1 + below(60) : 1;
    size_t at = 0;
    for (; pieces > 0; pieces--) {
        size_t size = make_plain();
        if (size > room - at) {
            size = room - at;
        }
        memcpy(out + at, plain, size);
        at += size;
        // Zeros, or the same again, from anywhere before.
        size_t more = below(4) == 0 ? skewed(300000) : 0;
        if (more > room - at) {
            more = room - at;
        }
        size_t back = below(2) == 0 ? skewed(at) : 0;
        for (; more > 0; more--, at++) {
            out[at] = back == 0 ? 0 : out[at - back];
        }
    }
    return at;
}
