// Drive the real sampler with controlled CPU, wall, and procfs samples.
#include "object.c"
#include <assert.h>

static uint64_t wall_ms = 1, cpu_ms;
static bool cpu_available = true, runs_during_read;
static char syscall_sample = '0';
static unsigned proc_reads;
static struct kova_io_worker worker = {.held_clock = -2, .held_proc_fd = 3};
static struct kova_io_hold_sample sample;

int __wrap_clock_gettime(clockid_t clock, struct timespec *t) {
    assert(clock == CLOCK_MONOTONIC || clock == worker.held_clock);
    if (clock == worker.held_clock && !cpu_available) {
        errno = EINVAL;
        return -1;
    }
    const uint64_t ms = clock == CLOCK_MONOTONIC ? wall_ms : cpu_ms;
    *t = (struct timespec){.tv_sec = ms / 1000, .tv_nsec = (ms % 1000) * 1000000};
    return 0;
}

ssize_t __wrap_pread(int fd, void *buf, size_t n, off_t offset) {
    assert(fd == worker.held_proc_fd && n == 1 && offset == 0);
    proc_reads++;
    if (syscall_sample == 0) {
        errno = EACCES;
        return -1;
    }
    if (runs_during_read) cpu_ms++;
    *(char *)buf = syscall_sample;
    return 1;
}

static bool tick(unsigned wall, unsigned cpu) {
    wall_ms += wall;
    cpu_ms += cpu;
    return kova_io_hold_elapsed(&worker, &sample, worker.held_turn);
}

int main(void) {
    struct kova_io_site site = {0};
    struct kova_io_fiber fiber = {.owner = &worker};
    kova_io_current = &fiber;
    kova_io_task_site(&site);
    assert(!tick(0, 0));
    assert(!tick(60, 60));
    kova_io_hold_word_wait();
    assert(!tick(10, 0));
    assert(!tick(200, 0)); // A private futex sleep doesn't count as a blocked syscall.
    kova_io_hold_word_wait();
    assert(tick(45, 45)); // But the CPU time on both sides of that sleep counts.
    assert(proc_reads == 0); // Neither running nor private waits need procfs.

    kova_io_hold_turn(&worker);
    kova_io_hold_begin(&fiber);
    assert(!tick(0, 0));
    assert(!tick(10, 0));
    runs_during_read = true; // A different syscall after a long spell off-CPU.
    assert(!tick(200, 0));
    runs_during_read = false;
    assert(!tick(10, 0));
    assert(!tick(10, 0));
    assert(tick(101, 0)); // A confirmed syscall wait does count.

    kova_io_hold_turn(&worker);
    kova_io_hold_begin(&fiber);
    syscall_sample = 'r'; // Runnable, but not scheduled.
    assert(!tick(0, 0));
    assert(!tick(10, 0));
    assert(!tick(200, 0));
    syscall_sample = '-'; // An exception, not a syscall wait.
    assert(!tick(10, 0));
    assert(!tick(200, 0));
    syscall_sample = 0; // An unreadable proc file falls back to wall time.
    assert(tick(10, 0));

    kova_io_hold_turn(&worker);
    kova_io_hold_begin(&fiber);
    cpu_available = false; // An unavailable thread CPU clock does too.
    assert(!tick(0, 0));
    assert(!tick(100, 0));
    assert(tick(1, 0));
}
