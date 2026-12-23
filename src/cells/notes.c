// What a reader asked the tables: off, but for the lanes that check that no read goes unnoted.
#include "notes.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static _Thread_local struct {
    bool on, closed, reading, lost;
    uint64_t *asked;
    size_t count, room;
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

static _Atomic int wanted = -1;

bool kova_notes_wanted(void) {
    int w = wanted;
    if (w < 0) wanted = w = getenv("KOVA_INTERNAL_RECORD_READS") != NULL;
    return w;
}

void kova_notes_record(bool on) {
    if (on && wanted == 0) stop("recording begins after a table was made that notes nothing");
    if (on) wanted = 1;
    notes.on = on;
    notes.closed = notes.reading = notes.lost = false;
    notes.count = 0;
}

void kova_notes_close(bool closed) {
    if (closed && kova_notes_wanted()) kova_notes_record(true);
    notes.closed = closed;
}

void kova_notes_begin(void) {
    // A thread that read no declarations hasn't begun to record.
    if (!kova_notes_wanted()) return;
    notes.on = true;
    if (notes.reading) stop("a reader begins inside another");
    notes.reading = true;
    notes.lost = false;
    notes.count = 0;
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

void kova_notes_units(void) {
    failed = false;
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
        unit.open = false;
    }
    if (!notes.reading) stop("a reader ends that never began");
    notes.reading = false;
}

void kova_notes_answered(size_t from) {
    if (notes.on && notes.reading && from < notes.count) notes.count = from;
}

void kova_notes_lost(void) { notes.lost = true; }

void kova_notes_work(void) {
    if (notes.closed) stop("a row is worked on after the declarations are closed");
}

static void __attribute__((noinline)) note(uint32_t kind, uint64_t a, uint64_t b) {
    if (!notes.reading) {
        if (notes.closed) stop("a read with no reader");
        return;
    }
    if (notes.count + 3 > notes.room) {
        notes.room = notes.room ? notes.room * 2 : 1024;
        notes.asked = realloc(notes.asked, notes.room * sizeof *notes.asked);
        if (!notes.asked) stop("out of memory");
    }
    notes.asked[notes.count++] = kind;
    notes.asked[notes.count++] = a;
    notes.asked[notes.count++] = b;
}

void kova_notes_row(uint32_t kind, uint64_t a) {
    if (notes.on) note(kind, a, 0);
}

void kova_notes_name(uint32_t kind, uint64_t a, const uint8_t *name, size_t len) {
    if (!notes.on) return;
    uint64_t h = 0xcbf29ce484222325ull;
    for (size_t i = 0; i < len; i++) h = (h ^ name[i]) * 0x100000001b3ull;
    note(kind, a, h);
}

size_t kova_notes_count(void) { return notes.count; }
uint64_t kova_notes_at(size_t i) { return notes.asked[i]; }
bool kova_notes_storable(void) { return !notes.lost; }
