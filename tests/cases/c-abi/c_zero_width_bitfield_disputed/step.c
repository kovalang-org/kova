#include "c.h"

union float_or_zero float_step(union float_or_zero v) { v.value += 0.5f; return v; }
void float_step_at(union float_or_zero *v) { v->value += 0.5f; }
struct float_padded padded_step(struct float_padded v) { v.value += 0.5f; return v; }
float read_with(float_reader read, union float_or_zero *v) { return read(*v); }
