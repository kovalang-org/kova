#include <stddef.h>

// Bracket work that cannot give up a CPU slot.
void enter(void);
void leave(void);
size_t take_peak(void);
