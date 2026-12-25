// Makes inputs for decoders of gzip, zlib's format and raw deflate, and says what madler/zlib
// makes of them.
//
// An input is one or more members of gzip, or one frame of the others. Its data comes from zlib's
// own compressor, at every level, strategy, window and flush, or from `write_blocks`, which writes
// blocks that no compressor makes: random codes, whole or not, of any lengths, single codes, unused
// codes.
// Then some are damaged. A damaged member would nearly always fail at its checksum, which would
// hide what the decoder did before it, so half of those that still end get the right one.
#include "reference.h"

#include <stdlib.h>
#include <string.h>
#include <zlib.h>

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
    size_t bits = 0;
    while (((size_t)2 << bits) <= most) {
        bits++;
    }
    size_t n = draw() & (((size_t)2 << below((uint32_t)bits + 1)) - 1);
    return n > most ? most : n;
}

#define PLAIN_ROOM (1u << 19)
#define DATA_ROOM (1u << 20)
static uint8_t plain[PLAIN_ROOM];
static uint8_t data[DATA_ROOM];
static uint8_t scratch[1u << 22];

static size_t make_plain(void)
{
    size_t size = below(20) == 0 ? skewed(PLAIN_ROOM - 1) : skewed(20000);
    uint32_t kind = below(6);
    uint32_t letters = 1 + below(kind == 0 ? 256 : 60);
    size_t at = 0;
    while (at < size) {
        if (kind >= 2 && at > 0 && below(kind) != 0) {
            size_t back = below(3) == 0 ? 1 + below(20) : 1 + skewed(at > 40000 ? 40000 : at);
            size_t n = 3 + (below(8) == 0 ? below(600) : below(20));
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

// Bytes copied from any distance up to a little more than the window, a few new ones between: many
// matches overlap, begin one after another and reach as far as they may.
static size_t weave(uint8_t *out, size_t room)
{
    size_t size = below(room < 400000 ? room : 400000);
    uint32_t longest = 4 + below(60);
    size_t at = 0;
    while (at < size) {
        for (uint32_t n = below(4); n > 0 && at < size; n--) {
            out[at++] = (uint8_t)below(256);
        }
        if (at == 0) {
            continue;
        }
        size_t reach = at < 33000 ? at : 33000;
        size_t back = below(3) == 0 ? reach - below(reach < 300 ? reach : 300) : 1 + below(reach);
        for (uint32_t n = 3 + below(longest); n > 0 && at < size; n--, at++) {
            out[at] = out[at - back];
        }
    }
    return at;
}

// Short words in no order, in which nearly every place has a match, and data with hardly any or with long
// ones, in turn: an encoder may search each kind in its own way, and has to change between them anywhere. A
// change is often just before the end, and that often where an encoder's buffer is full: `std`'s takes
// 98,040 bytes and then a window's size more each time, and looks for matches in 65,272 or 65,536 at once.
static size_t swing(uint8_t *out, size_t room)
{
    static const size_t full[] = {98040, 65272, 65536};
    uint8_t words[7 * 2000];
    uint32_t letters = 2 + below(40);
    for (size_t i = 0; i < sizeof words; i++) {
        words[i] = (uint8_t)(97 + below(letters));
    }
    uint32_t used = 20 + below(1980);
    uint32_t apart = below(4);
    size_t size = below(3) == 0 ? 40000 + below(260000) : full[below(3)] + 32768 * (size_t)below(5);
    size += below(2) == 0 ? 0 : below(600);
    if (size > room) {
        size = room;
    }
    size_t last = size - below(30000);
    size_t at = 0;
    for (uint32_t turn = below(2); at < size; turn++) {
        size_t end = at + 1000 + below(below(3) == 0 ? 8000 : 70000);
        if (at < last && end > last) {
            end = last;
        }
        if (end > size) {
            end = size;
        }
        int dense = turn % 2 != 0 && at != last;
        uint32_t thin = below(4);
        while (at < end) {
            const uint8_t *word = words + 7 * (size_t)below(used);
            size_t n = dense ? 3 + (size_t)(word - words) % 5 : 0;
            for (size_t i = 0; i < n && at < end; i++) {
                out[at++] = word[i];
            }
            for (uint32_t i = 0; i < (dense ? apart : 64) && at < end; i++) {
                size_t back = 1 + below(100);
                out[at] = dense || thin == 0 ? (uint8_t)below(256) : thin == 1 ? (uint8_t)below(16)
                    : thin == 2 || at < back ? 0 : out[at - back];
                at++;
            }
        }
    }
    return at;
}

// Plain data for an encoder: one piece of `make_plain`, or now and then many, more than an encoder's
// window and its blocks hold.
size_t fuzz_plain(uint64_t seed, uint8_t *out, size_t room)
{
    state = seed;
    if (below(16) == 0) {
        return weave(out, room);
    }
    if (below(16) == 0) {
        return swing(out, room);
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
        size_t more = below(4) == 0 ? skewed(100000) : 0;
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

// Raw deflate by zlib.
static size_t write_by_zlib(void)
{
    static const int strategies[] = {
        Z_DEFAULT_STRATEGY, Z_DEFAULT_STRATEGY, Z_FILTERED, Z_HUFFMAN_ONLY, Z_RLE, Z_FIXED,
    };
    static const int flushes[] = {Z_NO_FLUSH, Z_PARTIAL_FLUSH, Z_SYNC_FLUSH, Z_FULL_FLUSH, Z_BLOCK};
    size_t size = make_plain();
    z_stream z = {0};
    if (deflateInit2(&z, (int)below(10), Z_DEFLATED, -(9 + (int)below(7)), 1 + (int)below(9),
                     strategies[below(6)]) != Z_OK) {
        abort();
    }
    z.next_out = data;
    z.avail_out = DATA_ROOM;
    size_t at = 0;
    int whole = below(2);
    while (!whole && at < size && below(12) != 0) {
        size_t n = 1 + skewed(size - at);
        if (n > size - at) {
            n = size - at;
        }
        z.next_in = plain + at;
        z.avail_in = (uInt)n;
        deflate(&z, flushes[below(5)]);
        at += n;
        if (below(10) == 0) {
            deflateParams(&z, (int)below(10), strategies[below(6)]);
        }
        if (z.avail_in != 0) {
            abort();
        }
    }
    z.next_in = plain + at;
    z.avail_in = (uInt)(size - at);
    if (deflate(&z, Z_FINISH) != Z_STREAM_END) {
        abort();
    }
    deflateEnd(&z);
    return z.total_out;
}

static uint64_t bits;
static uint32_t held;
static size_t written;

static void put(uint32_t value, uint32_t n)
{
    bits |= (uint64_t)value << held;
    held += n;
    while (held >= 8) {
        if (written < DATA_ROOM) {
            data[written++] = (uint8_t)bits;
        }
        bits >>= 8;
        held -= 8;
    }
}

// Lengths of a code for `n` symbols, none over `longest` bits: whole, or now and then not.
static void draw_lengths(uint8_t *lengths, uint32_t n, uint32_t longest, uint32_t must)
{
    memset(lengths, 0, n);
    uint32_t used = 1 + (below(3) == 0 ? below(3) : below(n));
    if (used == 1) {
        lengths[must < n ? must : below(n)] = below(20) == 0 ? 2 : 1;
        return;
    }
    // Leaves of a tree split one by one; `sizes` holds their depths.
    uint8_t sizes[320] = {0};
    uint32_t count = 1;
    int deep = below(3) == 0;
    while (count < used) {
        uint32_t i = deep ? count - 1 : below(count);
        if (sizes[i] == longest) {
            uint32_t tries = 0;
            for (i = 0; i < count && (sizes[i] == longest || tries < 1); i++) {
                tries += sizes[i] < longest;
                if (sizes[i] < longest) {
                    break;
                }
            }
            if (i == count) {
                break;
            }
        }
        sizes[i]++;
        sizes[count++] = sizes[i];
    }
    // Damage: a code left out, or one too many.
    if (below(40) == 0) {
        sizes[below(count)] = (uint8_t)below(longest + 1);
    }
    uint32_t at = must < n ? must : below(n);
    for (uint32_t i = 0; i < count; i++) {
        lengths[at] = sizes[i];
        do {
            at = below(n);
        } while (i + 1 < count && lengths[at] != 0 && below(1000) != 0);
    }
}

static void codes_of(const uint8_t *lengths, uint32_t n, uint16_t *codes)
{
    uint32_t next = 0;
    for (uint32_t length = 1; length <= 15; length++) {
        next <<= 1;
        for (uint32_t i = 0; i < n; i++) {
            if (lengths[i] == length) {
                uint32_t reversed = 0;
                for (uint32_t b = 0; b < length; b++) {
                    reversed |= ((next >> b) & 1) << (length - 1 - b);
                }
                codes[i] = (uint16_t)reversed;
                next++;
            }
        }
    }
}

// How far back distance symbol `d` reaches with no extra bits.
static uint32_t reach_of(uint32_t d)
{
    return d < 4 ? d + 1 : ((2 + (d & 1)) << (d / 2 - 1)) + 1;
}

static const uint16_t length_base[31] = {3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23, 27, 31,
                                         35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258, 0,  0};
static const uint8_t length_extra[31] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,
                                         2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0, 0, 0};

static void write_symbols(const uint8_t *lit, const uint16_t *lit_codes, uint32_t lits,
                          const uint8_t *dist, const uint16_t *dist_codes, uint32_t dists,
                          size_t *output)
{
    static uint16_t usable[288];
    uint32_t count = 0;
    uint32_t matches = 0;
    for (uint32_t i = 0; i < lits; i++) {
        if (lit[i] != 0 && i != 256) {
            usable[count++] = (uint16_t)i;
            matches += i > 256;
        }
    }
    uint32_t steps = (uint32_t)skewed(below(10) == 0 ? 5000 : 400);
    if (count == 0) {
        steps = 0;
    }
    for (uint32_t s = 0; s < steps; s++) {
        uint32_t symbol = usable[below(count)];
        if (matches != 0 && below(3) == 0) {
            symbol = usable[count - 1 - below(matches)];
        }
        uint32_t d = below(dists);
        uint32_t past = 0;
        if (symbol > 256) {
            uint32_t tries = 0;
            uint32_t reach = 0;
            // A distance that reaches too far is wanted, but not in every block.
            do {
                d = below(dists);
                reach = reach_of(d);
                tries++;
            } while (tries < 60 && (dist[d] == 0 || reach > *output));
            if (tries == 60 && below(200) != 0) {
                continue;
            }
            uint32_t room = d < 4 ? 0 : (1u << (d > 29 ? 13 : d / 2 - 1)) - 1;
            past = below(4) == 0 ? below(room + 1) : 0;
            // The first byte there is or the window has, and now and then the one before it.
            size_t far = *output > 32768 ? 32768 : *output;
            far += far < 32768 && below(100) == 0;
            for (uint32_t i = 0; far > 0 && below(20) == 0 && i < dists && i < 30; i++) {
                uint32_t more = i < 4 ? 0 : (1u << (i / 2 - 1)) - 1;
                if (dist[i] != 0 && reach_of(i) <= far && far <= reach_of(i) + more) {
                    d = i;
                    past = (uint32_t)far - reach_of(i);
                }
            }
        }
        put(lit_codes[symbol], lit[symbol]);
        if (symbol < 256) {
            (*output)++;
            continue;
        }
        uint32_t extra = length_extra[symbol - 257];
        uint32_t longer = below(1u << extra);
        put(longer, extra);
        put(dist_codes[d], dist[d]);
        uint32_t more = d < 4 ? 0 : d / 2 - 1;
        put(past, more > 13 ? 13 : more);
        *output += length_base[symbol - 257] + longer;
    }
    if (lit[256] != 0) {
        put(lit_codes[256], lit[256]);
    }
}

// Raw deflate block by block, from random codes.
static size_t write_blocks(void)
{
    static const uint8_t order[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};
    uint8_t lit[320];
    uint8_t *dist = lit + 288;
    // Zero where no code is, as an input depends on its seed alone.
    uint16_t lit_codes[288] = {0};
    uint16_t dist_codes[32] = {0};
    size_t output = 0;
    bits = 0;
    held = 0;
    written = 0;
    uint32_t blocks = below(30) == 0 ? below(400) : 1 + below(6);
    for (uint32_t b = 0; b < blocks; b++) {
        uint32_t kind = below(200) == 0 ? 3 : below(4);
        put(b + 1 == blocks && below(50) != 0, 1);
        put(kind == 3 && below(200) != 0 ? 2 : kind, 2);
        if (kind == 0) {
            // Now and then enough that a stream's buffer moves.
            uint32_t n = below(60) == 0 ? 65535 - (uint32_t)skewed(40000) : (uint32_t)skewed(300);
            put(0, held == 0 ? 0 : 8 - held);
            put(n, 16);
            put((below(200) == 0 ? n : ~n) & 0xFFFF, 16);
            for (uint32_t i = 0; i < n; i++) {
                put((uint8_t)draw(), 8);
            }
            output += n;
        } else if (kind == 1) {
            for (uint32_t i = 0; i < 288; i++) {
                lit[i] = i < 144 ? 8 : i < 256 ? 9 : i < 280 ? 7 : 8;
            }
            memset(dist, 5, 32);
            codes_of(lit, 288, lit_codes);
            codes_of(dist, 32, dist_codes);
            uint32_t odd = below(100) == 0;
            write_symbols(lit, lit_codes, odd ? 288 : 286, dist, dist_codes, odd ? 32 : 30, &output);
        } else {
            uint32_t lits = 257 + below(below(20) == 0 ? 32 : 30);
            uint32_t dists = 1 + below(below(20) == 0 ? 32 : 30);
            uint8_t lengths[320];
            draw_lengths(lit, lits, 15, below(100) == 0 ? 400 : 256);
            if (below(8) == 0) {
                memset(dist, 0, dists);
            } else {
                draw_lengths(dist, dists, 15, 400);
            }
            memcpy(lengths, lit, lits);
            memcpy(lengths + lits, dist, dists);
            uint8_t first[19];
            uint16_t first_codes[19];
            draw_lengths(first, 19, 7, 400);
            // The code for the lengths has to hold every length used.
            uint8_t fives[19];
            for (uint32_t i = 0; i < 19; i++) {
                fives[i] = i < 13 ? 4 : 5;
            }
            int runs = below(3) != 0;
            for (uint32_t i = 0; i < lits + dists; i++) {
                if (first[lengths[i]] == 0) {
                    memcpy(first, fives, 19);
                    break;
                }
            }
            codes_of(first, 19, first_codes);
            put(lits - 257, 5);
            put(dists - 1, 5);
            uint32_t orders = 19;
            while (orders > 4 && first[order[orders - 1]] == 0) {
                orders--;
            }
            put(orders - 4, 4);
            for (uint32_t i = 0; i < orders; i++) {
                put(first[order[i]], 3);
            }
            for (uint32_t i = 0; i < lits + dists;) {
                uint32_t n = 1;
                while (i + n < lits + dists && lengths[i + n] == lengths[i]) {
                    n++;
                }
                if (runs && lengths[i] == 0 && n >= 11 && first[18] != 0) {
                    n = n > 138 ? 138 : n;
                    n = below(200) == 0 ? 138 : n;
                    put(first_codes[18], first[18]);
                    put(n - 11, 7);
                } else if (runs && lengths[i] == 0 && n >= 3 && first[17] != 0) {
                    n = n > 10 ? 10 : n;
                    put(first_codes[17], first[17]);
                    put(n - 3, 3);
                } else if (runs && i > 0 && lengths[i] == lengths[i - 1] && n >= 3 && first[16] != 0) {
                    n = n > 6 ? 6 : n;
                    put(first_codes[16], first[16]);
                    put(n - 3, 2);
                } else {
                    n = 1;
                    put(first_codes[lengths[i]], first[lengths[i]]);
                }
                i += n;
            }
            codes_of(lit, lits, lit_codes);
            codes_of(dist, dists, dist_codes);
            write_symbols(lit, lit_codes, lits, dist, dist_codes, dists, &output);
        }
        if (written > DATA_ROOM / 2) {
            break;
        }
    }
    put(0, held == 0 ? 0 : 8 - held);
    return written;
}

static size_t damage(uint8_t *bytes, size_t size)
{
    uint32_t times = 1 + below(3);
    for (uint32_t t = 0; t < times && size > 0; t++) {
        size_t at = below(3) == 0 ? skewed(size - 1) : below((uint32_t)size);
        switch (below(6)) {
        case 0:
        case 1:
            bytes[at] ^= (uint8_t)(1u << below(8));
            break;
        case 2:
            bytes[at] = (uint8_t)draw();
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

static void little(uint8_t *to, uint32_t value)
{
    for (int i = 0; i < 4; i++) {
        to[i] = (uint8_t)(value >> (8 * i));
    }
}

// Decodes raw deflate; the bytes read, or 0 if it doesn't end.
static size_t raw_end(const uint8_t *bytes, size_t size, uint32_t *sum, uint32_t *adler,
                      uint32_t *length, uint64_t *seen)
{
    z_stream z = {0};
    inflateInit2(&z, -15);
    z.next_in = (uint8_t *)bytes;
    z.avail_in = (uInt)size;
    *sum = 0;
    *adler = 1;
    *length = 0;
    int result;
    do {
        z.next_out = scratch;
        z.avail_out = sizeof scratch;
        result = inflate(&z, Z_BLOCK);
        uint32_t n = (uint32_t)(sizeof scratch - z.avail_out);
        *sum = (uint32_t)crc32(*sum, scratch, n);
        *adler = (uint32_t)adler32(*adler, scratch, n);
        *length += n;
        // Between blocks, and past the header of the next: which kind it is.
        if (result == Z_OK && (z.data_type & 128) != 0 && z.avail_in > 0 && (z.data_type & 64) == 0) {
            uint32_t unused = z.data_type & 7;
            uint32_t next = z.next_in[0];
            uint32_t header = unused == 0 ? next : (uint32_t)(z.next_in[-1] >> (8 - unused)) | (next << unused);
            uint32_t kind = (header >> 1) & 3;
            if (kind < 3) {
                seen[SEEN_STORED + kind]++;
            }
        }
    } while (result == Z_OK && *length < (1u << 24));
    size_t read = z.total_in;
    inflateEnd(&z);
    return result == Z_STREAM_END ? read : 0;
}

// zlib's header: most often a right one, of any window.
static void write_zlib_head(uint8_t *out)
{
    uint32_t first = (below(100) == 0 ? below(16) : below(8)) << 4 | 8;
    if (below(200) == 0) {
        first = below(256);
    }
    uint32_t second = below(4) << 6 | (uint32_t)(below(50) == 0) << 5;
    second += 31 - (first * 256 + second) % 31;
    if (below(100) == 0) {
        second = below(256);
    }
    out[0] = (uint8_t)first;
    out[1] = (uint8_t)second;
}

static size_t member(int32_t frame, uint8_t *out, size_t room, uint64_t *seen)
{
    size_t size;
    if (below(3) == 0) {
        size = write_by_zlib();
        seen[SEEN_ZLIB]++;
    } else {
        size = write_blocks();
        seen[SEEN_WRITTEN]++;
    }
    int damaged = below(3) == 0;
    if (damaged) {
        size = damage(data, size);
        seen[SEEN_DAMAGED]++;
    }
    uint32_t sum;
    uint32_t adler;
    uint32_t length;
    size_t end = raw_end(data, size, &sum, &adler, &length, seen);
    if (end != 0 && below(8) != 0) {
        size = end;
        seen[SEEN_MENDED] += damaged;
    }
    if (size + 2000 > room) {
        return 0;
    }

    size_t at = 0;
    if (frame != FRAME_GZIP) {
        if (frame == FRAME_ZLIB) {
            write_zlib_head(out);
            at = 2;
        }
        memcpy(out + at, data, size);
        at += size;
        for (int i = 3; frame == FRAME_ZLIB && i >= 0; i--) {
            out[at++] = (uint8_t)(adler >> (8 * i));
        }
        return below(12) == 0 ? damage(out, at) : at;
    }
    uint32_t flags = below(3) == 0 ? below(32) : 0;
    if (below(500) == 0) {
        flags |= 32u << below(3);
    }
    static const uint8_t head[4] = {0x1F, 0x8B, 8, 0};
    memcpy(out, head, 4);
    out[3] = (uint8_t)flags;
    for (at = 4; at < 10; at++) {
        out[at] = (uint8_t)draw();
    }
    if (flags & 4) {
        uint32_t n = (uint32_t)skewed(300);
        out[at++] = (uint8_t)n;
        out[at++] = (uint8_t)(n >> 8);
        while (n-- > 0) {
            out[at++] = (uint8_t)draw();
        }
    }
    for (uint32_t text = 8; text <= 16; text *= 2) {
        if (flags & text) {
            for (uint32_t n = (uint32_t)skewed(200); n > 0; n--) {
                out[at++] = (uint8_t)(1 + below(255));
            }
            out[at++] = 0;
        }
    }
    if (flags & 2) {
        uint32_t head_sum = (uint32_t)crc32(0, out, (uInt)at);
        out[at++] = (uint8_t)head_sum;
        out[at++] = (uint8_t)(head_sum >> 8);
    }
    memcpy(out + at, data, size);
    at += size;
    little(out + at, sum);
    little(out + at + 4, length);
    at += 8;
    // Any part of it, the frame's own bytes included.
    if (below(12) == 0) {
        at = damage(out, at);
    }
    return at;
}

size_t fuzz_input(uint64_t seed, int32_t frame, uint8_t *out, size_t room, uint64_t *seen)
{
    state = seed;
    uint32_t members = below(4) != 0 ? 1 : below(20) == 0 ? below(150) : below(5);
    if (frame != FRAME_GZIP) {
        members = 1 + (below(40) == 0);
    }
    size_t at = 0;
    for (uint32_t m = 0; m < members && at < room / 2; m++) {
        at += member(frame, out + at, room - at, seen);
        seen[SEEN_JOINED] += m == 1;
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

int32_t fuzz_reference(int32_t frame, const uint8_t *input, size_t length, uint8_t *out, size_t room,
                       size_t *size)
{
    z_stream z = {0};
    // One format alone, with its whole window.
    if (inflateInit2(&z, frame == FRAME_GZIP ? 15 + 16 : frame == FRAME_ZLIB ? 15 : -15) != Z_OK) {
        abort();
    }
    *size = 0;
    z.next_in = (uint8_t *)input;
    z.avail_in = (uInt)length;
    int32_t outcome;
    for (;;) {
        z.next_out = out + *size;
        z.avail_out = (uInt)(room - *size);
        int result = inflate(&z, Z_NO_FLUSH);
        *size = room - z.avail_out;
        if (z.avail_out == 0) {
            abort();
        }
        if (result == Z_STREAM_END) {
            if (z.avail_in == 0) {
                outcome = REFERENCE_OK;
                break;
            }
            if (frame != FRAME_GZIP) {
                outcome = REFERENCE_CORRUPT;
                break;
            }
            inflateReset(&z);
        } else if (result == Z_NEED_DICT) {
            outcome = REFERENCE_UNSUPPORTED;
            break;
        } else if (result == Z_BUF_ERROR || (result == Z_OK && z.avail_in == 0)) {
            outcome = REFERENCE_TRUNCATED;
            break;
        } else if (result != Z_OK) {
            outcome = REFERENCE_CORRUPT;
            break;
        }
    }
    inflateEnd(&z);
    return outcome;
}
