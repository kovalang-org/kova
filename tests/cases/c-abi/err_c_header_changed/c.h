// A header that changed under the program: each comment says what a line was.
typedef struct store store;
// int store_close(store *s);
int store_shut(store *s);
// #define LIMIT 8
#define MOST 8
struct segment { int from; int to; };
// int segment_length(const struct segment *s);
void segment_length(const struct segment *s);
// typedef struct { int (*on_event)(int *seen, int code); } handler;
typedef struct { int (*on_event)(char *seen, int code); } handler;
// static inline unsigned twice(unsigned n) { return n * 2; }
static inline unsigned twice(long double n) { return (unsigned)(n * 2); }
// struct label { int width; int height; };
struct label { int breadth; int height; };
// double fill(double by, double to);
void fill(double by, double to);
// struct sample { double value; };
struct sample { double level; int at; };
struct reading { struct sample last; };
// double sum(int count, ...);
void sum(int count, ...);
// typedef double (*scale_fn)(double by);
typedef double (*scale_fn)(long double by);
// #define WIDTH 3
typedef int WIDTH;
// typedef struct { void (*on_seen)(int *seen); } watcher;
typedef struct { void (*on_seen)(const int *seen); } watcher;
