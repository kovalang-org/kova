// macOS's own headers, and what `os/posix/sys.h` asks of them.
#include <libkern/OSCacheControl.h>
#include <libproc.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/socket.h>

#define KOVA_HOSTED_MAP_PROT (PROT_READ | PROT_WRITE | PROT_EXEC)
#define KOVA_HOSTED_MAP_FLAGS (MAP_PRIVATE | MAP_ANONYMOUS | MAP_JIT)
// The socket has `SO_NOSIGPIPE` (`kovac_hosted_socket_pair`).
#define KOVA_HOSTED_SEND 0
#define KOVA_HOSTED_RECEIVE 0
