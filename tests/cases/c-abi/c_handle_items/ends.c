#include "c.h"

static unsigned char byte = 7;

int look(const unsigned char *p) { return p ? *p : -1; }
void poke(unsigned char *p) { *p += 1; }
void fill(unsigned char **p) { *p = &byte; }
