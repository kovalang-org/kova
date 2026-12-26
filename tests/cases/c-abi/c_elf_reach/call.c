#include "c.h"

extern int answer(void);

int from_c(void) { return answer(); }

int call(int (*f)(void)) { return f(); }
