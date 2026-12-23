#include <stddef.h>

// Counts the calling thread, once for as long as it lives.
void saw_thread(void);

// The threads counted since the last call. 0 under a sanitizer: tasks there run for many times
// the 1 ms after which one can be made to give its turn, so more stacks wait.
size_t take_threads(void);
