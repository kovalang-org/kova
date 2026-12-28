#define _GNU_SOURCE
#include "c.h"
#include <signal.h>
#include <sys/mman.h>
#include <ucontext.h>

/* One page of C's memory whose items change after each access, as another process or a device may
 * change them: an access faults, runs alone with the page open, and traps. */
enum { PAGE = 4096, SINGLE_STEP = 0x100 };
static struct shelf *page;

static void on_fault(int sig, siginfo_t *info, void *context) {
    char *at = info->si_addr;
    if (at < (char *)page || at >= (char *)page + PAGE) {
        signal(sig, SIG_DFL);
        return;
    }
    mprotect(page, PAGE, PROT_READ | PROT_WRITE);
    ((ucontext_t *)context)->uc_mcontext.gregs[REG_EFL] |= SINGLE_STEP;
}

static void on_step(int sig, siginfo_t *info, void *context) {
    (void)sig;
    (void)info;
    for (int i = 0; i < 2; i++)
        for (int j = 0; j < 24; j++) page->t.rows[i].a[j] += 1000;
    mprotect(page, PAGE, PROT_NONE);
    ((ucontext_t *)context)->uc_mcontext.gregs[REG_EFL] &= ~(long long)SINGLE_STEP;
}

struct shelf *watch_page(void) {
    void *got = mmap(0, PAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (got == MAP_FAILED) return 0;
    page = got;
    struct sigaction fault = { .sa_sigaction = on_fault, .sa_flags = SA_SIGINFO };
    struct sigaction step = { .sa_sigaction = on_step, .sa_flags = SA_SIGINFO };
    if (sigaction(SIGSEGV, &fault, 0) || sigaction(SIGTRAP, &step, 0)) return 0;
    return page;
}

struct shelf *watch_page_again(void) { return page; }
void watch_start(void) { mprotect(page, PAGE, PROT_NONE); }
void watch_stop(void) { mprotect(page, PAGE, PROT_READ | PROT_WRITE); }
