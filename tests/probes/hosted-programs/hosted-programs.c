// Exercise hosted lookup with nonempty environment slices, unlike public find_program.
#include "../static-runtime/layout.h"
#include <assert.h>

#define S(text) ((kova_string){(const uint8_t *)(text), sizeof(text) - 1, 0})
struct kova_native_strings { const kova_string *items; size_t count; };
extern uint8_t kova_native_os_process_find_ref(void *, const kova_string *, const struct kova_native_strings *,
                                               const struct kova_native_strings *, kova_string *, const char *);

static uint8_t find(kova_string name, kova_string path, kova_string *out) {
    // Clear the inherited environment, set a nonmatching PATH, then replace it.
    const kova_string steps[] = {S("*"), S("+PATH"), S("+PATH")};
    const kova_string values[] = {S(""), S("/kova-no-such-bridge-dir"), path};
    return kova_native_os_process_find_ref(NULL, &name, &(struct kova_native_strings){steps, 3},
                                          &(struct kova_native_strings){values, 3}, out, "hosted-programs");
}

int main(void) {
    kova_string path = kova_clone_string(S("old path"), "hosted-programs");
    assert(find(S("sh"), S("/bin"), &path) == 0);
    assert(path.cap >= path.len + 1 && path.len == 7 && memcmp(path.ptr, "/bin/sh", 7) == 0);
    const uint8_t *found = path.ptr;
    assert(find(S("sh"), S("/kova-no-such-bridge-dir"), &path) == KOVA_UNKNOWN_PROGRAM);
    assert(find(S("sh"), S("/bin\0invalid"), &path) == 4);
    assert(path.ptr == found && path.cap >= path.len + 1 && path.len == 7 && memcmp(path.ptr, "/bin/sh", 7) == 0);
    kova_drop_string(&path);
    return 0;
}
