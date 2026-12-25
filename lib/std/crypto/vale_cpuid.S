#if defined(__x86_64__) && defined(__linux__)
.file "vale_cpuid.S"
#include "hacl/cpuid-x86_64-linux.S"
/* Under `-fcf-protection` (`__CET__`), the note that marks this object IBT- and
 * shadow-stack-ready, which the C's objects carry: an object without it unmarks the
 * program that links it. Vale's functions are called directly from C, jump only to their
 * own labels and return as called, so they need no `endbr64`. */
#if defined(__CET__)
#include <cet.h>
#endif
#elif defined(__x86_64__) && defined(_WIN32)
/* Vale's own output for the Windows calling convention. */
#include "hacl/cpuid-x86_64-mingw.S"
#elif defined(__ELF__)
/* An ELF object with no note asks for an executable stack. */
.section .note.GNU-stack,"",%progbits
#endif
