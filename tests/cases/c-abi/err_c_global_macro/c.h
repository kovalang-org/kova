// Needs no system header, so a check for another target reads it too.
struct sink;
// As macOS's <stdio.h> declares `stderr`: a variable of another name behind the macro.
extern struct sink *__sinkp;
#define sink __sinkp
// As glibc's does: a variable behind a macro of its own name.
extern int level;
#define level level
// Through two macros, and to a `const` variable.
#define log_sink sink
extern const int __limitp;
#define limit __limitp
