#ifndef NATIVE_RACE_H
#define NATIVE_RACE_H
#include <stdint.h>
void start_workers(void);
void wait_for_start(void);
void finish_read(uint64_t value);
void wait_for_read(void);
void finish_write(void);
#endif
