// The program's directory, files and environment.

int32_t kovac_hosted_chdir(const uint8_t *path, size_t path_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return ENOMEM;
    const int failed = chdir(z);
    const int err = errno;
    free(z);
    return failed == 0 ? 0 : err;
}

int32_t kovac_hosted_write_file(const uint8_t *path, size_t path_len, const uint8_t *data, size_t data_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return ENOMEM;
    const int fd = open(z, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    const int open_err = errno;
    free(z);
    if (fd < 0) return open_err;
    size_t done = 0;
    while (done < data_len) {
        const ssize_t n = write(fd, data + done, data_len - done);
        if (n < 0) {
            if (errno == EINTR) continue;
            const int err = errno;
            close(fd);
            return err;
        }
        done += (size_t)n;
    }
    return close(fd) == 0 ? 0 : errno;
}

void kovac_hosted_drop_environ(const uint8_t *drop, size_t count) {
    size_t kept = 0, i = 0;
    for (; environ[i] != NULL; i++) {
        if (i < count && drop[i] != 0) continue;
        environ[kept++] = environ[i];
    }
    environ[kept] = NULL;
}
