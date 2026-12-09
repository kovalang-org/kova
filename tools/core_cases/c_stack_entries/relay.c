#include "c.h"

int64_t relay(callback_fn cb) {
    return cb(-101, -18001, 63001, -12345678, UINT64_C(18446744073709551234), 250, -22001);
}
