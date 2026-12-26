// What Linux and macOS each supply to `os/posix/`, in `os/linux/` and `os/darwin/`.
//
// By `system.h`: `KOVA_HOSTED_MAP_PROT` and `KOVA_HOSTED_MAP_FLAGS`, how memory for an image is mapped;
// `KOVA_HOSTED_SEND` and `KOVA_HOSTED_RECEIVE`, the flags for a socket's messages: a send to a closed socket
// raises no SIGPIPE, and a descriptor received is close-on-exec, where a flag can say so.

// Readies a fresh image's memory for writing, `tail` being where its data starts (`kovac_hosted_map`).
static bool kovac_hosted_writable(uint8_t *bytes, uint64_t size, uint64_t tail);
// Ends the writing: the `size` bytes of code at `code`, maybe none, may be executed.
static bool kovac_hosted_executable(uint8_t *code, uint64_t size);
// A new file only its holders can reach, close-on-exec; -errno.
static int kovac_hosted_nameless_file(bool report);
// A pair of connected stream sockets, close-on-exec, the first a server's (`kovac_hosted_server_socket`).
static bool kovac_hosted_open_pair(int sockets[2]);
