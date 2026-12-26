#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
// AddressSanitizer warns of each switch of stacks, with the process's id.
#if defined(__linux__) && !__has_feature(address_sanitizer)
#define SWITCHES
#include <ucontext.h>
#endif

#ifdef _WIN32
#include <windows.h>
#endif
#include "stack_room.h"

// Enough of a thread's stack for its own frames and the first of the call's.
static void *roomy(void *arg) {
    (void)arg;
    assert(!stack_room_is_low());
    assert(stack_room_descend() > 100);
    assert(!stack_room_is_low());
    assert(stack_room_descend_in_task() > 100);
    return NULL;
}

// Less than 256 KiB in all: low from the start, but not in a task.
static void *small(void *arg) {
    (void)arg;
    assert(stack_room_is_low());
    assert(stack_room_descend_in_task() > 100);
    assert(stack_room_is_low());
    return NULL;
}

#ifdef _WIN32
static DWORD WINAPI run_here(void *arg) {
    void *(*body)(void *) = *(void *(**)(void *))arg;
    body(NULL);
    return 0;
}
#endif

static void run(void *(*body)(void *), size_t size, void *memory) {
#ifdef _WIN32
    (void)memory;
    HANDLE thread = CreateThread(NULL, size, run_here, &body, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
    assert(thread && WaitForSingleObject(thread, INFINITE) == WAIT_OBJECT_0);
    CloseHandle(thread);
#else
    pthread_attr_t attr;
    pthread_t thread;
    assert(pthread_attr_init(&attr) == 0);
    assert((memory != NULL ? pthread_attr_setstack(&attr, memory, size) : pthread_attr_setstacksize(&attr, size)) == 0);
    assert(pthread_create(&thread, &attr, body, NULL) == 0);
    assert(pthread_attr_destroy(&attr) == 0);
    assert(pthread_join(thread, NULL) == 0);
#endif
}

#ifdef SWITCHES
static ucontext_t host, other;

static void switched(void) {
    assert(stack_room_is_low());
}
#endif

int main(void) {
    roomy(NULL);
    puts("the first thread");
    run(roomy, (size_t)8 << 20, NULL);
    run(roomy, (size_t)1 << 20, NULL);
    run(small, (size_t)192 << 10, NULL);
    run(roomy, (size_t)1 << 20, NULL);
    puts("threads of 8 MiB, 1 MiB and 192 KiB");
#ifndef _WIN32
    void *memory;
    assert(posix_memalign(&memory, 65536, (size_t)2 << 20) == 0);
    run(roomy, (size_t)2 << 20, memory);
    puts("a stack the host allocated");
#ifdef SWITCHES
    // The system knows no end of a stack that C switched to, here the memory of the thread's above.
    assert(getcontext(&other) == 0);
    other.uc_stack.ss_sp = memory;
    other.uc_stack.ss_size = (size_t)2 << 20;
    other.uc_link = &host;
    makecontext(&other, switched, 0);
    assert(swapcontext(&host, &other) == 0);
    assert(!stack_room_is_low());
#endif
    puts("a stack that C switched to is low");
    free(memory);
#endif
    return 0;
}
