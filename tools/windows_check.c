// The program tools/build_windows.py links from the Windows archives, with what a runtime has to supply to them. On
// Windows it calls into each, prints a line a check and exits with the number that failed.
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>

// What the archives leave to the runtime, and the start of a program without a C start-up file.

int _fltused = 0x9875; // that a program uses floating point: only its name matters

// The C headers' own, over the calls the UCRT exports.
__declspec(dllimport) int _crt_atexit(void (*)(void));
__declspec(dllimport) int _configure_wide_argv(int);
__declspec(dllimport) void _set_app_type(int);
int fprintf(FILE *file, const char *format, ...) {
    va_list args;
    va_start(args, format);
    int n = __stdio_common_vfprintf(0, file, format, NULL, args);
    va_end(args);
    return n;
}

// A stack grows a page at a time, through a guard page: a frame over a page touches each in order. The frame's size is
// in rax, which stays, as does every other register.
__asm__(".text\n.globl __chkstk\n.p2align 4\n__chkstk:\n"
        "  pushq %rcx\n  pushq %rax\n  leaq 24(%rsp), %rcx\n  cmpq $0x1000, %rax\n  jb 2f\n"
        "1: subq $0x1000, %rcx\n  orl $0, (%rcx)\n  subq $0x1000, %rax\n  cmpq $0x1000, %rax\n  ja 1b\n"
        "2: subq %rax, %rcx\n  orl $0, (%rcx)\n  popq %rax\n  popq %rcx\n  ret\n");

#ifndef LINKER_GIVES_TLS
// Thread-local storage: the loader copies `.tls` for each thread, and calls the functions between `.CRT$XLA` and
// `.CRT$XLZ`, which the linker sorts by name, as threads start and end.
unsigned _tls_index;
__attribute__((section(".tls"))) char tls_start = 0;
__attribute__((section(".tls$ZZZ"))) char tls_end = 0;
__attribute__((section(".CRT$XLA"))) const PIMAGE_TLS_CALLBACK callbacks_start = 0;
__attribute__((section(".CRT$XLZ"))) const PIMAGE_TLS_CALLBACK callbacks_end = 0;
extern const IMAGE_TLS_DIRECTORY64 _tls_used;
const IMAGE_TLS_DIRECTORY64 _tls_used = {(uintptr_t)&tls_start, (uintptr_t)&tls_end, (uintptr_t)&_tls_index,
                                         (uintptr_t)(&callbacks_start + 1), 0, 0};
#endif

// The archives' functions.
void *kova__mi_malloc(size_t);
void kova__mi_free(void *);
size_t kova__mi_usable_size(const void *);
extern bool kova___mi_process_is_initialized;
size_t kova___mi_current_thread_count(void);
double kova_math_sin(double), kova_math_cos(double), kova_math_pow(double, double);
void kova_crypto_sha256(const uint8_t *, size_t, uint8_t *);
size_t kova_checksum_crc32c(uint32_t *, const uint8_t *, size_t);
bool kova__crypto_aes_gcm_cpu(void);
void kova_crypto_aes128gcm_expand(const uint8_t *, uint8_t *);
int32_t kova_crypto_aes128gcm_seal(const uint8_t *, const uint8_t *, const uint8_t *, size_t, const uint8_t *, size_t,
                                   uint8_t *);
int32_t kova_crypto_aes128gcm_open(const uint8_t *, const uint8_t *, const uint8_t *, size_t, const uint8_t *, size_t,
                                   uint8_t *);

static int failed;
#define CHECK(c) check(c, #c)
static void check(bool ok, const char *what) {
    fprintf(stdout, "%s %s\n", ok ? "ok  " : "FAIL", what);
    failed += !ok;
}

// Threads that free each other's blocks, with thread-local data, one of it aligned past a stack slot's 16 bytes.
enum { THREADS = 32, STEPS = 20000, SLOTS = 512 };
static _Thread_local int own = 41;
static _Thread_local _Alignas(64) char wide[64] = "template";
static void *volatile slots[SLOTS];
static volatile LONG started, wrong;

