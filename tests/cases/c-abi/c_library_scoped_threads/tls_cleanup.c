#include <assert.h>
#include <pthread.h>

#include "c.h"

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static pthread_key_t key;
static int entered, released;
// Not `_Thread_local`: macOS frees a thread's C thread-locals before its keys' destructors run.
static uint32_t (*reenter)(void);

static void cleanup(void *unused) {
    (void)unused;
    assert(pthread_mutex_lock(&lock) == 0);
    entered = 1;
    assert(pthread_cond_signal(&changed) == 0);
    // The next task must be able to launch while this worker is exiting.
    while (!released) assert(pthread_cond_wait(&changed, &lock) == 0);
    assert(pthread_mutex_unlock(&lock) == 0);
    assert(reenter() == 204);
    assert(pthread_key_delete(key) == 0);
}

void register_cleanup(uint32_t (*call)(void)) {
    reenter = call;
    assert(pthread_key_create(&key, cleanup) == 0);
    assert(pthread_setspecific(key, &key) == 0);
}

void wait_for_cleanup(void) {
    assert(pthread_mutex_lock(&lock) == 0);
    while (!entered) assert(pthread_cond_wait(&changed, &lock) == 0);
    assert(pthread_mutex_unlock(&lock) == 0);
}

void release_cleanup(void) {
    assert(pthread_mutex_lock(&lock) == 0);
    released = 1;
    assert(pthread_cond_signal(&changed) == 0);
    assert(pthread_mutex_unlock(&lock) == 0);
}
