// What a reader asked the tables: off, but for the lanes that check that no read goes unnoted.
#include "notes.h"
#include <stdio.h>
#include <stdlib.h>

static _Thread_local struct {
    bool on, closed, reading, lost;
    // Answers being worked out: what is read for one belongs to it.
    int32_t answers;
    uint64_t *asked;
    size_t count, room;
} notes;

static _Noreturn void stop(const char *what) {
    fprintf(stderr, "the compiler's tables: %s\n", what);
    abort();
}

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
    notes.answers = 0;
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
    if (notes.answers != 0) stop("a reader begins inside an answer");
    notes.reading = true;
    notes.lost = false;
    notes.count = 0;
}

void kova_notes_end(void) {
    if (!notes.on) return;
    if (!notes.reading) stop("a reader ends that never began");
    if (notes.answers != 0) stop("a reader ends inside an answer");
    notes.reading = false;
}

void kova_notes_answer(int32_t by) {
    if (notes.on) notes.answers += by;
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
    if (notes.answers > 0) return;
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
