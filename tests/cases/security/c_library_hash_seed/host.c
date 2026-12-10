// Calls the library of this case through seedlib.h, its first call a hash, from two threads
// at once.
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>

#include "seedlib.h"

static void *first(void *seeded) {
    *(bool *)seeded = seedlib_seeded();
    return NULL;
}

int main(void) {
    bool seeded[2];
    pthread_t threads[2];
    for (int i = 0; i < 2; i++) pthread_create(&threads[i], NULL, first, &seeded[i]);
    for (int i = 0; i < 2; i++) pthread_join(threads[i], NULL);
    printf("seeded: %d %d\n", seeded[0], seeded[1]);
    const uint64_t values[] = {5, 7, 5, 9, 7, 5};
    printf("distinct: %zu\n", seedlib_distinct(values, sizeof values / sizeof values[0]));
    return 0;
}
