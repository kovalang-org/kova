// What a reader asked the tables: off, but for the lanes that check that no read goes unnoted.
//
// Each row keeps the last reader that asked about it, so asking again costs a compare. Rows whose numbers end alike
// share a place, and of the questions by name only recent ones are known: what was forgotten is noted again, which costs
// but loses nothing.
#include "notes.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { QUESTIONS = 128, RECENT = 1024, ROWS = 4096 };
// `a` is the row or number asked about, `b` 0; `a` is the owner of a name and `b` its hash, never 0;
// or they are the words of a key.
typedef struct { uint64_t kind, a, b; } Question;

// The compiler is an executable, never a library loaded later. Without saying so, reaching this is a call to the C
// compiler, and each function here saves registers around it.
#ifdef __linux__
#define OWN_THREAD __attribute__((tls_model("initial-exec")))
#else
#define OWN_THREAD
#endif

static _Thread_local OWN_THREAD struct {
    // Who reads now, a number above all rows' numbers that no other reader has, or 0 while nothing is to be noted.
    uint64_t now;
    uint32_t readers;
    bool on, closed, reading, lost;
    // What the last reader asked, in order.
    Question *asked;
    size_t count, room;
    // By hash, where in `asked` the last question of that hash is, if it is there still.
    uint32_t recent[RECENT];
    // By question, the rows asked last, each with its reader. Null without memory for it: then nothing is noted.
    uint64_t (*rows)[ROWS];
} notes;

static _Noreturn void stop(const char *what) {
    fprintf(stderr, "the compiler's tables: %s\n", what);
    abort();
}

// What became of each unit of code of the image being made: a list for each kind, by number.
enum { PLANNED = 1, MADE = 2, UNKNOWN = 4, KINDS = 16 };
static _Thread_local struct {
    uint8_t *spans;
    size_t count;
} units[KINDS];
static _Thread_local struct {
    uint32_t kind, number;
    bool open, making;
} unit;
// Code of the image couldn't be made: a unit with other code that was isn't whole.
static _Thread_local bool failed;

// What the readers of an image's units asked, for `kova_notes_kept`.
static _Thread_local struct {
    uint64_t *words;
    size_t count, room;
    bool written;
} kept;

static bool asked_for(_Atomic int *known, const char *name) {
    int w = *known;
    if (w < 0) *known = w = getenv(name) != NULL;
    return w;
}

static _Atomic int wanted = -1, keeping = -1, units_backwards = -1, plan_backwards = -1;

bool kova_notes_keeping(void) { return asked_for(&keeping, "KOVA_INTERNAL_UNIT_READS"); }
bool kova_notes_units_backwards(void) { return asked_for(&units_backwards, "KOVA_INTERNAL_UNITS_BACKWARDS"); }
bool kova_notes_plan_backwards(void) { return asked_for(&plan_backwards, "KOVA_INTERNAL_PLAN_BACKWARDS"); }
bool kova_notes_wanted(void) {
    return asked_for(&wanted, "KOVA_INTERNAL_RECORD_READS") || kova_notes_keeping();
}

// After each change to what `now` rests on.
static void settle(void) {
    notes.now = notes.on && notes.reading && notes.rows ? (uint64_t)notes.readers << 32 : 0;
}

void kova_notes_record(bool on) {
    if (on && !kova_notes_keeping() && wanted == 0) stop("recording begins after a table was made that notes nothing");
    if (on) wanted = 1;
    notes.on = on;
    notes.closed = notes.reading = notes.lost = false;
    notes.count = 0;
    settle();
}

void kova_notes_close(bool closed) {
    if (closed && kova_notes_wanted()) kova_notes_record(true);
    notes.closed = closed;
    settle();
}