static uint32_t next(uint64_t *state) {
    *state = *state * 6364136223846793005u + 1442695040888963407u;
    return (uint32_t)(*state >> 33);
}

static void release(uint8_t *block) {
    if (block == NULL) return;
    size_t size;
    memcpy(&size, block, sizeof size);
    if (kova__mi_usable_size(block) < size || block[8] != (uint8_t)size || block[size - 1] != (uint8_t)size)
        InterlockedIncrement(&wrong);
    kova__mi_free(block);
}

static DWORD WINAPI worker(void *arg) {
    uint64_t state = (uintptr_t)arg;
    own += (int)state;
    if ((uintptr_t)wide % 64 != 0 || strcmp(wide, "template") != 0) InterlockedIncrement(&wrong);
    InterlockedIncrement(&started);
    for (int i = 0; i < STEPS; i++) {
        size_t size = 16 + next(&state) % (i % 100 == 0 ? 1 << 20 : 1024);
        uint8_t *block = kova__mi_malloc(size);
        if (block == NULL) {
            InterlockedIncrement(&wrong);
            continue;
        }
        memcpy(block, &size, sizeof size);
        block[8] = block[size - 1] = (uint8_t)size;
        release(InterlockedExchangePointer(&slots[next(&state) % SLOTS], block));
    }
    if (own != 41 + (int)(uintptr_t)arg) InterlockedIncrement(&wrong);
    return 0;
}

static void check_heap(void) {
    CHECK(kova___mi_process_is_initialized); // by the first callback, before any code of the program
    kova__mi_free(kova__mi_malloc(1));
    CHECK(kova___mi_current_thread_count() == 1);
    for (int round = 0; round < 3; round++) {
        HANDLE threads[THREADS];
        for (int i = 0; i < THREADS; i++) threads[i] = CreateThread(NULL, 0, worker, (void *)(uintptr_t)(i + 1), 0, NULL);
        WaitForMultipleObjects(THREADS, threads, TRUE, INFINITE);
        for (int i = 0; i < THREADS; i++) CloseHandle(threads[i]);
    }
    CHECK(started == 3 * THREADS && wrong == 0 && own == 41);
    CHECK(kova___mi_current_thread_count() == 1); // the second callback gave each thread's heap back
    for (int i = 0; i < SLOTS; i++) release(slots[i]);
    CHECK(wrong == 0);
}

static void check_std(int argc) {
    CHECK(kova_math_sin(1) == 0.8414709848078965 && kova_math_cos(1) == 0.5403023058681398);
    CHECK(kova_math_pow(2, 0.5) == 1.4142135623730951);
    uint8_t digest[32];
    kova_crypto_sha256((const uint8_t *)"abc", 3, digest);
    CHECK(memcmp(digest, "\xba\x78\x16\xbf\x8f\x01\xcf\xea", 8) == 0);
    uint32_t crc = 0xffffffff;
    size_t done = kova_checksum_crc32c(&crc, (const uint8_t *)"123456789", 9);
    CHECK(done == 9 && ~crc == 0xe3069283); // 9: by the CPU's instruction, not left to the caller's tables

    // GCM's test case 2, a zero key, nonce and block, in the assembly: a CPU of any runner has its instructions.
    // The six values live across it, in registers a function must leave alone on Windows but not elsewhere.
    static uint8_t key[1024], zero[1000], sealed[1016], opened[1000];
    double a = argc * 1.5, b = argc * 2.5, c = argc * 3.5, d = argc * 4.5, e = argc * 5.5, f = argc * 6.5;
    __asm__("" : "+x"(a), "+x"(b), "+x"(c), "+x"(d), "+x"(e), "+x"(f));
    kova_crypto_aes128gcm_expand(zero, key);
    int32_t status = kova_crypto_aes128gcm_seal(key, zero, zero, 0, zero, 16, sealed);
    CHECK(kova__crypto_aes_gcm_cpu());
    CHECK(status == 0 && memcmp(sealed, "\x03\x88\xda\xce", 4) == 0 && memcmp(sealed + 16, "\xab\x6e\x47\xd4", 4) == 0);
    status = kova_crypto_aes128gcm_seal(key, zero, zero, 20, zero, sizeof zero, sealed);
    memset(opened, 1, sizeof opened);
    status |= kova_crypto_aes128gcm_open(key, zero, zero, 20, sealed, sizeof sealed, opened);
    CHECK(status == 0 && memcmp(opened, zero, sizeof zero) == 0);
    sealed[500] ^= 1;
    CHECK(kova_crypto_aes128gcm_open(key, zero, zero, 20, sealed, sizeof sealed, opened) != 0);
    __asm__("" : "+x"(a), "+x"(b), "+x"(c), "+x"(d), "+x"(e), "+x"(f));
    CHECK(a + b + c + d + e + f == argc * 24.0);
}

