#ifndef KOVA_CREAD_H
#define KOVA_CREAD_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define KOVA_CREAD_ABI_VERSION 1u
#define KOVA_CREAD_TABLE 0u
#define KOVA_CREAD_TRACE 1u
#define KOVA_CREAD_PROFILE 2u

#define KOVA_CREAD_OK 0
#define KOVA_CREAD_INVALID_REQUEST 1
#define KOVA_CREAD_OUT_OF_MEMORY 2
#define KOVA_CREAD_NO_HEADER 3
#define KOVA_CREAD_FAILED 4

typedef struct {
    const uint8_t *data;
    size_t len;
} kova_cread_span;

typedef struct {
    const kova_cread_span *includes; /* Resolved system directories after Aro's builtins. */
    size_t includes_len;
    kova_cread_span cpath;            /* CPATH, searched only for the host target. */
    kova_cread_span c_include_path;   /* C_INCLUDE_PATH, likewise. */
    kova_cread_span source_date_epoch;
} kova_cread_env;

typedef struct {
    uint32_t abi_version;
    uint32_t mode;                  /* TABLE, TRACE, or PROFILE. */
    kova_cread_span target;           /* For example, "linux-x86_64". */
    kova_cread_span path;             /* Used for includes and diagnostics even with text. */
    kova_cread_span text;             /* NULL reads path; non-NULL may have length zero. */
    const kova_cread_span *names;     /* C identifiers to probe, in program order. */
    size_t names_len;
    const kova_cread_env *env;        /* NULL reads for the target alone, using only builtins. */
} kova_cread_request;

typedef struct {
    const uint8_t *data;
    size_t len;
    size_t table_len;                /* The receipt, if requested, starts here. */
} kova_cread_buffer;

/* All inputs are borrowed for the call only. Spans need not be NUL-terminated;
 * a NULL span or array must have zero length. The caller supplies the system
 * include directories for its installation and SDK; the reader never reads
 * process environment variables. The call is synchronous and uses the current
 * working directory for relative paths.
 *
 * On KOVA_CREAD_OK, out owns one buffer in the compiler's C table wire format.
 * C diagnostics are part of the table, not a nonzero status. TABLE returns
 * just the table. TRACE appends a receipt with the read profile and any usable
 * include observations. PROFILE returns just the receipt, with table_len == 0,
 * without opening the header or using text and names.
 * On failure out is empty. Do not pass an out that already owns a buffer.
 * Release it only with kova_cread_free. */
int kova_cread(const kova_cread_request *request, kova_cread_buffer *out);
void kova_cread_free(kova_cread_buffer *buffer); /* Clears the buffer; empty is OK. */

#ifdef __cplusplus
}
#endif
#endif
