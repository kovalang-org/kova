// macOS support for `os/posix/tty.h`. Kova doesn't open a controlling terminal on iOS.
#include <sys/sysctl.h>

// `/dev/tty` opens first, which fails where the process has no controlling terminal; then the
// terminal's device, from the process's `e_tdev`, by its name under `/dev/` (`devname_r`:
// `devname`'s buffer is shared by every thread). Where the name doesn't open, as after `su` to
// another user (the device is the login's, mode 0620, while `/dev/tty` opens for anyone), a
// standard stream open read-write on the device is copied. Else the open fails, with the
// name's error: a `/dev/tty` descriptor, which `poll` refuses, would let a read of the
// terminal with a time limit or a stop wait without either.
KOVA_SYS int kova_sys_tty_open(void) {
    int tty;
    do tty = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC);
    while (tty < 0 && errno == EINTR);
    if (tty < 0) return -1;
    close(tty);
    struct kinfo_proc p;
    size_t size = sizeof p;
    int name[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    char path[64] = "/dev/";
    const int prefix = sizeof "/dev/" - 1;
    if (sysctl(name, 4, &p, &size, NULL, 0) != 0 || size == 0 || p.kp_eproc.e_tdev == NODEV ||
        devname_r(p.kp_eproc.e_tdev, S_IFCHR, path + prefix, sizeof path - prefix) == NULL) {
        errno = ENXIO;
        return -1;
    }
    int fd;
    do fd = open(path, O_RDWR | O_NOCTTY | O_CLOEXEC);
    while (fd < 0 && errno == EINTR);
    if (fd >= 0) return fd;
    const int failure = errno;
    for (int stream = 0; stream < 3; stream++) {
        struct stat st;
        if (fstat(stream, &st) != 0 || !S_ISCHR(st.st_mode) || st.st_rdev != p.kp_eproc.e_tdev) continue;
        const int flags = fcntl(stream, F_GETFL);
        if (flags < 0 || (flags & O_ACCMODE) != O_RDWR) continue;
        fd = fcntl(stream, F_DUPFD_CLOEXEC, 3);
        if (fd >= 0) return fd;
    }
    errno = failure;
    return -1;
}
