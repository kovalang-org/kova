#include "c.h"

#include <assert.h>
#include <pthread.h>

static _Thread_local int thread_stamp;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ready = PTHREAD_COND_INITIALIZER;
static unsigned permits;

void remember_thread(int stamp) {
    thread_stamp = stamp;
}

double wait_for_peer(int stamp, double value, double (*check)(double)) {
    assert(thread_stamp == stamp);
    pthread_mutex_lock(&lock);
    while (permits == 0) pthread_cond_wait(&ready, &lock);
    --permits;
    pthread_mutex_unlock(&lock);
    const double result = check(value);
    assert(thread_stamp == stamp);
    return result;
}

void release_peer(void) {
    pthread_mutex_lock(&lock);
    ++permits;
    pthread_cond_signal(&ready);
    pthread_mutex_unlock(&lock);
}
