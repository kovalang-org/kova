// The C library has this name too.
int rand(void) { return 4; }
// Only a C source that doesn't include this file calls it.
int helper(void) { return 5; }
// Nothing calls it, and nothing defines what it calls.
int missing(void);
int stray(void) { return missing(); }
// The C source defines it too, and its own is the program's.
int both(void) { return 6; }

int ask_rand(void);
int ask_helper(void);
int ask_both(void);
static inline int unused_here(void) { return 7; }
