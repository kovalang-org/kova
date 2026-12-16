#include "src/kova_cread.h"
#include "src/kstash.h"

const char *pilot_target(void);
typedef struct pilot_code pilot_code;
typedef struct pilot_library pilot_library;

// Open returns NULL or one owned handle. Close takes a live handle exactly
// once; a nonzero result is fatal, not a request to retry.
// Code open copies one complete int(void) leaf; on macOS enter in JIT execute
// mode and leave in that mode.
pilot_code *pilot_code_open(const uint8_t *bytes, size_t len);
int pilot_code_close(pilot_code *code);
pilot_library *pilot_library_open(void);
int pilot_library_close(pilot_library *library);
// Borrows both live handles. The caller supplies a symbol of type int(int)
// that can take value, a synchronous callback and a writable out. Neither
// the callback nor out is retained. Returns 0 on success or 1 on a lookup
// miss, leaving out untouched. The two results must sum to a representable int.
int pilot_call(pilot_code *code, pilot_library *library, const char *symbol,
               int (*callback)(int), int value, int *out);

// Forks and reaps its own child. The process must not auto-reap children or
// let another waiter claim this child. Returns 0 for a clean exit, 1 for
// death by SIGUSR1, and -1 for a setup or wait failure.
int pilot_fork_signal(int fatal);
void pilot_fault(const uint8_t *stale);
