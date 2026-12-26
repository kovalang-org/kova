// What each reader asked the tables, for a check that keeps it for a later one, and for the lanes that check that no
// read goes unnoted.
//
// A question has a number, given when it is first asked, and a reader's notes are four bytes for each question it
// asks, in one list for all readers. By row, or by hash, a slot has the question's number and the last reader that
// asked it, so asking again costs a compare.
#include "notes.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Rows from `ROWS` on have their slots by hash, as names do.
enum { QUESTIONS = 128, ROWS = 1 << 20 };
#define NOBODY UINT32_MAX
// `a` is the row or number asked about, `b` 0; `a` is the owner of a name and `b` its hash, never 0;
// or they are the words of a key.
typedef struct { uint64_t a, b; uint32_t kind; } Question;
// `number` is one more than the question's, or 0.
typedef struct { uint32_t last, number; } Slot;
typedef struct { Slot *slots; uint32_t room; } Rows;

// The compiler is an executable, never a library loaded later. Without saying so, reaching this is a call to the C
// compiler, and each function here saves registers around it.
#ifdef __linux__
#define OWN_THREAD __attribute__((tls_model("initial-exec")))
#else
#define OWN_THREAD
#endif

static _Thread_local OWN_THREAD struct {
    // Who reads now, a number no other reader has, or `NOBODY` while nothing is to be noted.
    uint32_t now, readers;
    // The number of the reader at work, while there is one.
    uint32_t mine;
    // `declaring`: the declarations are being read, each by a reader of its own.
    bool on, closed, declaring, reading, lost;
    // It has a message, maybe one that is dropped again, or a type of its own is: then that alone may be why it is lost.
    bool excused;
    // The questions by number, and the readers' notes: what the last one asked is from `first` on.
    Question *questions;
    uint32_t known, questions_room;
    uint32_t *asked;
    size_t first, count, asked_room;
    Slot *hashed;
    uint32_t hashed_used, hashed_room;
    Rows rows[QUESTIONS];
} notes = {.now = NOBODY};

static _Noreturn void stop(const char *what) {
    fprintf(stderr, "the compiler's tables: %s\n", what);
    abort();
}

// Who reads for a declaration, or a part of one. It may do so in several turns, and inside another reader, whose
// notes go on where they were. Its own go to `owned` when a turn ends.
typedef struct { uint64_t at; uint32_t part, mine; size_t from; bool outer, lost, said; } Turn;
static _Thread_local struct {
    Turn *turns;
    uint32_t depth, room;
} inside;
// One turn that ended: `count` of `asked`, from where the turn before ends.
typedef struct { uint64_t at; uint32_t part, count; bool lost, said; } Ended;
static _Thread_local struct {
    uint32_t *asked;
    Ended *ended;
    uint32_t count, room, turns, turns_room;
} owned;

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

// What the readers of an image's units asked, for `kovac_notes_kept`.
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

static _Atomic int wanted = -1, keeping = -1, units_backwards = -1, plan_backwards = -1,
                    types_checked = -1, declares = -1;

bool kovac_notes_keeping(void) { return asked_for(&keeping, "KOVA_INTERNAL_UNIT_READS"); }
bool kovac_notes_types_checked(void) { return asked_for(&types_checked, "KOVA_INTERNAL_RECORD_TYPES"); }
bool kovac_notes_types(void) { return kovac_notes_types_checked() || kovac_notes_keeping(); }
bool kovac_notes_units_backwards(void) { return asked_for(&units_backwards, "KOVA_INTERNAL_UNITS_BACKWARDS"); }
bool kovac_notes_plan_backwards(void) { return asked_for(&plan_backwards, "KOVA_INTERNAL_PLAN_BACKWARDS"); }
bool kovac_notes_wanted(void) {
    return asked_for(&wanted, "KOVA_INTERNAL_RECORD_READS") || kovac_notes_keeping();
}

