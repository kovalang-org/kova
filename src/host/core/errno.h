// The C library's error numbers, which every function of `host.h` that fails gives.
#include <errno.h>
#include <stdio.h>
#include <string.h>

#define KOVA_HOST_ERRNO(name) \
    case E##name: text = #name; break;

size_t kova_host_errno_name(int32_t err, uint8_t *out, size_t out_len) {
    const char *text = NULL;
    switch (err) {
        KOVA_HOST_ERRNO(PERM)
        KOVA_HOST_ERRNO(NOENT)
        KOVA_HOST_ERRNO(SRCH)
        KOVA_HOST_ERRNO(INTR)
        KOVA_HOST_ERRNO(IO)
        KOVA_HOST_ERRNO(NXIO)
        case E2BIG: text = "2BIG"; break;
        KOVA_HOST_ERRNO(NOEXEC)
        KOVA_HOST_ERRNO(BADF)
        KOVA_HOST_ERRNO(CHILD)
        KOVA_HOST_ERRNO(AGAIN)
        KOVA_HOST_ERRNO(NOMEM)
        KOVA_HOST_ERRNO(ACCES)
        KOVA_HOST_ERRNO(FAULT)
        KOVA_HOST_ERRNO(BUSY)
        KOVA_HOST_ERRNO(EXIST)
        KOVA_HOST_ERRNO(XDEV)
        KOVA_HOST_ERRNO(NODEV)
        KOVA_HOST_ERRNO(NOTDIR)
        KOVA_HOST_ERRNO(ISDIR)
        KOVA_HOST_ERRNO(INVAL)
        KOVA_HOST_ERRNO(NFILE)
        KOVA_HOST_ERRNO(MFILE)
        KOVA_HOST_ERRNO(NOTTY)
        KOVA_HOST_ERRNO(TXTBSY)
        KOVA_HOST_ERRNO(FBIG)
        KOVA_HOST_ERRNO(NOSPC)

#ifdef EDQUOT
        KOVA_HOST_ERRNO(DQUOT)
#endif
        KOVA_HOST_ERRNO(SPIPE)
        KOVA_HOST_ERRNO(ROFS)
        KOVA_HOST_ERRNO(MLINK)
        KOVA_HOST_ERRNO(PIPE)
        KOVA_HOST_ERRNO(NAMETOOLONG)
        KOVA_HOST_ERRNO(NOSYS)
        KOVA_HOST_ERRNO(LOOP)
        KOVA_HOST_ERRNO(NOTEMPTY)
#ifdef EOTHER
        KOVA_HOST_ERRNO(OTHER)
#endif
#ifdef ELIBBAD
        KOVA_HOST_ERRNO(LIBBAD)
#endif
#ifdef EBADARCH
        KOVA_HOST_ERRNO(BADARCH)
#endif
#ifdef EBADEXEC
        KOVA_HOST_ERRNO(BADEXEC)
#endif
#ifdef EBADMACHO
        KOVA_HOST_ERRNO(BADMACHO)
#endif
        default: break;
    }
    char number[24];
    if (text == NULL) {
        snprintf(number, sizeof number, "%d", (int)err);
        text = number;
    }
    const size_t n = strlen(text);
    if (n <= out_len) memcpy(out, text, n);
    return n;
}

int32_t kova_host_errno_code(int32_t which) {
    return which == 0 ? ENOENT : which == 1 ? EACCES : which == 2 ? ENOTDIR : EAGAIN;
}
