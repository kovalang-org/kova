// Inject one ordinary system error before stock accept can commit. The next
// call goes to the kernel normally. Kova and std source stay unchanged. A call
// with no arguments after the number, such as `syscall(SYS_gettid)`, passes through.
#include <errno.h>
#include <stdbool.h>
#include <sys/syscall.h>
#include <unistd.h>
bool fixture_fail_accept(void);
long fixture_accepted(long fd);
#define syscall(n, ...) ((n) == SYS_accept4 ? (fixture_fail_accept() ? (long)(errno = EMFILE, -1) \
    : fixture_accepted(syscall((n) __VA_OPT__(,) __VA_ARGS__))) : syscall((n) __VA_OPT__(,) __VA_ARGS__))
