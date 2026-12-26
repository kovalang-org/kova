// The runtime and std's C as shared libraries.

uint64_t kovac_hosted_open(const uint8_t *path, size_t path_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return 0;
    void *handle = dlopen(z, RTLD_NOW);
    free(z);
    return (uint64_t)(uintptr_t)handle;
}

uint64_t kovac_hosted_symbol(uint64_t handle, const uint8_t *name, size_t name_len) {
    char *z = strndup((const char *)name, name_len);
    if (z == NULL) return 0;
    void *at = dlsym((void *)(uintptr_t)handle, z);
    free(z);
    return (uint64_t)(uintptr_t)at;
}

static void *kovac_hosted_find(uint64_t handle, const char *name) {
    return dlsym((void *)(uintptr_t)handle, name);
}
