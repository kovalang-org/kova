#include "c.h"
#include "monocypher/monocypher.h"
#include <stdlib.h>

int kova_password_kdf_derive(const uint8_t *pw, size_t pw_len, const uint8_t *salt,
                             size_t salt_len, uint64_t m, uint64_t t, uint64_t p, uint8_t *tag)
{
    if (pw_len > 1024 * 1024) return KOVA_PASSWORD_KDF_TOO_LONG;
    if (salt_len < 8 || salt_len > 48 || p < 1 || p > 8 || t < 1 || t > 6 ||
        m < 8 * p || m > 262144 || m * t > 786432) return KOVA_PASSWORD_KDF_BAD_PROFILE;

    // malloc aligns for Monocypher's uint64_t blocks. Pass the original m;
    // Monocypher hashes it into H0, rounds the used blocks down and wipes them.
    void *scratch = malloc((size_t)m * 1024);
    if (scratch == NULL) return KOVA_PASSWORD_KDF_NO_SCRATCH;
    crypto_argon2(tag, 32, scratch,
                  (crypto_argon2_config){CRYPTO_ARGON2_ID, (uint32_t)m, (uint32_t)t, (uint32_t)p},
                  (crypto_argon2_inputs){pw, salt, (uint32_t)pw_len, (uint32_t)salt_len},
                  crypto_argon2_no_extras);
    free(scratch);
    return KOVA_PASSWORD_KDF_OK;
}

int kova_password_kdf_verify(const uint8_t *pw, size_t pw_len, const uint8_t *salt,
                             size_t salt_len, uint64_t m, uint64_t t, uint64_t p, const uint8_t *tag)
{
    uint8_t actual[32];
    int status = kova_password_kdf_derive(pw, pw_len, salt, salt_len, m, t, p, actual);
    if (status != KOVA_PASSWORD_KDF_OK) return status;
    int mismatch = crypto_verify32(actual, tag);
    crypto_wipe(actual, sizeof(actual));
    return mismatch ? KOVA_PASSWORD_KDF_MISMATCH : KOVA_PASSWORD_KDF_OK;
}

void kova_password_kdf_wipe_tag(uint8_t *tag)
{
    crypto_wipe(tag, 32);
}
