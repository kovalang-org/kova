#ifndef MIXED_RACE_H
#define MIXED_RACE_H
#include <stdint.h>
void start_workers(void);
void wait_for_start(void);
void finish_first(void);
void wait_for_first(void);
void finish_second(void);
void wait_for_second(void);
void finish_read(uint64_t value);
void c_read_word(const uint64_t *word);
void c_write_word(uint64_t *word);
#endif