// A slice of a program is checked: its notes say whether what it says is the program's. A read without a reader
// doesn't stop it, but then nothing is known of who asked.
static _Thread_local struct {
    bool on, unread;
    // One may begin before the one before it has ended.
    int depth;
    int wanted, declares;
    uint8_t *sought;
    size_t sought_len;
    // The names in the questions, one after another, and by a question's number where its name is. Without one
    // both are 0: a name is never empty.
    uint8_t *names;
    size_t names_len, names_room;
    struct { size_t from, end; } *name_at;
    size_t name_at_room;
} slicing;

// After each change to what `now` rests on.
static void settle(void) { notes.now = notes.on && notes.reading ? notes.mine : NOBODY; }

void kovac_notes_record(bool on) {
    if (on && !kovac_notes_keeping() && wanted == 0) stop("recording begins after a table was made that notes nothing");
    if (on) wanted = 1;
    if (inside.depth) stop("recording begins while a declaration is read");
    notes.on = on;
    notes.closed = notes.declaring = notes.reading = notes.lost = false;
    notes.count = notes.first;
    settle();
}

void kovac_notes_close(bool closed) {
    if (closed && kovac_notes_wanted()) kovac_notes_record(true);
    notes.closed = closed;
    settle();
}

void kovac_notes_slice(bool on) {
    slicing.depth += on ? 1 : -1;
    if (!on && slicing.depth) return;
    if (on && slicing.on) {
        kovac_notes_forget();
    } else if (on) {
        kovac_notes_wanted();
        slicing.wanted = wanted;
        slicing.declares = asked_for(&declares, "KOVA_INTERNAL_RECORD_READS");
        wanted = declares = 1;
        kovac_notes_forget();
    } else {
        wanted = slicing.wanted;
        declares = slicing.declares;
        if (!wanted) notes.on = notes.closed = notes.declaring = notes.reading = false;
        settle();
    }
    slicing.on = on;
    slicing.unread = false;
    free(slicing.sought);
    slicing.sought = NULL;
    slicing.sought_len = 0;
}

void kovac_notes_seek_none(void) {
    if (!slicing.on) kovac_notes_lost();
}

void kovac_notes_seek(const uint8_t *name, size_t len) {
    if (!slicing.on) return kovac_notes_lost();
    uint8_t *all = realloc(slicing.sought, slicing.sought_len + len + 1);
    if (!all) stop("out of memory");
    if (len) memcpy(all + slicing.sought_len, name, len);
    all[slicing.sought_len + len] = '\n';
    slicing.sought = all;
    slicing.sought_len += len + 1;
}

static void keep_name(uint32_t number, const uint8_t *name, size_t len) {
    if (slicing.names_len + len > slicing.names_room) {
        size_t to = (slicing.names_len + len) * 2;
        uint8_t *made = realloc(slicing.names, to);
        if (!made) stop("out of memory");
        slicing.names = made;
        slicing.names_room = to;
    }
    if (number >= slicing.name_at_room) {
        size_t to = (size_t)number * 2 + 1024;
        void *made = realloc(slicing.name_at, to * sizeof *slicing.name_at);
        if (!made) stop("out of memory");
        slicing.name_at = made;
        memset(slicing.name_at + slicing.name_at_room, 0, (to - slicing.name_at_room) * sizeof *slicing.name_at);
        slicing.name_at_room = to;
    }
    if (len) memcpy(slicing.names + slicing.names_len, name, len);
    slicing.name_at[number].from = slicing.names_len;
    slicing.name_at[number].end = slicing.names_len += len;
}

// How long the name in a question of a slice is, 0 if it isn't known. Copied if there is room.
size_t kovac_notes_text(uint32_t number, size_t room, uint8_t *out) {
    if (number >= slicing.name_at_room) return 0;
    size_t from = slicing.name_at[number].from, len = slicing.name_at[number].end - from;
    if (len && len <= room) memcpy(out, slicing.names + from, len);
    return len;
}

size_t kovac_notes_sought(size_t room, uint8_t *out) {
    if (slicing.sought_len && slicing.sought_len <= room) memcpy(out, slicing.sought, slicing.sought_len);
    return slicing.sought_len;
}

