#include "win/answer.h"
int port(void);
int extra(void);
int answer(void) { return port() + extra(); }
