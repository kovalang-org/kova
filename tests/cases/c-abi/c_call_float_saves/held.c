#ifndef _WIN32
#include <pthread.h>
#endif
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "c.h"

// The program's own export, which takes no `io` here.
double waits_and_churns(double x);

// Calls `f(x)` with eight bit patterns in d8–d15, whatever the C compiler would keep there,
// and says whether each came back: 1, or 0 where a register or the result differs, which it
// writes to stderr.
static int kept(churn_fn f, double x, double wanted) {
#if defined(__aarch64__)
    // Signaling and quiet NaNs with payloads, −0.0, the least subnormal, infinity, all ones.
    static const uint64_t before[8] = {
        0x7ff0dead0000beef, 0xfff8000000001234, 0x8000000000000000, 0x0000000000000001,
        0x7ff0000000000000, 0xffffffffffffffff, 0x3ff0000000000001, 0x0123456789abcdef,
    };
    uint64_t after[8] = {0};
    register double v __asm__("d0") = x;
    register const uint64_t *from __asm__("x20") = before;
    register uint64_t *to __asm__("x21") = after;
    register churn_fn call __asm__("x22") = f;
    // The call is below what this function may keep under its stack pointer. A call may change
    // x18 where it isn't the platform's.
    __asm__ volatile(
        "sub sp, sp, #128\n"
        "ldp d8, d9, [%1]\n"
        "ldp d10, d11, [%1, #16]\n"
        "ldp d12, d13, [%1, #32]\n"
        "ldp d14, d15, [%1, #48]\n"
        "blr %3\n"
        "stp d8, d9, [%2]\n"
        "stp d10, d11, [%2, #16]\n"
        "stp d12, d13, [%2, #32]\n"
        "stp d14, d15, [%2, #48]\n"
        "add sp, sp, #128\n"
        : "+w"(v)
        : "r"(from), "r"(to), "r"(call)
        : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13",
          "x14", "x15", "x16", "x17", "x30", "v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9",
          "v10", "v11", "v12", "v13", "v14", "v15", "v16", "v17", "v18", "v19", "v20", "v21", "v22",
          "v23", "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31", "cc", "memory"
#ifdef __linux__
          , "x18"
#endif
    );
    int good = 1;
    for (int i = 0; i < 8; i++) {
        if (before[i] == after[i]) continue;
        good = 0;
        fprintf(stderr, "d%d held %016llx, then %016llx\n", i + 8, (unsigned long long)before[i], (unsigned long long)after[i]);
    }
#else
    const int good = 1;
    const double v = f(x);
#endif
    if (v != wanted) fprintf(stderr, "the call gave %a for %a\n", v, wanted);
    return good && v == wanted;
}

int kept_by(churn_fn f, double x, double wanted) { return kept(f, x, wanted); }

static double wanted_of_export;

static void *host(void *arg) {
    int good = 1;
    for (int i = 0; i < 10; i++) good &= kept(waits_and_churns, 3.0, wanted_of_export);
    return good ? arg : NULL;
}

int kept_by_export(double wanted) {
    int good = 1;
    wanted_of_export = wanted;
#ifndef _WIN32
    pthread_t threads[4];
    int n = 0;
    for (; n < 4; n++) {
        if (pthread_create(&threads[n], NULL, host, &good) != 0) break;
    }
    good &= n == 4;
    for (int i = 0; i < n; i++) {
        void *result = NULL;
        good &= pthread_join(threads[i], &result) == 0 && result != NULL;
    }
#endif
    return good && host(&good) != NULL;
}
