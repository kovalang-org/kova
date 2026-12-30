// Run the Android directory reader against two private directories. Tiny DER sequences
// stand in for certificates here: std::x509 parses their contents, not the runtime.
#include "runtime/object.c"
#include <assert.h>

static DIR *directory(const char *path) {
    if (!strcmp(path, "/apex/com.android.conscrypt/cacerts")) return opendir("new");
    assert(!strcmp(path, "/system/etc/security/cacerts"));
    return opendir("old");
}

// Split the read after the PEM block, optionally losing the last byte of the file.
static bool short_read, early_eof;
static ssize_t read_store(int fd, void *buf, size_t size) {
    if (early_eof && size == 1) return 0;
    return read(fd, buf, short_read && size > 1 ? size - 1 : size);
}

#define read read_store
#define opendir directory
#define kova_os_root_store android_store
#include "runtime/os/android/roots.h"

static void write_file(const char *path, const char *body) {
    FILE *f = fopen(path, "w");
    assert(f);
    fprintf(f, "-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\ntext dump\n", body);
    assert(!fclose(f));
}

static void expect(const char *bytes, size_t len) {
    kova_string store = {0};
    assert(android_store(&store, "roots") == (len ? 0 : kova_os_failure(ENOENT)));
    assert(store.len == len && (!len || (!memcmp(store.ptr, bytes, len) && !store.ptr[len])));
    kova_drop_string(&store);
}

int main(void) {
    expect(NULL, 0);
    assert(!mkdir("old", 0700));
    write_file("old/12345678.0", "MAFB");
    short_read = early_eof = true;
    expect(NULL, 0);
    early_eof = false;
    expect("0\1A", 3);
    short_read = false;
    assert(!mkdir("new", 0700));
    expect("0\1A", 3);
    write_file("new/README", "MAFB");
    write_file("new/aaaaaaaa.0", "MAJB"); // truncated sequence
    write_file("new/bbbbbbbb.0", "MAFBMAFB"); // two sequences in one block
    write_file("new/cccccccc.0", "?");
    assert(!symlink("../old/12345678.0", "new/dddddddd.0"));
    expect("0\1A", 3);
    write_file("new/abcdef01.1", "MAFC");
    expect("0\1B", 3); // don't add the old directory to a partial read
    write_file("new/abcdef01.0", "MAFC");
    expect("0\1B0\1B", 6); // a later client gets a fresh read
}
