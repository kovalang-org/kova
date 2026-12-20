/* HACL*'s verified Vale assembly: AES-GCM, SHA-256 and the CPUID checks used during initialization.
 * Built on x86-64 Linux; on other targets this file contributes no routines. */
#if defined(__x86_64__) && defined(__linux__)
/* Without a file symbol, the linker uses the random cache object name. */
.file "vale.S"
/* The system link joins std objects with ld -r. Give each cipher or hash
 * its own .text section so using SHA-256 doesn't retain AES-GCM or vice versa.
 * Each generated file starts with .text; only that directive uses this token. */
#define text section .text.kova_aesgcm,"ax",@progbits
#include "hacl/aesgcm-x86_64-linux.S"
#undef text
#include "hacl/cpuid-x86_64-linux.S"
/* Both generated files use L0 and L1 for local branches. */
#define L0 .Lsha256_loop
#define L1 .Lsha256_test
#define text section .text.kova_sha256,"ax",@progbits
#include "hacl/sha256-x86_64-linux.S"
#undef text
#undef L0
#undef L1
.hidden sha256_update
/* Under `-fcf-protection` (`__CET__`), the note that marks this object IBT- and
 * shadow-stack-ready, which the C's objects carry: an object without it unmarks the
 * program that links it. Vale's functions are called directly from C, jump only to their
 * own labels and return as called, so they need no `endbr64`. */
#if defined(__CET__)
#include <cet.h>
#endif
#elif defined(__ELF__)
/* An ELF object with no note asks for an executable stack. */
.section .note.GNU-stack,"",%progbits
#endif
