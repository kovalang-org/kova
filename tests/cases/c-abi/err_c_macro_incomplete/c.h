struct engine;
struct engine *engine_open(int kind);
// A value of a type the header only declares.
#define ENGINE (*engine_open(1))
// A value of a call that lacks its argument.
#define OPENED (*engine_open())
// A cast to a type of <stdint.h>, which nothing here includes.
#define BYTES ((uint64_t)8)
