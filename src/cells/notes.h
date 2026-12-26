#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// What a reader asked the tables (`cells.kova`). Each thread has a reader of its own.
// Whether any thread records what it reads, asked before the first table is made.
bool kovac_notes_wanted(void);
// Notes who asks what from here on, the declarations too, or stops that: before any table is made.
void kovac_notes_slice(bool on);
// A name that is looked for among all that are like it. A slice keeps those, each with a line's end: fills `out` with
// them if they fit in `room`, and gives their length.
void kovac_notes_seek(const uint8_t *name, size_t len);
size_t kovac_notes_text(uint32_t number, size_t room, uint8_t *out);
size_t kovac_notes_sought(size_t room, uint8_t *out);
// The same where nothing more than the slice has could be found.
void kovac_notes_seek_none(void);
// Whether something was read then without a reader.
bool kovac_notes_unread(void);
void kovac_notes_record(bool on);
void kovac_notes_close(bool closed);
void kovac_notes_begin(void);
void kovac_notes_end(void);
// While the declarations are read, a read without a reader stops the compiler, as once they are closed. Only with
// `KOVA_INTERNAL_RECORD_READS`, or after a test called the second.
void kovac_notes_declare(bool declaring);
bool kovac_notes_declaring(void);
void kovac_notes_record_declarations(void);
// Begins a turn of who reads for the declaration at `at`, or for a part of it. It may lie inside another reader. False
// if nothing begins, as the declarations aren't read or aren't recorded. The turns that ended are in a list, each with
// what it asked, one after another.
bool kovac_notes_begin_for(uint32_t part, uint64_t at);
size_t kovac_notes_turns(void);
uint64_t kovac_notes_turn_at(size_t i);
uint32_t kovac_notes_turn_part(size_t i);
uint32_t kovac_notes_turn_count(size_t i);
bool kovac_notes_turn_lost(size_t i);
bool kovac_notes_turn_said(size_t i);
uint32_t kovac_notes_turn_asked(size_t i);
// Who has the turn now. False if nobody has.
bool kovac_notes_asker(uint32_t *part, uint64_t *at);
// Drops what was noted since the count was `from`: it belongs to an answer noted before that.
void kovac_notes_answered(size_t from);
// Before the first unit of an image: what became of the units of the one before is forgotten.
void kovac_notes_units(void);
// The present reader reads for a unit's plan or, where `making`, its code. `planned` units have
// both.
void kovac_notes_unit(uint32_t kind, uint32_t number, bool planned, bool making);
// Some code of the image couldn't be made, so no unit of it is known.
void kovac_notes_unit_failed(void);
// Whether what each unit asked is kept until the image is made, and then written out.
bool kovac_notes_keeping(void);
// Whether reads of types are noted: by those who make code, and to check that a check needn't.
bool kovac_notes_types(void);
bool kovac_notes_types_checked(void);
// Whether an image's functions are planned last to first, and whether its units are made so: two
// switches, as the plan numbers what the units are made by, and both together undo each other.
bool kovac_notes_plan_backwards(void);
bool kovac_notes_units_backwards(void);
// The present unit made the definition the caller knows as `index`.
void kovac_notes_product(uint32_t index);
// For each reader of a unit, in turn: the products, as UINT64_MAX and an index each; then the
// unit's kind and number, whether a read was lost, how many follow, and those, three words each.
size_t kovac_notes_kept_count(void);
uint64_t kovac_notes_kept(size_t i);
void kovac_notes_write(const uint8_t *text, size_t len);
// Whether the unit's code was made and all that its readers asked is known.
bool kovac_notes_unit_known(uint32_t kind, uint32_t number);
void kovac_notes_lost(void);
void kovac_notes_said(void);
void kovac_notes_watch(bool open);
void kovac_notes_speak(bool open);
bool kovac_notes_unheard(void);
void kovac_notes_withdrawn(void);
void kovac_notes_work(void);
void kovac_notes_row(uint32_t kind, uint64_t a);
// About a key of two words.
void kovac_notes_pair(uint32_t kind, uint64_t a, uint64_t b);
void kovac_notes_name(uint32_t kind, uint64_t a, const uint8_t *name, size_t len);
// What a name is noted as.
uint64_t kovac_notes_hash(const uint8_t *name, size_t len);
// How many questions the last reader noted, each once, and the number of one. They are there until
// the next one begins, or for good once kept.
size_t kovac_notes_count(void);
uint32_t kovac_notes_asked(size_t i);
// The reader is lost, and not for what it said.
bool kovac_notes_strayed(void);
bool kovac_notes_storable(void);
// Keeps the last reader's notes. All that are kept are in one list; gives its length.
size_t kovac_notes_keep(void);
void kovac_notes_copy(size_t from, size_t count, uint32_t *out);
// Each question has a number, from 0. One that nobody asked yet is given the next.
uint32_t kovac_notes_known(void);
uint32_t kovac_notes_number(uint32_t kind, uint64_t a, uint64_t b);
uint32_t kovac_notes_kind(uint32_t number);
uint64_t kovac_notes_of(uint32_t number);
uint64_t kovac_notes_named(uint32_t number);
// Drops all notes and numbers, for a check that begins.
void kovac_notes_forget(void);
