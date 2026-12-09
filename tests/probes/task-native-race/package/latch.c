#include "c.h"
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>

static atomic_bool started;
static atomic_bool read_done;
static atomic_bool write_done;

void start_workers(void) {
    fputs("workers released\n", stderr);
    atomic_store_explicit(&started, 1, memory_order_release);
}

void wait_for_start(void) {
    while (!atomic_load_explicit(&started, memory_order_acquire)) sched_yield();
}

// Make the read hook finish before the write hook runs, without creating
// a happens-before edge between the two native accesses. The reader then
// waits for the write: a task that ends takes the runtime's locks, and a
// writer thread that starts after that would be ordered after the read.
void finish_read(uint64_t value) {
    (void)value;
    atomic_store_explicit(&read_done, 1, memory_order_relaxed);
    while (!atomic_load_explicit(&write_done, memory_order_relaxed)) sched_yield();
}

void wait_for_read(void) {
    while (!atomic_load_explicit(&read_done, memory_order_relaxed)) sched_yield();
}

void finish_write(void) {
    atomic_store_explicit(&write_done, 1, memory_order_relaxed);
}
