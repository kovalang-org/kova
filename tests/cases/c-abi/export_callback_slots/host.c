#include <assert.h>
#include "slots.h"

typedef uint32_t (*Callback)(uint32_t);

static uint32_t increment(uint32_t n) { return n + 1; }
static uint32_t invoke(Callback *p) { return (*p)(41); }

int main(void) {
    Callback cb = increment;
    Callback *p = &cb;
    assert(has_slot(&cb));
    assert(!has_slot(NULL));
    assert(unnamed(&cb) == 3);
    double_slot(&p);
    void (*observer)(const State *) = NULL;
    state_slot(&observer);
    assert(visit(invoke, &cb) == 42);
    return 0;
}