void kova_notes_begin(void) {
    // A thread that read no declarations hasn't begun to record.
    if (!kova_notes_wanted()) return;
    notes.on = true;
    if (!notes.rows) notes.rows = calloc(QUESTIONS, sizeof *notes.rows);
    if (notes.reading) stop("a reader begins inside another");
    if (++notes.readers == 0) stop("too many readers");
    notes.reading = true;
    notes.lost = !notes.rows;
    notes.count = 0;
    settle();
}

static uint8_t *spans_of(uint32_t kind, uint32_t number) {
    if (kind >= KINDS) stop("a unit of a kind there isn't");
    if (number >= units[kind].count) {
        size_t count = (size_t)number * 2 + 64;
        uint8_t *spans = realloc(units[kind].spans, count);
        if (!spans) stop("out of memory");
        memset(spans + units[kind].count, 0, count - units[kind].count);
        units[kind].spans = spans;
        units[kind].count = count;
    }
    return &units[kind].spans[number];
}

static void keep(uint64_t word) {
    if (kept.count == kept.room) {
        kept.room = kept.room ? kept.room * 2 : 4096;
        kept.words = realloc(kept.words, kept.room * sizeof *kept.words);
        if (!kept.words) stop("out of memory");
    }
    kept.words[kept.count++] = word;
}

void kova_notes_product(uint32_t index) {
    // The roots of a program that runs in its compiler replace start-up at the very end.
    if (kept.written) return;
    if (!unit.open) stop("code is made for no unit");
    keep(UINT64_MAX);
    keep(index);
}

size_t kova_notes_kept_count(void) { return kept.count; }
uint64_t kova_notes_kept(size_t i) { return kept.words[i]; }

void kova_notes_write(const uint8_t *text, size_t len) {
    const char *path = getenv("KOVA_INTERNAL_UNIT_READS");
    FILE *file = path ? fopen(path, "ab") : NULL;
    if (!file || fwrite(text, 1, len, file) != len || fclose(file) != 0)
        stop("the reads of the units can't be written");
    kept.written = true;
}

void kova_notes_units(void) {
    failed = false;
    kept.count = 0;
    kept.written = false;
    for (int k = 0; k < KINDS; k++) {
        free(units[k].spans);
        units[k].spans = NULL;
        units[k].count = 0;
    }
}

// A unit planned in one span and made in another is one unit: what either read counts for both.
void kova_notes_unit(uint32_t kind, uint32_t number, bool planned, bool making) {
    if (!notes.on) return;
    if (!notes.reading) stop("a unit is read for with no reader");
    if (making && planned && !(*spans_of(kind, number) & PLANNED))
        stop("code is made for a unit whose planning no reader saw");
    unit.kind = kind;
    unit.number = number;
    unit.making = making;
    unit.open = true;
}

void kova_notes_unit_failed(void) { failed = true; }

bool kova_notes_unit_known(uint32_t kind, uint32_t number) {
    return !failed && (*spans_of(kind, number) & (MADE | UNKNOWN)) == MADE;
}

void kova_notes_end(void) {
    if (!notes.on) return;
    if (unit.open) {
        *spans_of(unit.kind, unit.number) |=
            (unit.making ? MADE : PLANNED) | (notes.lost ? UNKNOWN : 0);
        if (kova_notes_keeping()) {
            keep(unit.kind);
            keep(unit.number);
            keep(notes.lost);
            size_t count = kova_notes_count();
            keep(count / 3);
            for (size_t i = 0; i < count; i++) keep(kova_notes_at(i));
        }
        unit.open = false;
    }
    if (!notes.reading) stop("a reader ends that never began");
    notes.reading = false;
    settle();
}

void kova_notes_answered(size_t from) {
    if (!notes.on || !notes.reading) return;
    while (notes.count > from / 3) {
        Question q = notes.asked[--notes.count];
        // The reader may ask it again for itself. `recent` sees by itself that a question is gone.
        if (q.b != 0 || q.a > UINT32_MAX) continue;
        uint64_t *last = &notes.rows[q.kind][q.a % ROWS];
        if (*last == (notes.now | q.a)) *last = 0;
    }
}

