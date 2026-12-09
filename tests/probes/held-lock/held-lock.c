/* Build as an LD_PRELOAD DSO; exercise kova_start with a lock held across
 * launch. A fresh exec starts its own holder, which can release the lock. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <unistd.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_int ready, release;
static __sighandler_t (*real_signal)(int, __sighandler_t);

static void *holder(void *unused) {
    (void)unused;
    pthread_mutex_lock(&lock);
    atomic_store(&ready, 1);
    while (!atomic_load(&release)) usleep(1000);
    pthread_mutex_unlock(&lock);
    return NULL;
}

__attribute__((constructor)) static void init(void) {
    real_signal = dlsym(RTLD_NEXT, "signal");
    pthread_t thread;
    if (!real_signal || pthread_create(&thread, NULL, holder, NULL)) _exit(98);
    pthread_detach(thread);
    while (!atomic_load(&ready)) usleep(1000);
}

__sighandler_t signal(int number, __sighandler_t handler) {
    if (number == SIGPIPE && handler == SIG_IGN) {
        atomic_store(&release, 1);
        pthread_mutex_lock(&lock);
        pthread_mutex_unlock(&lock);
    }
    return real_signal(number, handler);
}
