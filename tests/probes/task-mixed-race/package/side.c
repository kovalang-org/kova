#include "c.h"
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>

static atomic_bool started;
static atomic_bool first_done;
static atomic_bool second_done;

void start_workers(void) {
    fputs("workers released\n", stderr);
    atomic_store_explicit(&started, 1, memory_order_release);
}

void wait_for_start(void) {
    while (!atomic_load_explicit(&started, memory_order_acquire)) sched_yield();
}

// Relaxed flags order the two accesses in time without a happens-before
// edge between them. The first side waits for the second: a task that ends
// takes the runtime's locks, which would order the second after it.
void finish_first(void) {
    atomic_store_explicit(&first_done, 1, memory_order_relaxed);
}

void wait_for_first(void) {
    while (!atomic_load_explicit(&first_done, memory_order_relaxed)) sched_yield();
}

void finish_second(void) {
    atomic_store_explicit(&second_done, 1, memory_order_relaxed);
}

void wait_for_second(void) {
    while (!atomic_load_explicit(&second_done, memory_order_relaxed)) sched_yield();
}

// Native Kova's read hands its value here, so the read can't be dropped.
void finish_read(uint64_t value) {
    (void)value;
    finish_first();
    wait_for_second();
}

// Plain accesses: Clang instruments them for ThreadSanitizer.
void c_read_word(const uint64_t *word) {
    volatile uint64_t value = *word;
    (void)value;
    finish_first();
    wait_for_second();
}

void c_write_word(uint64_t *word) {
    wait_for_first();
    *word = 1;
    finish_second();
}
