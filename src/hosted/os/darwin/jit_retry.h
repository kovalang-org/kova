// A single-threaded helper can retry libpthread's write switch when the kernel restores the
// old register value between libpthread's write and readback. Other traps are not recoverable.
#include <stdbool.h>
#include <signal.h>
#include <stdint.h>
#include <sys/ucontext.h>
#include <time.h>

static struct {
    uintptr_t sp;
    volatile uintptr_t resume;
    uintptr_t switch_pc;
    volatile sig_atomic_t installed;
    struct sigaction before;
} jit_attempt;

static void jit_disarm(void) {
    if (jit_attempt.installed) {
        sigaction(SIGTRAP, &jit_attempt.before, NULL);
        jit_attempt.installed = 0;
    }
}

static void jit_trap(int sig, siginfo_t *info, void *context) {
    ucontext_t *uc = context;
    uintptr_t pc = uc->uc_mcontext->__ss.__pc;
    uint32_t esr = uc->uc_mcontext->__es.__esr;
    // Darwin arm64 need not set TRAP_BRKPT. Require the architectural BRK #1 syndrome
    // and the readback-mismatch site in pthread_jit_write_protect_np on macOS 27.
    // Don't guess on a libpthread with a different layout or instruction sequence.
    if (jit_attempt.resume != 0 && (info->si_code == 0 || info->si_code == TRAP_BRKPT) &&
        (uintptr_t)info->si_addr == pc && (esr & 0xfc00ffff) == 0xf0000001 &&
        pc - jit_attempt.switch_pc == 396) {
        const uint32_t *insn = (const uint32_t *)pc;
        if (insn[-10] == 0xeb09011f && insn[-9] == 0x54000121 && insn[0] == 0xd4200020) {
            // cmp x8, x9; b.ne to this brk #1
            uc->uc_mcontext->__ss.__sp = jit_attempt.sp;
            uc->uc_mcontext->__ss.__pc = jit_attempt.resume;
            return;
        }
    }
    // Give custom handlers the original info and context under their original mask and
    // flags. Restore first, so a handler can change its own disposition (or not return).
    const struct sigaction before = jit_attempt.before;
    jit_disarm();
    if (before.sa_handler == SIG_DFL) raise(sig);
    else if (before.sa_handler != SIG_IGN) {
        if (before.sa_flags & SA_SIGINFO) before.sa_sigaction(sig, info, context);
        else before.sa_handler(sig);
    }
}

// Preserve the AArch64 ABI's callee-saved registers even if the trap interrupted libpthread.
__attribute__((naked)) static int jit_try(void *state, void (*switch_mode)(int)) {
    __asm__ volatile(
        "stp x29, x30, [sp, #-176]!\n"
        "mov x29, sp\n"
        "stp x19, x20, [sp, #16]\n"
        "stp x21, x22, [sp, #32]\n"
        "stp x23, x24, [sp, #48]\n"
        "stp x25, x26, [sp, #64]\n"
        "stp x27, x28, [sp, #80]\n"
        "stp d8, d9, [sp, #96]\n"
        "stp d10, d11, [sp, #112]\n"
        "stp d12, d13, [sp, #128]\n"
        "stp d14, d15, [sp, #144]\n"
        "str x0, [sp, #160]\n"
        "mov x9, sp\n"
        "str x9, [x0]\n"
        "adr x9, 1f\n"
        "str x9, [x0, #8]\n"
        "mov x16, x1\n"
        "mov w0, #0\n"
        "blr x16\n"
        "mov w0, #0\n"
        "b 2f\n"
        "1: mov w0, #1\n"
        "2: ldr x9, [sp, #160]\n"
        "str xzr, [x9, #8]\n"
        "ldp d14, d15, [sp, #144]\n"
        "ldp d12, d13, [sp, #128]\n"
        "ldp d10, d11, [sp, #112]\n"
        "ldp d8, d9, [sp, #96]\n"
        "ldp x27, x28, [sp, #80]\n"
        "ldp x25, x26, [sp, #64]\n"
        "ldp x23, x24, [sp, #48]\n"
        "ldp x21, x22, [sp, #32]\n"
        "ldp x19, x20, [sp, #16]\n"
        "ldp x29, x30, [sp], #176\n"
        "ret");
}

static bool jit_retry(void (*switch_mode)(int), int (*backoff)(const struct timespec *, struct timespec *)) {
    struct timespec pause = {.tv_nsec = 50000};
    jit_attempt.switch_pc = (uintptr_t)switch_mode;
    for (int i = 0; i < 8; i++, pause.tv_nsec *= 2) {
        jit_attempt.resume = 0;
        if (sigaction(SIGTRAP, NULL, &jit_attempt.before) != 0) break;
        // Don't consume a one-shot disposition on an internal, recoverable trap.
        if (jit_attempt.before.sa_flags & SA_RESETHAND) break;
        struct sigaction retry = jit_attempt.before;
        retry.sa_sigaction = jit_trap;
        retry.sa_flags |= SA_SIGINFO;
        jit_attempt.installed = 1;
        if (sigaction(SIGTRAP, &retry, NULL) != 0) {
            jit_attempt.installed = 0;
            break;
        }
        int trapped = jit_try(&jit_attempt, switch_mode);
        jit_disarm();
        if (!trapped) return true;
        backoff(&pause, NULL);
    }
    return false;
}
