#include "../c.h"
#include <stdlib.h>

extern int roads_answer(void);

static int made;

__attribute__((constructor)) static void make(void) {
    made = 5;
    setenv("ROADS_C", "set", 1);
}

int twice(int n) { return n * 2; }
int constructed(void) { return made; }
int ask_back(void) { return roads_answer(); }
