// The rest of what the system supplies, a few lines a subject.

int32_t kovac_host_machine(void) {
#if defined(__aarch64__)
    return 5;
#else
    return 4;
#endif
}

// The section the runtime's table is in (`KOVA_SYS_STACK_SECTION`), found in this executable's own headers: no linker for
// Windows gives a section's bounds a name. A name there has 8 bytes.
static const IMAGE_SECTION_HEADER *kovac_host_hooks_section(const uint8_t **base) {
    *base = (const uint8_t *)GetModuleHandleW(NULL);
    const IMAGE_NT_HEADERS *const pe = (const void *)(*base + ((const IMAGE_DOS_HEADER *)*base)->e_lfanew);
    const IMAGE_SECTION_HEADER *const sections = IMAGE_FIRST_SECTION(pe);
    for (WORD i = 0; i < pe->FileHeader.NumberOfSections; i++)
        if (memcmp(sections[i].Name, "kova_sta", IMAGE_SIZEOF_SHORT_NAME) == 0) return &sections[i];
    abort(); // linked with another runtime than its own
}

static const struct stack_hooks *kovac_host_hooks(void) {
    static const struct stack_hooks *_Atomic kept;
    const struct stack_hooks *hooks = atomic_load_explicit(&kept, memory_order_relaxed);
    if (hooks == NULL) {
        const uint8_t *base;
        const IMAGE_SECTION_HEADER *const section = kovac_host_hooks_section(&base);
        hooks = (const void *)(base + section->VirtualAddress);
        atomic_store_explicit(&kept, hooks, memory_order_relaxed);
    }
    return hooks;
}

static const char *kovac_host_hooks_end(void) {
    const uint8_t *base;
    const IMAGE_SECTION_HEADER *const section = kovac_host_hooks_section(&base);
    return (const char *)base + section->VirtualAddress + section->Misc.VirtualSize;
}
