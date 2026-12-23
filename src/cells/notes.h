#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// What a reader asked the tables (`cells.kova`). Each thread has a reader of its own.
// Whether any thread records what it reads, asked before the first table is made.
bool kova_notes_wanted(void);
void kova_notes_record(bool on);
void kova_notes_close(bool closed);
void kova_notes_begin(void);
void kova_notes_end(void);
// Drops what was noted since the count was `from`: it belongs to an answer noted before that.
void kova_notes_answered(size_t from);
// Before the first unit of an image: what became of the units of the one before is forgotten.
void kova_notes_units(void);
// The present reader reads for a unit's plan or, where `making`, its code. `planned` units have
// both.
void kova_notes_unit(uint32_t kind, uint32_t number, bool planned, bool making);
// Some code of the image couldn't be made, so no unit of it is known.
void kova_notes_unit_failed(void);
// Whether the unit's code was made and all that its readers asked is known.
bool kova_notes_unit_known(uint32_t kind, uint32_t number);
void kova_notes_lost(void);
void kova_notes_work(void);
void kova_notes_row(uint32_t kind, uint64_t a);
void kova_notes_name(uint32_t kind, uint64_t a, const uint8_t *name, size_t len);
size_t kova_notes_count(void);
uint64_t kova_notes_at(size_t i);
bool kova_notes_storable(void);
