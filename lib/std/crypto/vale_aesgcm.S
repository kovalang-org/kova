#if defined(__x86_64__) && defined(__linux__)
.file "vale_aesgcm.S"
#define text section .text.kova_aesgcm,"ax",@progbits
#include "hacl/aesgcm-x86_64-linux.S"
#undef text
/* Under `-fcf-protection` (`__CET__`), the note that marks this object IBT- and
 * shadow-stack-ready, which the C's objects carry: an object without it unmarks the
 * program that links it. Vale's functions are called directly from C, jump only to their
 * own labels and return as called, so they need no `endbr64`. */
#if defined(__CET__)
#include <cet.h>
#endif
#elif defined(__x86_64__) && defined(_WIN32)
/* Vale's own output for the Windows calling convention. It has no unwind tables: a trace from a fault inside is wrong. */
#include "hacl/aesgcm-x86_64-mingw.S"
#elif defined(__ELF__)
/* An ELF object with no note asks for an executable stack. */
.section .note.GNU-stack,"",%progbits
#endif
