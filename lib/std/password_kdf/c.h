#include <stddef.h>
#include <stdint.h>

#define KOVA_PASSWORD_KDF_OK 0
#define KOVA_PASSWORD_KDF_MISMATCH 1
#define KOVA_PASSWORD_KDF_BAD_PROFILE 2
#define KOVA_PASSWORD_KDF_TOO_LONG 3
#define KOVA_PASSWORD_KDF_NO_SCRATCH 4

// The caller supplies exactly 32 bytes for each tag pointer. m is in KiB.
int kova_password_kdf_derive(const uint8_t *pw, size_t pw_len, const uint8_t *salt,
                             size_t salt_len, uint64_t m, uint64_t t, uint64_t p, uint8_t *tag);
int kova_password_kdf_verify(const uint8_t *pw, size_t pw_len, const uint8_t *salt,
                             size_t salt_len, uint64_t m, uint64_t t, uint64_t p, const uint8_t *tag);
void kova_password_kdf_wipe_tag(uint8_t *tag);
