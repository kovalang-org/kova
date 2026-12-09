#include <stdint.h>
#include <stdlib.h>

void *thing_new(uint64_t n);
void thing_free(void *t);
void *token_new(void);
void token_free(void *t);

// Deliberately leave a libc block live in every child. Only the Kova handle
// belongs to the checking heap.
static void *volatile libc_block;
static void *ctor_handle;
static void free_ctor_handle(void) {
    if (ctor_handle) thing_free(ctor_handle);
    ctor_handle = NULL;
}

__attribute__((constructor)) static void init(void) {
    libc_block = malloc(32);
    if (!libc_block) abort();
    ctor_handle = thing_new(3);
    // In the atexit run, this frees the handle too late for the entry-return check.
    if (atexit(free_ctor_handle) != 0) abort();
}

void probe_finish(void) {
    if (!ctor_handle) abort();
    const char *mode = getenv("KOVA_PROBE_CTOR");
    if (mode && mode[0] == 'f') free_ctor_handle();
}

void probe_leak(void) {
    free_ctor_handle();
    thing_new(1);
}

void probe_double_free(void) {
    void *t = thing_new(2);
    thing_free(t);
    thing_free(t);
}

void probe_double_free_token(void) {
    void *t = token_new();
    token_free(t);
    token_free(t);
}

void probe_non_block(void) { token_free((void *)(uintptr_t)4096); }
