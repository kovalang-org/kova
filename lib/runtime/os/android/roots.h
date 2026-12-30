// Android ships a directory of PEM files named for the subject hash and a collision number.
// Give std::tls the same sequence of DER certificates as on Windows, without a Java dependency.
#include <resolv.h>
#define KOVA_SYS_ROOT_STORE 1

// Read one complete file. The certificate comes first, followed by a human-readable dump.
// Never splice a truncated block into the next file's certificate.
static size_t kova_android_root(int dir, const char *name, char *text, size_t room, uint8_t *der) {
    const size_t hash = strspn(name, "0123456789abcdef");
    if (hash != 8 || name[hash] != '.') return 0;
    const char *index = name + hash + 1;
    if (!*index || index[strspn(index, "0123456789")]) return 0;
    const int fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return 0;
    struct stat st;
    size_t size = 0;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0 && (size_t)st.st_size < room)
        size = st.st_size;
    size_t len = 0;
    while (len < size) {
        const ssize_t n = TEMP_FAILURE_RETRY(read(fd, text + len, size - len));
        if (n <= 0) break;
        len += n;
    }
    close(fd);
    if (!size || len != size) return 0;
    text[len] = 0;
    static const char begin[] = "-----BEGIN CERTIFICATE-----";
    if (strncmp(text, begin, sizeof begin - 1) != 0) return 0;
    char *body = text + sizeof begin - 1;
    char *end = strstr(body, "-----END CERTIFICATE-----");
    if (!end) return 0;
    *end = 0;
    const int n = b64_pton(body, der, room);
    // Check just the frame: one SEQUENCE filling the block. std::x509 checks the contents.
    if (n < 2 || der[0] != 0x30) return 0;
    if (der[1] < 128) return n == 2 + der[1] ? n : 0;
    if (der[1] == 0x81 && n >= 3) return n == 3 + der[2] && der[2] >= 128 ? n : 0;
    return n >= 4 && der[1] == 0x82 && der[2] && n == 4 + 256 * der[2] + der[3] ? n : 0;
}

KOVA_RT uint8_t kova_os_root_store(kova_string *out, const char *at) {
    // Never mix in older roots when the updatable store has certificates. A fresh client
    // reads afresh: a file unavailable today must not stay missing for the process's lifetime.
    static const char *const paths[] = {"/apex/com.android.conscrypt/cacerts", "/system/etc/security/cacerts"};
    const size_t room = 65536; // One file, including the dump. Real files are a few KiB.
    char *text = kova_alloc(room, at);
    size_t len = 0, cap = 0;
    uint8_t *all = NULL;
    for (size_t i = 0; i < sizeof paths / sizeof paths[0] && !len; i++) {
        DIR *dir = opendir(paths[i]);
        if (!dir) continue;
        for (struct dirent *entry; (entry = readdir(dir));) {
            if (cap - len < room) {
                cap = cap ? cap * 2 : room;
                all = kova_resize(all, cap, 1, at);
            }
            len += kova_android_root(dirfd(dir), entry->d_name, text, room, all + len);
        }
        closedir(dir);
    }
    free(text);
    if (!len) {
        free(all);
        return kova_os_failure(ENOENT);
    }
    all[len] = 0;
    kova_drop_string(out);
    *out = (kova_string){all, len, cap};
    return 0;
}
