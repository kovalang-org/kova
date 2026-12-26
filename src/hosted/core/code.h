// The code of what is loaded: written into the image's memory, and found again by address.
#include <string.h>

void kovac_hosted_write(uint64_t at, const uint8_t *bytes, size_t bytes_len) {
    memcpy((void *)(uintptr_t)at, bytes, bytes_len);
}

// The executable segments (start, size) of the objects imports bound to: all of an object's or
// none.
static uint64_t kovac_hosted_code[32][2];
static size_t kovac_hosted_code_len;

// Makes room for an object's `count` executable segments; false when they never fit.
static bool kovac_hosted_room(size_t count) {
    if (count > 32) return false;
    if (32 - kovac_hosted_code_len < count) kovac_hosted_code_len = 0;
    return true;
}

bool kovac_hosted_in_code(uint64_t address) {
    for (size_t i = 0; i < kovac_hosted_code_len; i++)
        if (address - kovac_hosted_code[i][0] < kovac_hosted_code[i][1]) return true;
    return kovac_hosted_find_code(address);
}
