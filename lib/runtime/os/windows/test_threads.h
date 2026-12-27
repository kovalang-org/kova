// What the runtime's tests use of pthreads, for Windows (`KOVA_TEST_THREADS`): threads of the C library's, and
// thread-locals whose destructor a thread's end calls.
#include <process.h>

typedef HANDLE pthread_t;
typedef DWORD pthread_key_t;

struct test_thread {
    void *(*run)(void *);
    void *arg;
};

static unsigned __stdcall test_thread_run(void *p) {
    const struct test_thread t = *(struct test_thread *)p;
    HeapFree(GetProcessHeap(), 0, p);
    t.run(t.arg);
    return 0;
}

static int pthread_create(pthread_t *id, const void *attributes, void *(*run)(void *), void *arg) {
    (void)attributes;
    // From Windows' heap: one of the checking heap's would count as the test's own.
    struct test_thread *t = HeapAlloc(GetProcessHeap(), 0, sizeof *t);
    *t = (struct test_thread){run, arg};
    *id = (HANDLE)_beginthreadex(NULL, 0, test_thread_run, t, 0, NULL);
    return *id == NULL;
}

static int pthread_join(pthread_t id, void **result) {
    (void)result;
    return WaitForSingleObject(id, INFINITE) != WAIT_OBJECT_0 || !CloseHandle(id);
}

static int pthread_key_create(pthread_key_t *key, void (*last)(void *)) {
    *key = FlsAlloc((PFLS_CALLBACK_FUNCTION)last);
    return *key == FLS_OUT_OF_INDEXES;
}

static int pthread_key_delete(pthread_key_t key) {
    return !FlsFree(key);
}

static int pthread_setspecific(pthread_key_t key, void *value) {
    return !FlsSetValue(key, value);
}

// Whether the thread has nothing set aside for a fault's handler, as one of the host's.
static bool kova_alt_none(void) {
    ULONG room = 0;
    return SetThreadStackGuarantee(&room) && room == 0;
}
