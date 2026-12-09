#include "layout.h"
#include "std/math/c.h"

int main(void) {
    rt_start();
    if (kova_math_sin(0.5) != 0.479425538604203) return 1;
    kova_string out = {0};
    kova_fmt_fixed(&out, 12.375, 2);
    kova_text_putc(&out, ' ');
    kova_fmt_exp(&out, -0.00125, false, 2, false);
    kova_text_putc(&out, '\n');
    fwrite(out.ptr, 1, out.len, stdout);
    kova_drop_string(&out);
    return 0;
}
