#include <assert.h>
#include "callback_labels.h"

int main(void) {
    assert(exercise(3) == 13);
    assert(kova_tramp_fn_br_2_u32_u32() == 41);
    assert(kova_anon_fn_compute_0() == 42);
    assert(kova_ctx_fn_compute_0() == 43);
    assert(kova_s0_fn_apply_probe() == 45);
    assert(kova_run_fn_run_task_0() == 46);
    return 0;
}