// Between two readers nothing is lost: the notes of the last one are still to be taken.
void kova_notes_lost(void) {
    if (notes.reading) notes.lost = true;
}

void kova_notes_work(void) {
    if (notes.closed) stop("a row is worked on after the declarations are closed");
}

// A read while nothing is to be noted, or none is recorded at all.
static void __attribute__((noinline)) unread(void) {
    if (notes.on && notes.closed && !notes.reading) stop("a read with no reader");
}

static bool __attribute__((noinline)) grown(void) {
    size_t to = notes.room ? notes.room * 2 : 1024;
    Question *made = to <= UINT32_MAX ? realloc(notes.asked, to * sizeof *made) : NULL;
    if (!made) return false;
    notes.asked = made;
    notes.room = to;
    return true;
}

// Without room for it, what the reader asked isn't known, and the build goes on.
static inline void append(uint64_t kind, uint64_t a, uint64_t b) {
    if (notes.count == notes.room && !grown()) return kova_notes_lost();
    notes.asked[notes.count++] = (Question){kind, a, b};
}

static void __attribute__((noinline)) note(uint64_t kind, uint64_t a, uint64_t b) {
    uint32_t *last = &notes.recent[(a * 0x9e3779b97f4a7c15ull ^ b) >> 54 ^ kind];
    if (*last < notes.count) {
        Question *q = &notes.asked[*last];
        if (q->b == b && q->a == a && q->kind == kind) return;
    }
    *last = notes.count;
    append(kind, a, b);
}

// Apart, so that a row asked again saves no registers for it.
static void __attribute__((noinline)) noted(uint32_t kind, uint64_t a) { append(kind, a, 0); }

void kova_notes_row(uint32_t kind, uint64_t a) {
    if (notes.now == 0) return unread();
    if (kind >= QUESTIONS) stop("more kinds of questions than there is room for");
    if (a > UINT32_MAX) return note(kind, a, 0);
    uint64_t *last = &notes.rows[kind][a % ROWS];
    if (*last == (notes.now | a)) return;
    *last = notes.now | a;
    noted(kind, a);
}

static uint64_t mixed(uint64_t x, uint64_t y) {
    unsigned __int128 p = (unsigned __int128)(x ^ 0xa0761d6478bd642full) * (y ^ 0xe7037ed1a0b428dbull);
    return (uint64_t)p ^ (uint64_t)(p >> 64);
}

static uint64_t word(const uint8_t *p) {
    uint64_t w;
    memcpy(&w, p, 8);
    return w;
}

static uint32_t half(const uint8_t *p) {
    uint32_t w;
    memcpy(&w, p, 4);
    return w;
}

uint64_t kova_notes_hash(const uint8_t *name, size_t len) {
    uint64_t h = len;
    size_t left = len;
    for (; left > 8; left -= 8, name += 8) h = mixed(h, word(name));
    uint64_t last = 0;
    if (left >= 4) last = (uint64_t)half(name) << 32 | half(name + left - 4);
    else if (left > 0) last = (uint64_t)name[0] << 16 | (uint64_t)name[left / 2] << 8 | name[left - 1];
    // Never 0, which a number has.
    return mixed(h, last) | 1;
}

void kova_notes_name(uint32_t kind, uint64_t a, const uint8_t *name, size_t len) {
    if (notes.now == 0) return unread();
    note(kind, a, kova_notes_hash(name, len));
}

size_t kova_notes_count(void) { return notes.count * 3; }

uint64_t kova_notes_at(size_t i) {
    Question *q = &notes.asked[i / 3];
    return i % 3 == 0 ? q->kind : i % 3 == 1 ? q->a : q->b;
}

void kova_notes_pair(uint32_t kind, uint64_t a, uint64_t b) {
    if (notes.now == 0) return unread();
    note(kind, a, b);
}

bool kova_notes_storable(void) { return !notes.lost; }
