// Link-only NSS gate. The fixture names never go to the host resolver;
// localhost and numeric addresses do, unchanged.
#include <assert.h>
#include <netdb.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static bool running, released, freed;
static struct addrinfo *result;

int __real_getaddrinfo(const char *, const char *, const struct addrinfo *, struct addrinfo **);
void __real_freeaddrinfo(struct addrinfo *);

static void mark(const char *line) {
    puts(line);
    fflush(stdout);
}

int __wrap_getaddrinfo(const char *host, const char *service, const struct addrinfo *hints, struct addrinfo **out) {
    if (strstr(host, ".fixture") == NULL) return __real_getaddrinfo(host, service, hints, out);
    if (hints->ai_flags & AI_NUMERICHOST) {
        mark(host);
        return EAI_NONAME;
    }
    assert(strcmp(host, "hold.fixture") == 0);
    // Read the copied job inputs after the HTTP handler and its stack are gone.
    pthread_mutex_lock(&lock);
    assert(!running);
    running = true;
    mark("native hold");
    while (!released) pthread_cond_wait(&changed, &lock);
    assert(strcmp(host, "hold.fixture") == 0);
    struct addrinfo numeric = *hints;
    numeric.ai_flags |= AI_NUMERICHOST;
    const int err = __real_getaddrinfo("127.0.0.1", service, &numeric, out);
    assert(err == 0);
    result = *out;
    pthread_mutex_unlock(&lock);
    return err;
}

void __wrap_freeaddrinfo(struct addrinfo *p) {
    pthread_mutex_lock(&lock);
    if (p == result && p != NULL) {
        assert(!freed);
        freed = true;
        pthread_cond_signal(&changed);
    }
    __real_freeaddrinfo(p);
    pthread_mutex_unlock(&lock);
}

void release_lookup(void) {
    pthread_mutex_lock(&lock);
    if (running) {
        mark("drained before NSS");
        released = true;
        pthread_cond_signal(&changed);
        while (!freed) pthread_cond_wait(&changed, &lock);
    }
    pthread_mutex_unlock(&lock);
}
