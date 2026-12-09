// What the OS itself decides on the real disk, which `std::fs` names as a platform
// difference: each OS's own answer, so each test checks it where it runs.
#ifdef __APPLE__
// A draft has a hidden name: macOS has no file without one.
#define DRAFT_NAMED 1
#define MOST_LINKS 32
#define LONGEST_TARGET 1023
#define LONGEST_PATH 1023
// `/tmp` is a link to `private/tmp`.
#define REAL_TMP "/private/tmp"
#else
#define DRAFT_NAMED 0
#define MOST_LINKS 40
#define LONGEST_TARGET 4095
#define LONGEST_PATH 4095
#define REAL_TMP "/tmp"
#endif
