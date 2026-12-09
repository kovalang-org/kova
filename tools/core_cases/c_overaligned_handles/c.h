#include <stdbool.h>
#include <stdint.h>

// C records aligned past what malloc gives.
struct __attribute__((aligned(64))) w64 { uint64_t n; uint8_t tag; };
struct __attribute__((aligned(8192))) wpage { uint64_t n; };

// Sets `n` through the address Kova gives; false if it is off the record's alignment.
bool w64_fill(struct w64 *p, uint64_t n);
bool wpage_fill(struct wpage *p, uint64_t n);
