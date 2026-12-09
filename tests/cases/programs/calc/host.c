// A C program that calls the library `kova build` makes of this case, through calc.h.
#include <stdio.h>
#include <string.h>

#include "calc.h"

// A status by its name in calc.h.
static const char *said(int32_t status) {
    switch (status) {
    case CALC_OK:
        return "CALC_OK";
    case CALC_PARSE_ERROR:
        return "CALC_PARSE_ERROR";
    case CALC_EVAL_ERROR:
        return "CALC_EVAL_ERROR";
    }
    return "unknown";
}

static void eval(const char *src) {
    double out = -1;
    const int32_t status = calc_eval(src, strlen(src), &out);
    printf("calc_eval(\"%s\") = %s, out %g\n", src, said(status), out);
}

int main(void) {
    eval("1+2*(3-1)");
    eval("-(4/8)");
    eval("2+");
    eval("1/0");
    // The bytes C passes need no NUL: the first 3 of "1+2*3".
    double out = 0;
    int32_t status = calc_eval("1+2*3", 3, &out);
    printf("calc_eval(\"1+2\" of \"1+2*3\") = %s, out %g\n", said(status), out);
    // NULL with a length of 0 is the empty string.
    status = calc_eval(NULL, 0, &out);
    printf("calc_eval(NULL, 0) = %s\n", said(status));
    fflush(stdout);
    // NULL where calc_eval writes its result panics, naming the parameter.
    calc_eval("1", 1, NULL);
    printf("not reached\n");
    return 0;
}
