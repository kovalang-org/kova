// Linux' own headers, and what `os/posix/sys.h` asks of them.
#define _GNU_SOURCE
#include <link.h>
#include <sys/mman.h>
#include <sys/socket.h>

#define KOVA_HOSTED_MAP_PROT (PROT_READ | PROT_WRITE)
#define KOVA_HOSTED_MAP_FLAGS (MAP_PRIVATE | MAP_ANONYMOUS)
#define KOVA_HOSTED_SEND MSG_NOSIGNAL
#define KOVA_HOSTED_RECEIVE MSG_CMSG_CLOEXEC
