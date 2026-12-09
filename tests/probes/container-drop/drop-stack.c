// Map insertion in this probe uses the hosted native lane. Set the limit
// in its image runner, not in kova while it is compiling the image.
#define _GNU_SOURCE
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

__attribute__((constructor)) static void limit_drop_stack(void) {
    if (strcmp(program_invocation_name, "kova:exec-helper") != 0) return;
    struct rlimit limit;
    if (getrlimit(RLIMIT_STACK, &limit) != 0) abort();
    limit.rlim_cur = 512 * 1024;
    if (setrlimit(RLIMIT_STACK, &limit) != 0) abort();
    static const char receipt[] = "drop stack: 512 KiB\n";
    if (write(STDERR_FILENO, receipt, sizeof receipt - 1) != sizeof receipt - 1) abort();
}
