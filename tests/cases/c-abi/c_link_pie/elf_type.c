#include <elf.h>

#include "c.h"

// The linker defines `__ehdr_start` at the ELF header of the file it writes, which the first
// loaded segment maps.
extern const Elf64_Ehdr __ehdr_start __attribute__((visibility("hidden")));

int elf_type(void) {
    return __ehdr_start.e_type;
}
