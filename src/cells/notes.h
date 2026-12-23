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
void kova_notes_lost(void);
void kova_notes_work(void);
void kova_notes_row(uint32_t kind, uint64_t a);
void kova_notes_name(uint32_t kind, uint64_t a, const uint8_t *name, size_t len);
size_t kova_notes_count(void);
uint64_t kova_notes_at(size_t i);
bool kova_notes_storable(void);
