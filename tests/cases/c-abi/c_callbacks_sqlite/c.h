// c.h, beside the manifest. Ordinary C.
#include <sqlite3.h>

// SQLITE_TRANSIENT is a cast, not a number, so it gets a typed function. c::sqlite_transient() calls it.
static inline sqlite3_destructor_type sqlite_transient(void) { return SQLITE_TRANSIENT; }
