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

// A setter parameter named v would hide the global, even in a macro's subscript.
extern int v, value[4];
#define count value[v]
// Both accessors must skip names already in use.
extern int set_count;
typedef int set_count_2;
#define set_count_3(x) (x)
int get_count(void);
enum { get_count_2 = 1 };

// These names would share a setter. INT lowercases to a C keyword.
extern int V, INT, GET_V;

struct box { int f; };
extern struct box box;
#define field box.f
