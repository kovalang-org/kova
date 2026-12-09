#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>

static pthread_t main_thread;
static atomic_int hops;

void mark_main(void) { main_thread = pthread_self(); }

size_t bump(void) {
    if (!pthread_equal(pthread_self(), main_thread)) atomic_fetch_add(&hops, 1);
    return 1;
}

int hopped(void) { return atomic_load(&hops); }
