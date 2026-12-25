// What `lld-link` leaves to a C start-up file, for a program that has none (tools/build_windows.py). Kova's own linker makes
// these itself.
#include <stdint.h>
#include <windows.h>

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