bool kovac_notes_unread(void) { return slicing.unread; }

void kovac_notes_record_declarations(void) {
    kovac_notes_record(true);
    declares = 1;
}

void kovac_notes_declare(bool declaring) {
    // A store of answers has none of a declaration, and doesn't pay for the notes.
    if (!asked_for(&declares, "KOVA_INTERNAL_RECORD_READS")) return;
    if (declaring) kovac_notes_record(true);
    if (inside.depth) stop("the declarations end while one is read");
    notes.declaring = declaring;
}

// Room for twice as many of `size`, at least `least`. False without memory for it.
static bool grown(void *list, uint32_t *room, uint32_t least, size_t size) {
    uint64_t to = *room ? (uint64_t)*room * 2 : least;
    void *made = to < NOBODY ? realloc(*(void **)list, to * size) : NULL;
    if (!made) return false;
    *(void **)list = made;
    *room = (uint32_t)to;
    return true;
}

void kovac_notes_begin(void) {
    // A thread that read no declarations hasn't begun to record.
    if (!kovac_notes_wanted()) return;
    notes.on = true;
    if (notes.reading) stop("a reader begins inside another");
    if (++notes.readers == NOBODY) stop("too many readers");
    notes.mine = notes.readers;
    notes.reading = true;
    notes.lost = notes.excused = false;
    notes.count = notes.first;
    settle();
}

bool kovac_notes_declaring(void) { return notes.declaring; }

