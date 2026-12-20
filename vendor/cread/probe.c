#define _GNU_SOURCE
#include <kova_cread.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>

#define SPAN(s) {(const uint8_t *)(s), sizeof(s) - 1}

int main(void) {
    _Static_assert(KOVA_CREAD_ABI_VERSION == 1, "reader ABI changed");
    kova_cread_request request = {
        .abi_version = KOVA_CREAD_ABI_VERSION,
#if defined(__APPLE__)
        .target = SPAN("macos-arm64"),
#elif defined(__aarch64__)
        .target = SPAN("linux-arm64"),
#else
        .target = SPAN("linux-x86_64"),
#endif
        .path = SPAN("unit.h"),
    };
    kova_cread_buffer out;
    const uint32_t modes[] = {KOVA_CREAD_TABLE, KOVA_CREAD_TRACE, KOVA_CREAD_PROFILE};
    for (size_t i = 0; i < sizeof(modes) / sizeof(modes[0]); i++) {
        request.mode = modes[i];
        if (request.mode == KOVA_CREAD_PROFILE) assert(remove("unit.h") == 0);
        assert(kova_cread(&request, &out) == KOVA_CREAD_OK);
        assert(out.table_len <= out.len);
        if (request.mode == KOVA_CREAD_PROFILE) {
            assert(out.table_len == 0);
        } else {
            assert(out.table_len >= 4 && !memcmp(out.data, "KCR\1", 4));
            assert(memmem(out.data, out.table_len, "example_func", 12));
        }
        const uint8_t *receipt = out.data + out.table_len;
        size_t len = out.len - out.table_len;
        if (request.mode == KOVA_CREAD_TABLE) assert(len == 0);
        else assert(len >= 4 && !memcmp(receipt, "KCP\1", 4));
        if (request.mode == KOVA_CREAD_TRACE) assert(memmem(receipt, len, "nested.h", 8));
        kova_cread_free(&out);
        assert(!out.data && !out.len && !out.table_len);
        kova_cread_free(&out);
    }
    request.abi_version++;
    assert(kova_cread(&request, &out) == KOVA_CREAD_INVALID_REQUEST);
    assert(!out.data && !out.len && !out.table_len);
    puts("C reader: TABLE, TRACE, PROFILE, cleanup and ABI rejection passed");
}
