// Numbers of C: `#define`s, enum constants, and those of the C library.
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>

enum flag { FLAG_READ = 1, FLAG_WRITE = 2 };
#define RATIO 0.25
#define HIGH_BIT 0x80000000u
// An enum type, as curl's: the integer the target's C compiler picks for it.
typedef enum { RESULT_OK, RESULT_FAILED } result;
result perform(void);
