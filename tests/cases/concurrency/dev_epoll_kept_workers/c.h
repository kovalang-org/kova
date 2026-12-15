#include <stddef.h>

// `fork`, `_exit` and `waitpid` (its exit status, 128 + the signal that ended it, or -1).
int fork_child(void);
void child_exit(int code);
int wait_child(int pid);

// Calls `kept_blocks(rounds)` on 4 threads it starts, one after another or at once: 0, or
// 1 when one failed.
int run_hosts(int one_at_a_time, unsigned rounds);
