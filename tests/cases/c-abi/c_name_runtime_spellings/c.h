// Names kova's runtime has, spelled in `c.h` as no symbol the program links: a macro, a
// typedef, an enum constant, words of a string, a function and a variable linked by another
// name, and a function and a variable defined `static`, which have no symbol.
#define kova_start 7
typedef int kova_alloc;
enum { kova_panic = 3 };
#define MOTTO "kova_testing kova_free_alloc"

#ifdef __APPLE__
#define LABEL "_answer_twice"
#define COUNT "_answer_count"
#else
#define LABEL "answer_twice"
#define COUNT "answer_count"
#endif

int answer(void);
int kova_test_error(void) __asm__(LABEL);
extern int kova_start_checked __asm__(COUNT);
static int kova_heap_check_start = 4;

static inline int twice(kova_alloc x) { return 2 * x; }
static inline int kova_caller(void) { return 5; }
