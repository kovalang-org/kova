#include <stdint.h>

// Writes what the process found as it started to standard output.
void probe_report(void);
// Ends the process by signal `sig`, its default action restored.
void probe_die(int32_t sig);
// Waits for a signal, forever.
void probe_pause(void);
