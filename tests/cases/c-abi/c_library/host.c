// Calls the library of this case through crclib.h, linked as the header says.
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "crclib.h"

// A name `vendor/crc.c` defines too: the library keeps its own local, so the two don't meet.
uint32_t crc8_update(uint32_t crc, uint32_t byte) {
    return crc + byte;
}

int main(void) {
    const char *text = "123456789";
    printf("crc8: %#x\n", crclib_crc8((const uint8_t *)text, strlen(text)));
    printf("crc32 of \"abcd\": %#x\n", crclib_crc32_word(0x64636261));
    printf("the host's own crc8_update: %u\n", crc8_update(1, 2));
    return 0;
}
