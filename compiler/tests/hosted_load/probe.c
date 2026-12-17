#define _GNU_SOURCE
#include "c.h"
#include "../../src/hosted/hosted.h"

#include <errno.h>
#include <sys/mman.h>

#ifdef __APPLE__
#include <mach/mach.h>
#include <mach/mach_vm.h>
#endif

#if defined(__APPLE__) && defined(__aarch64__)
#include "../../src/hosted/jit_retry.h"

__attribute__((used)) static unsigned switch_calls;
static volatile sig_atomic_t traps;
static bool slept;

// Mirror libpthread's readback mismatch site. Only the first call traps.
__attribute__((naked)) static void fault_switch(int enabled) {
    __asm__ volatile(
        "0: adrp x9, _switch_calls@PAGE\n"
        "ldr w8, [x9, _switch_calls@PAGEOFF]\n"
        "add w8, w8, #1\n"
        "str w8, [x9, _switch_calls@PAGEOFF]\n"
        "cmp w8, #1\n"
        "b.eq 2f\n"
        "ret\n"
        ".space 348 - (. - 0b)\n"
        "2: mov x8, #1\n"
        "mov x9, #0\n"
        "cmp x8, x9\n"
        "b.ne 1f\n"
        "ret\n"
        ".space 28\n"
        "1: brk #1\n"
        "ret");
}

static void prior_trap(int sig, siginfo_t *info, void *context) {
    if (sig != SIGTRAP || info == NULL || context == NULL) return;
    traps++;
    // If the retry handler missed the injected BRK, let the check fail without trapping again.
    ucontext_t *uc = context;
    if (uc->uc_mcontext->__ss.__pc == (uintptr_t)fault_switch + 396)
        uc->uc_mcontext->__ss.__pc += 4;
}

static int fault_backoff(const struct timespec *duration, struct timespec *left) {
    struct sigaction live;
    slept = sigaction(SIGTRAP, NULL, &live) == 0 &&
            (live.sa_flags & SA_SIGINFO) && live.sa_sigaction == prior_trap;
    raise(SIGTRAP);
    return nanosleep(duration, left);
}
#endif

bool hosted_probe_jit_retry(void) {
#if defined(__APPLE__) && defined(__aarch64__)
    struct sigaction before, prior = {.sa_sigaction = prior_trap, .sa_flags = SA_SIGINFO};
    sigemptyset(&prior.sa_mask);
    if (sigaction(SIGTRAP, &prior, &before) != 0) return false;
    bool switched = jit_retry(fault_switch, fault_backoff);
    struct sigaction after;
    return sigaction(SIGTRAP, &before, &after) == 0 &&
           (after.sa_flags & SA_SIGINFO) && after.sa_sigaction == prior_trap &&
           switched && switch_calls == 2 && slept && traps == 1;
#else
    return false;
#endif
}

bool hosted_probe_unmapped(uint64_t base, uint64_t size) {
#ifdef __APPLE__
    // Darwin's mincore reports residency, not gaps in the virtual address space.
    mach_vm_address_t at = base;
    mach_vm_size_t length;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = mach_vm_region(mach_task_self(), &at, &length, VM_REGION_BASIC_INFO_64,
                                     (vm_region_info_t)&info, &count, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    return kr == KERN_INVALID_ADDRESS || (kr == KERN_SUCCESS && at >= base + size);
#else
    size_t page = kova_hosted_page_size();
    for (uint64_t offset = 0; offset < size; offset += page) {
        unsigned char resident;
        if (mincore((void *)(uintptr_t)(base + offset), page, &resident) != -1 || errno != ENOMEM)
            return false;
    }
    return true;
#endif
}

uint64_t hosted_probe_execute_open(void) {
#if defined(__APPLE__) && defined(__aarch64__)
    int32_t err;
    const uint64_t page = kova_hosted_page_size();
    const uint64_t base = kova_hosted_map(page, page, page, &err);
    if (base != 0) {
        const uint32_t code[] = {0x52800540, 0xd65f03c0}; // mov w0, #42; ret
        kova_hosted_write(base, (const uint8_t *)code, sizeof code);
        kova_hosted_publish(base, 0, sizeof code, 0, 0);
    }
    return base;
#else
    return 0;
#endif
}

bool hosted_probe_execute_close(uint64_t base) {
    // The calling thread must be able to execute an independent JIT page before we
    // unmap it: unmap itself would switch the thread back to execute mode.
    int result = ((int (*)(void))(uintptr_t)base)();
    kova_hosted_unmap(base, kova_hosted_page_size());
    return result == 42;
}
