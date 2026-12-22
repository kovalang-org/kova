#include <stdbool.h>

// Whether a signal a crash raises has a handler this program didn't set.
bool handled(void);
void bad_access(void);