__attribute__((noinline)) static int big_frame(int i) {
    volatile char frame[20000];
    frame[i] = 1;
    frame[19999 - i] = 2;
    return frame[i] + frame[19999 - i];
}
static int (*const volatile through_a_pointer)(int) = big_frame; // which the loader moves with the image

__attribute__((noinline)) static int depth(int n, void **frames) {
    volatile int below = n == 0 ? CaptureStackBackTrace(0, 32, frames, NULL) : depth(n - 1, frames);
    return below;
}

static LONG CALLBACK skip_fault(EXCEPTION_POINTERS *fault) {
    if (fault->ExceptionRecord->ExceptionCode != EXCEPTION_ACCESS_VIOLATION) return EXCEPTION_CONTINUE_SEARCH;
    fault->ContextRecord->Rip += 2; // the size of `movl (%rax), %ecx`
    return EXCEPTION_CONTINUE_EXECUTION;
}

static void check_image(void) {
    CHECK(through_a_pointer(5) == 3);
    void *frames[32];
    int outer = depth(0, frames), inner = depth(10, frames);
    CHECK(outer > 0 && inner == outer + 10);
    DWORD64 base = 0;
    CHECK(RtlLookupFunctionEntry((uintptr_t)kova_crypto_sha256, &base, NULL) != NULL);
    CHECK(base == (uintptr_t)GetModuleHandleW(NULL));
    AddVectoredExceptionHandler(1, skip_fault);
    __asm__ volatile("xorl %%eax, %%eax\n movl (%%rax), %%ecx" ::: "rax", "rcx");
    CHECK(true); // back from a fault
    CHECK(getenv("SystemRoot") != NULL);
}

// An argument no ANSI code page holds, whole: read as UTF-16, never by a narrow `main`.
static const wchar_t ARGUMENT[] = L"gr\"\u00fc\u00df \u65e5\u672c";

static void check_arguments(void) {
    wchar_t path[MAX_PATH], line[] = L"check \"gr\\\"\u00fc\u00df \u65e5\u672c\"";
    GetModuleFileNameW(NULL, path, MAX_PATH);
    STARTUPINFOW start = {.cb = sizeof start};
    PROCESS_INFORMATION child;
    DWORD status = 1;
    if (CreateProcessW(path, line, NULL, NULL, FALSE, 0, NULL, NULL, &start, &child)) {
        WaitForSingleObject(child.hProcess, INFINITE);
        GetExitCodeProcess(child.hProcess, &status);
    }
    CHECK(status == 77);
}

static void at_exit(void) {
    fprintf(stdout, "failures: %d\n", failed);
}

void kova_entry(void) {
    _set_app_type(1);        // a console program: the C library reports to stderr
    _configure_wide_argv(1); // C's splitting of the command line, with no wildcards
    if (*__p___argc() == 2) exit(wcscmp((*__p___wargv())[1], ARGUMENT) == 0 ? 77 : 1);
    _crt_atexit(at_exit);
    check_heap();
    check_std(*__p___argc());
    check_image();
    check_arguments();
    exit(failed);
}