bool kovac_notes_begin_for(uint32_t part, uint64_t at) {
    if (!notes.declaring) return false;
    if (inside.depth == inside.room && !grown(&inside.turns, &inside.room, 16, sizeof *inside.turns))
        stop("out of memory");
    if (++notes.readers == NOBODY) stop("too many readers");
    inside.turns[inside.depth++] = (Turn){
        .at = at, .part = part, .mine = notes.mine, .from = notes.count, .outer = notes.reading, .lost = notes.lost};
    notes.mine = notes.readers;
    notes.reading = true;
    notes.lost = false;
    settle();
    return true;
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

void kovac_notes_product(uint32_t index) {
    // The roots of a program that runs in its compiler replace start-up at the very end.
    if (kept.written) return;
    if (!unit.open) stop("code is made for no unit");
    keep(UINT64_MAX);
    keep(index);
}

size_t kovac_notes_kept_count(void) { return kept.count; }
uint64_t kovac_notes_kept(size_t i) { return kept.words[i]; }

void kovac_notes_write(const uint8_t *text, size_t len) {
    const char *path = getenv("KOVA_INTERNAL_UNIT_READS");
    FILE *file = path ? fopen(path, "ab") : NULL;
    if (!file || fwrite(text, 1, len, file) != len || fclose(file) != 0)
        stop("the reads of the units can't be written");
    kept.written = true;
}

void kovac_notes_units(void) {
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
void kovac_notes_unit(uint32_t kind, uint32_t number, bool planned, bool making) {
    if (!notes.on) return;
    if (!notes.reading) stop("a unit is read for with no reader");
    if (making && planned && !(*spans_of(kind, number) & PLANNED))
        stop("code is made for a unit whose planning no reader saw");
    unit.kind = kind;
    unit.number = number;
    unit.making = making;
    unit.open = true;
}

void kovac_notes_unit_failed(void) { failed = true; }

bool kovac_notes_unit_known(uint32_t kind, uint32_t number) {
    return !failed && (*spans_of(kind, number) & (MADE | UNKNOWN)) == MADE;
}

static void end_turn(void);

void kovac_notes_end(void) {
    if (!notes.on) return;
    if (inside.depth) return end_turn();
    if (unit.open) {
        *spans_of(unit.kind, unit.number) |=
            (unit.making ? MADE : PLANNED) | (notes.lost ? UNKNOWN : 0);
        if (kovac_notes_keeping()) {
            keep(unit.kind);
            keep(unit.number);
            keep(notes.lost);
            keep(notes.count - notes.first);
            for (size_t i = notes.first; i < notes.count; i++) {
                Question *q = &notes.questions[notes.asked[i]];
                keep(q->kind);
                keep(q->a);
                keep(q->b);
            }
        }
        unit.open = false;
    }
    if (!notes.reading) stop("a reader ends that never began");
    notes.reading = false;
    settle();
}

void kovac_notes_lost(void) {
    if (notes.reading) notes.lost = true;
}

// All that had a message is in a slice: there it is noted who speaks.
void kovac_notes_said(void) {
    if (!slicing.on) notes.excused = true, kovac_notes_lost();
    else if (inside.depth) inside.turns[inside.depth - 1].said = true;
}

// Whether something is said by nobody that is known: no reader, and no pass that has said which it is.
static _Thread_local bool watched;
static _Thread_local uint32_t speaking;
void kovac_notes_watch(bool open) { watched = open && kovac_notes_types_checked(); }
void kovac_notes_speak(bool open) { speaking += open ? 1 : -1u; }
bool kovac_notes_unheard(void) { return watched && !notes.reading && !speaking; }

// By such a number no question asks, but for that of a type itself.
void kovac_notes_withdrawn(void) {
    if (!slicing.on) notes.excused = true, kovac_notes_lost();
}

void kovac_notes_work(void) {
    if (notes.closed) stop("a row is worked on after the declarations are closed");
}

// A read while nothing is to be noted, or none is recorded at all.
static void __attribute__((noinline)) unread(void) {
    if (!notes.on || !(notes.closed || notes.declaring) || notes.reading) return;
    if (!slicing.on) stop("a read with no reader");
    slicing.unread = true;
}

static uint32_t numbered(uint64_t kind, uint64_t a, uint64_t b) {
    if (notes.known == notes.questions_room && !grown(&notes.questions, &notes.questions_room, 1024, sizeof(Question)))
        return 0;
    notes.questions[notes.known] = (Question){.a = a, .b = b, .kind = (uint32_t)kind};
    return ++notes.known;
}

static uint64_t mixed(uint64_t x, uint64_t y) {
    unsigned __int128 p = (unsigned __int128)(x ^ 0xa0761d6478bd642full) * (y ^ 0xe7037ed1a0b428dbull);
    return (uint64_t)p ^ (uint64_t)(p >> 64);
}

static Slot *free_slot(uint64_t hash) {
    uint32_t mask = notes.hashed_room - 1;
    uint32_t i = (uint32_t)hash & mask;
    while (notes.hashed[i].number) i = (i + 1) & mask;
    return &notes.hashed[i];
}

static uint64_t hash_of(uint64_t kind, uint64_t a, uint64_t b) { return mixed(a + kind * 0x9e3779b97f4a7c15ull, b); }

static bool __attribute__((noinline)) rehashed(void) {
    Slot *old = notes.hashed;
    uint32_t had = notes.hashed_room;
    if (had > UINT32_MAX / 4) return false;
    uint32_t room = had ? had * 2 : 4096;
    Slot *made = calloc(room, sizeof *made);
    if (!made) return false;
    notes.hashed = made;
    notes.hashed_room = room;
    for (uint32_t i = 0; i < had; i++) {
        if (!old[i].number) continue;
        Question *q = &notes.questions[old[i].number - 1];
        *free_slot(hash_of(q->kind, q->a, q->b)) = old[i];
    }
    free(old);
    return true;
}

static bool __attribute__((noinline)) widened(Rows *r, uint64_t a) {
    uint32_t room = r->room ? r->room : 64;
    while (room <= a) room *= 2;
    Slot *made = calloc(room, sizeof *made);
    if (!made) return false;
    if (r->room) memcpy(made, r->slots, r->room * sizeof *made);
    free(r->slots);
    *r = (Rows){.slots = made, .room = room};
    return true;
}

// The slot of a question, whose number is 0 if nobody asked it yet. Null without memory for it.
static inline Slot *slot_of(uint64_t kind, uint64_t a, uint64_t b) {
    if (b == 0 && a < ROWS) {
        Rows *r = &notes.rows[kind];
        if (a >= r->room && !widened(r, a)) return NULL;
        return &r->slots[a];
    }
    if (notes.hashed_used >= notes.hashed_room / 2 && !rehashed()) return NULL;
    uint32_t mask = notes.hashed_room - 1;
    for (uint32_t i = (uint32_t)hash_of(kind, a, b) & mask;; i = (i + 1) & mask) {
        Slot *s = &notes.hashed[i];
        if (!s->number) return s;
        Question *q = &notes.questions[s->number - 1];
        if (q->a == a && q->b == b && q->kind == kind) return s;
    }
}

static bool named(Slot *s, uint64_t kind, uint64_t a, uint64_t b) {
    if (s->number) return true;
    s->number = numbered(kind, a, b);
    if (s->number && (b != 0 || a >= ROWS)) notes.hashed_used++;
    return s->number != 0;
}

// Without room for it, what the reader asked isn't known, and the build goes on.
static void note(uint64_t kind, uint64_t a, uint64_t b) {
    Slot *s = slot_of(kind, a, b);
    if (!s) return kovac_notes_lost();
    if (s->last == notes.now) return;
    if (!named(s, kind, a, b)) return kovac_notes_lost();
    if (notes.count == notes.asked_room) {
        size_t to = notes.asked_room ? notes.asked_room * 2 : 4096;
        uint32_t *made = realloc(notes.asked, to * sizeof *made);
        if (!made) return kovac_notes_lost();
        notes.asked = made;
        notes.asked_room = to;
    }
    s->last = notes.now;
    notes.asked[notes.count++] = s->number - 1;
}

// Apart, so that a row asked again saves no registers for it.
static void __attribute__((noinline)) note_row(uint32_t kind, uint64_t a) {
    if (notes.now == NOBODY) return unread();
    if (kind >= QUESTIONS) stop("more kinds of questions than there is room for");
    note(kind, a, 0);
}

void kovac_notes_row(uint32_t kind, uint64_t a) {
    Rows *r = &notes.rows[kind % QUESTIONS];
    if (a < r->room && r->slots[a].last == notes.now) return;
    note_row(kind, a);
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

uint64_t kovac_notes_hash(const uint8_t *name, size_t len) {
    uint64_t h = len;
    size_t left = len;
    for (; left > 8; left -= 8, name += 8) h = mixed(h, word(name));
    uint64_t last = 0;
    if (left >= 4) last = (uint64_t)half(name) << 32 | half(name + left - 4);
    else if (left > 0) last = (uint64_t)name[0] << 16 | (uint64_t)name[left / 2] << 8 | name[left - 1];
    // Never 0, which a number has.
    return mixed(h, last) | 1;
}

void kovac_notes_name(uint32_t kind, uint64_t a, const uint8_t *name, size_t len) {
    if (notes.now == NOBODY) return unread();
    if (kind >= QUESTIONS) stop("more kinds of questions than there is room for");
    uint32_t had = notes.known;
    note(kind, a, kovac_notes_hash(name, len));
    if ((slicing.on || kovac_notes_types_checked()) && notes.known != had) keep_name(had, name, len);
}

void kovac_notes_pair(uint32_t kind, uint64_t a, uint64_t b) {
    if (notes.now == NOBODY) return unread();
    if (kind >= QUESTIONS) stop("more kinds of questions than there is room for");
    note(kind, a, b);
}

void kovac_notes_answered(size_t from) {
    if (notes.now == NOBODY) return;
    while (notes.count > notes.first + from) {
        Question q = notes.questions[notes.asked[--notes.count]];
        // The reader may ask it again for itself.
        Slot *s = slot_of(q.kind, q.a, q.b);
        if (!s) return kovac_notes_lost();
        s->last = 0;
    }
}

static void end_turn(void) {
    Turn t = inside.turns[--inside.depth];
    uint32_t count = (uint32_t)(notes.count - t.from);
    while (owned.count + count > owned.room)
        if (!grown(&owned.asked, &owned.room, 4096, sizeof *owned.asked)) stop("out of memory");
    if (owned.turns == owned.turns_room && !grown(&owned.ended, &owned.turns_room, 256, sizeof *owned.ended))
        stop("out of memory");
    if (count) memcpy(owned.asked + owned.count, notes.asked + t.from, count * sizeof *owned.asked);
    owned.count += count;
    owned.ended[owned.turns++] = (Ended){.at = t.at, .part = t.part, .count = count, .lost = notes.lost, .said = t.said};
    notes.count = t.from;
    notes.reading = t.outer;
    notes.lost = t.lost;
    notes.mine = t.mine;
    settle();
    if (!inside.depth) return;
    // What both asked was marked as the inner one's: the outer one doesn't note it twice. What only those around the
    // outer one asked stays theirs, so that it notes that when it asks too.
    for (size_t i = inside.turns[inside.depth - 1].from; i < notes.count; i++) {
        Question q = notes.questions[notes.asked[i]];
        Slot *s = slot_of(q.kind, q.a, q.b);
        if (s) s->last = notes.mine;
    }
}

size_t kovac_notes_turns(void) { return owned.turns; }
uint64_t kovac_notes_turn_at(size_t i) { return owned.ended[i].at; }
uint32_t kovac_notes_turn_part(size_t i) { return owned.ended[i].part; }
uint32_t kovac_notes_turn_count(size_t i) { return owned.ended[i].count; }
bool kovac_notes_turn_lost(size_t i) { return owned.ended[i].lost; }
bool kovac_notes_turn_said(size_t i) { return owned.ended[i].said; }
uint32_t kovac_notes_turn_asked(size_t i) { return owned.asked[i]; }

bool kovac_notes_asker(uint32_t *part, uint64_t *at) {
    if (!inside.depth) return false;
    *part = inside.turns[inside.depth - 1].part;
    *at = inside.turns[inside.depth - 1].at;
    return true;
}

size_t kovac_notes_count(void) { return notes.count - notes.first; }

uint32_t kovac_notes_asked(size_t i) { return notes.asked[notes.first + i]; }

size_t kovac_notes_keep(void) { return notes.first = notes.count; }

void kovac_notes_copy(size_t from, size_t count, uint32_t *out) {
    if (count) memcpy(out, notes.asked + from, count * sizeof *out);
}

uint32_t kovac_notes_known(void) { return notes.known; }

uint32_t kovac_notes_number(uint32_t kind, uint64_t a, uint64_t b) {
    Slot *s = kind < QUESTIONS ? slot_of(kind, a, b) : NULL;
    if (!s || !named(s, kind, a, b)) stop("out of memory");
    return s->number - 1;
}

uint32_t kovac_notes_kind(uint32_t number) { return notes.questions[number].kind; }
uint64_t kovac_notes_of(uint32_t number) { return notes.questions[number].a; }
uint64_t kovac_notes_named(uint32_t number) { return notes.questions[number].b; }

void kovac_notes_forget(void) {
    for (int k = 0; k < QUESTIONS; k++) free(notes.rows[k].slots);
    memset(notes.rows, 0, sizeof notes.rows);
    free(notes.hashed);
    free(notes.questions);
    free(notes.asked);
    notes.hashed = NULL;
    notes.questions = NULL;
    notes.asked = NULL;
    notes.hashed_used = notes.hashed_room = notes.known = notes.questions_room = 0;
    notes.first = notes.count = notes.asked_room = 0;
    free(owned.asked);
    free(owned.ended);
    memset(&owned, 0, sizeof owned);
    free(slicing.names);
    free(slicing.name_at);
    slicing.names = NULL;
    slicing.name_at = NULL;
    slicing.names_len = slicing.names_room = slicing.name_at_room = 0;
}

bool kovac_notes_storable(void) { return !notes.lost; }
bool kovac_notes_strayed(void) { return notes.lost && !notes.excused; }
