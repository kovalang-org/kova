#include <Kova_first/Kova_first.h>
#include <Kova_second/Kova_second.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "failed: %s\n", #x); abort(); } } while (0)
static void handler(int sig) { (void)sig; }
static int32_t nested(void) { return second_nested(first_number); }

static void *worker(void *small) {
    CHECK(first_low() == !!small && second_low() == !!small);
    for (int i = 0; i < 8; ++i) {
        CHECK(first_nested(nested) == 54);
        CHECK(first_work() == 1999 && second_work() == 1999);
    }
    return small;
}

int main(void) {
    struct sigaction before = {.sa_handler = handler}, after;
    int signals[] = {SIGUSR1, SIGSEGV, SIGBUS, SIGPIPE};
    for (int i = 0; i < 4; ++i) CHECK(!sigaction(signals[i], &before, NULL));
    stack_t alt = {.ss_sp = malloc(SIGSTKSZ), .ss_size = SIGSTKSZ}, seen;
    CHECK(!sigaltstack(&alt, NULL));
    pthread_t threads[2];
    pthread_attr_t attr;
    CHECK(!pthread_attr_init(&attr));
    for (int i = 0; i < 2; ++i) {
        CHECK(!pthread_attr_setstacksize(&attr, i ? 128*1024 : 1024*1024));
        CHECK(!pthread_create(&threads[i], &attr, worker, i ? &attr : NULL));
    }
    worker(NULL);
    for (int i = 0; i < 2; ++i) CHECK(!pthread_join(threads[i], NULL));
    for (int i = 0; i < 4; ++i) {
        CHECK(!sigaction(signals[i], NULL, &after));
        CHECK(after.sa_handler == handler);
    }
    CHECK(!sigaltstack(NULL, &seen));
    CHECK(seen.ss_sp == alt.ss_sp && seen.ss_size == alt.ss_size && seen.ss_flags == 0);
    puts("two libraries: nested, concurrent, stacks, tasks and signals passed");
}
