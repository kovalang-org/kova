// Borrow the runtime's C layouts and inline helpers. The assembly names
// resolve calls to shared entries in the archive, not to the test's
// private prelude copy.
#define KOVA_INTERNAL_IO_AUTO 1
#define KOVA_RT static
#define KOVA_RT_INLINE KOVA_FN
#define KOVA_RT_STATE KOVA_STATE
#define KOVA_RT_COLD KOVA_COLD
#include "runtime/prelude.h"
#ifdef KOVA_TRACE
#include "runtime/core/trace.h"
#endif

#define ENTRY(fn) extern __typeof__(kova_##fn) rt_##fn __asm__("kova_" #fn)
#define SITE "standin.kova:1:1"
#define TEXT(s) ((kova_string){(const uint8_t *)(s), sizeof(s) - 1, 0})

ENTRY(start);
