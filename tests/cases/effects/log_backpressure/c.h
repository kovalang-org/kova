// Replace stderr only in this test process. A simulated stream never runs out of room.
#include <string.h>
#ifdef _WIN32
#include <windows.h>

static HANDLE log_saved, log_reader, log_writer;

static inline int log_pipe(void) {
    log_saved = GetStdHandle(STD_ERROR_HANDLE);
    return CreatePipe(&log_reader, &log_writer, NULL, 4096) && SetStdHandle(STD_ERROR_HANDLE, log_writer) ? 0 : -1;
}

static inline int log_drain(void) {
    DWORD left, n;
    int bytes = 0;
    char buf[8192];
    while (PeekNamedPipe(log_reader, NULL, 0, NULL, &left, NULL) && left) {
        if (!ReadFile(log_reader, buf, sizeof buf, &n, NULL) || !n) return -1;
        bytes += (int)n;
    }
    return bytes;
}

static inline int log_read_next(char *line, int size) {
    if (!SetStdHandle(STD_ERROR_HANDLE, log_saved)) return -1;
    CloseHandle(log_writer);
    DWORD n;
    BOOL ok = ReadFile(log_reader, line, size - 1, &n, NULL);
    CloseHandle(log_reader);
    return ok ? (int)n : -1;
}
#else
#include <fcntl.h>
#include <unistd.h>

static int log_saved, log_reader;

static inline int log_pipe(void) {
    int fds[2];
    if (log_saved < 0 || pipe(fds) != 0 || dup2(fds[1], 2) < 0) return -1;
    close(fds[1]);
    log_reader = fds[0];
    return fcntl(log_reader, F_SETFL, O_NONBLOCK);
}

static inline int log_drain(void) {
    char buf[8192];
    int bytes = 0;
    ssize_t n;
    while ((n = read(log_reader, buf, sizeof buf)) > 0) bytes += (int)n;
    return bytes;
}

static inline int log_read_next(char *line, int size) {
    if (dup2(log_saved, 2) < 0) return -1;
    close(log_saved);
    const ssize_t n = read(log_reader, line, size - 1);
    close(log_reader);
    return (int)n;
}
#endif

static inline int log_restored(void) {
    char line[512];
    const int n = log_read_next(line, sizeof line);
    if (n < 1) return -1;
    line[n] = 0;
    return strncmp(line, "\n{\"lost\":2,", 11) == 0 && strstr(line, "\"message\":\"next\"") &&
        strstr(line, "\"fields\":{\"id\":7}}\n") ? 0 : -1;
}

// Route the first line to a different kind of stream before installing the pipe.
static inline int log_first(void) {
#ifdef _WIN32
    return 1;
#else
    log_saved = dup(2);
    int fd = open("/dev/null", O_WRONLY);
    if (log_saved < 0 || fd < 0 || dup2(fd, 2) < 0) return -1;
    close(fd);
    return 0;
#endif
}
