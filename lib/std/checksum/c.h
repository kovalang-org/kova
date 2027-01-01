// The CRC functions use the CPU's own instructions where it has them. Each takes
// the CRC's register as it stands (not inverted), folds into it as many of the `n` bytes at `p`
// as the instructions take, from the start, and returns how many: all of them, or none on a CPU
// without the instructions, or, for CRC-32 on x86-64, whole 16-byte blocks.
// The caller folds the rest by table. Nothing is kept between calls but what the CPU has, found
// once a process.
#include <stddef.h>
#include <stdint.h>

// CRC-32C (Castagnoli): x86-64's SSE4.2 `crc32`, ARMv8's CRC32 `crc32c*`.
size_t kova_checksum_crc32c(uint32_t *crc, const uint8_t *p, size_t n);

// CRC-32 (IEEE): x86-64's PCLMULQDQ, folding 64 bytes a step, then 16; ARMv8's CRC32 `crc32*`.
size_t kova_checksum_crc32(uint32_t *crc, const uint8_t *p, size_t n);

// Adler-32 (RFC 1950), at most 64 KiB per call.
uint32_t kova_checksum_adler32(uint32_t state, const uint8_t *p, size_t n);
