// Compiled and run by system_cc.test.kova. Not part of std or a program's link.
#include "c.h"
#include "monocypher/monocypher.h"
#include <assert.h>
#include <stdlib.h>
#include <string.h>

static void rfc9106(void)
{
    // RFC 9106 §5.3: the storage API doesn't expose secret or associated data.
    const uint8_t expected[32] = {
        0x0d, 0x64, 0x0d, 0xf5, 0x8d, 0x78, 0x76, 0x6c, 0x08, 0xc0, 0x37, 0xa3, 0x4a, 0x8b, 0x53, 0xc9,
        0xd0, 0x1e, 0xf0, 0x45, 0x2d, 0x75, 0xb6, 0x5e, 0xb5, 0x25, 0x20, 0xe9, 0x6b, 0x01, 0xe6, 0x59,
    };
    uint8_t pw[32], salt[16], secret[8], ad[12], tag[32];
    uint64_t scratch[32 * 128];
    memset(pw, 1, sizeof(pw));
    memset(salt, 2, sizeof(salt));
    memset(secret, 3, sizeof(secret));
    memset(ad, 4, sizeof(ad));
    crypto_argon2(tag, sizeof(tag), scratch,
                  (crypto_argon2_config){CRYPTO_ARGON2_ID, 32, 3, 4},
                  (crypto_argon2_inputs){pw, salt, sizeof(pw), sizeof(salt)},
                  (crypto_argon2_extras){secret, ad, sizeof(secret), sizeof(ad)});
    assert(memcmp(tag, expected, sizeof(tag)) == 0);
    for (size_t i = 0; i < sizeof(scratch) / sizeof(scratch[0]); ++i) assert(scratch[i] == 0);
}

// Check both refusal before allocation and the path where a valid request can't allocate.
// For successful glue calls, observe scratch immediately before free and tag after wiping.
static unsigned allocs, frees, tag_wipes;
static int fail_alloc;
static void *scratch_ptr;
void *__real_malloc(size_t len);
void __real_free(void *p);
void __real_crypto_wipe(void *p, size_t len);

void *__wrap_malloc(size_t len)
{
    ++allocs;
    assert(len == 35 * 1024);
    if (fail_alloc) return NULL;
    scratch_ptr = __real_malloc(len);
    assert(scratch_ptr != NULL);
    memset(scratch_ptr, 0xa5, len);
    return scratch_ptr;
}

void __wrap_free(void *p)
{
    ++frees;
    assert(p == scratch_ptr);
    const uint8_t *bytes = p;
    for (size_t i = 0; i < 32 * 1024; ++i) assert(bytes[i] == 0);
    for (size_t i = 32 * 1024; i < 35 * 1024; ++i) assert(bytes[i] == 0xa5);
    __real_free(p);
}

void __wrap_crypto_wipe(void *p, size_t len)
{
    assert(len == 32); // Only glue's cross-object calls are wrapped.
    __real_crypto_wipe(p, len);
    for (size_t i = 0; i < len; ++i) assert(((uint8_t *)p)[i] == 0);
    ++tag_wipes;
}

int main(void)
{
    rfc9106();
    const uint8_t pw[] = {'k', 'o', 0, 'v', 'a'};
    const uint8_t salt[] = "0123456789abcdef";
    uint8_t tag[32];
    assert(kova_password_kdf_derive(pw, sizeof(pw), salt, 16, 262144, 4, 4, tag) == KOVA_PASSWORD_KDF_BAD_PROFILE);
    assert(kova_password_kdf_derive(pw, sizeof(pw), salt, 16, UINT64_MAX, 3, 4, tag) == KOVA_PASSWORD_KDF_BAD_PROFILE);
    assert(kova_password_kdf_derive(pw, 1048577, salt, 16, 35, 2, 4, tag) == KOVA_PASSWORD_KDF_TOO_LONG);
    assert(allocs == 0);
    fail_alloc = 1;
    assert(kova_password_kdf_derive(pw, sizeof(pw), salt, 16, 35, 2, 4, tag) == KOVA_PASSWORD_KDF_NO_SCRATCH);
    assert(kova_password_kdf_verify(pw, sizeof(pw), salt, 16, 35, 2, 4, tag) == KOVA_PASSWORD_KDF_NO_SCRATCH);
    assert(allocs == 2 && frees == 0 && tag_wipes == 0);
    fail_alloc = 0;
    assert(kova_password_kdf_derive(pw, sizeof(pw), salt, 16, 35, 2, 4, tag) == KOVA_PASSWORD_KDF_OK);
    assert(kova_password_kdf_verify(pw, sizeof(pw), salt, 16, 35, 2, 4, tag) == KOVA_PASSWORD_KDF_OK);
    tag[31] ^= 1;
    assert(kova_password_kdf_verify(pw, sizeof(pw), salt, 16, 35, 2, 4, tag) == KOVA_PASSWORD_KDF_MISMATCH);
    kova_password_kdf_wipe_tag(tag);
    assert(allocs == 5 && frees == 3 && tag_wipes == 3);
    return 0;
}
