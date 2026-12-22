#include "kova_cread.h"
#include <stdio.h>
#include <string.h>

// Ask only for the host profile, without opening a header or reading a table.
int main(int argc, char **argv) {
    if (argc != 2) return 2;
    const kova_cread_env env = {0};
    const kova_cread_request request = {
        .abi_version = KOVA_CREAD_ABI_VERSION,
        .mode = KOVA_CREAD_PROFILE,
        .target = {(const uint8_t *)argv[1], strlen(argv[1])},
        .path = {(const uint8_t *)"input/c.h", 9},
        .env = &env,
    };
    kova_cread_buffer out = {0};
    if (kova_cread(&request, &out) != KOVA_CREAD_OK) return 1;
    int failed = out.table_len || fwrite(out.data, 1, out.len, stdout) != out.len;
    kova_cread_free(&out);
    return failed;
}
