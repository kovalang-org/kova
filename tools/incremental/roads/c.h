#include <errno.h>

#define C_LIMIT 3

typedef struct {
    char name[4];
} tag;

typedef struct {
    short left;
    short right;
} pair;

static inline int inlined(int n) {
    errno = n;
    return errno + 1;
}

int twice(int n);
int constructed(void);
int ask_back(void);
