#include "c.h"

#include <dlfcn.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#endif

const char *pilot_target(void) {
#if defined(__APPLE__) && defined(__aarch64__)
    return "macos-arm64";
#elif defined(__linux__) && defined(__aarch64__)
    return "linux-arm64";
#elif defined(__linux__) && defined(__x86_64__)
    return "linux-x86_64";
#else
#error Unsupported ship fixture target
#endif
}

// A local leaf returning 42. Exercise the executable mapping and the loader separately:
// resolving a symbol and calling it does not require a writable code page.
static int mapped_leaf(void) {
#if defined(__aarch64__)
    const uint32_t code[] = {0x52800540, 0xd65f03c0}; // mov w0, #42; ret
#else
    const uint8_t code[] = {0xb8, 42, 0, 0, 0, 0xc3}; // mov eax, 42; ret
#endif
    const size_t page = (size_t)getpagesize();
#ifdef __APPLE__
    void *p = mmap(NULL, page, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
#else
    void *p = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
#endif
    if (p == MAP_FAILED) abort();
#ifdef __APPLE__
    pthread_jit_write_protect_np(0);
#endif
    __builtin_memcpy(p, code, sizeof code);
#ifdef __APPLE__
    sys_icache_invalidate(p, sizeof code);
    pthread_jit_write_protect_np(1);
#else
    __builtin___clear_cache(p, (char *)p + sizeof code);
    if (mprotect(p, page, PROT_READ | PROT_EXEC)) abort();
#endif
    const int result = ((int (*)(void))p)();
    if (munmap(p, page)) abort();
    return result;
}

int pilot_load(int (*callback)(int), int value) {
    void *handle = dlopen(NULL, RTLD_NOW);
    if (!handle) abort();
    int (*absolute)(int) = (int (*)(int))dlsym(handle, "abs");
    if (!absolute) abort();
    int result = callback(absolute(value) + mapped_leaf());
    if (dlclose(handle)) abort();
    return result;
}

void pilot_fault(const uint8_t *stale) {
    (void)*(const volatile uint8_t *)stale;
}
