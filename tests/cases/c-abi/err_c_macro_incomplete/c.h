struct engine;
struct engine *engine_open(int kind);
// A value of a type the header only declares.
#define ENGINE (*engine_open(1))
// A value of a call that lacks its argument.
#define OPENED (*engine_open())
// A cast to a type of <stdint.h>, which nothing here includes.
#define BYTES ((uint64_t)8)

#define X NULL
#define run absent_function
struct box { int value; };
#define item value

typedef int T;
#define Wide unsigned long
#define Byte char
#define Box struct box
#define PtrType T *
#define ReadOnly const T
#define Cycle Other
#define Other Cycle
static inline void f(void) { typedef int local_t; }
#define Local local_t
#define invalid engine_open(1,2)
#define nested_item item
#define broken (1 + )
