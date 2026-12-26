static bool kovac_hosted_find_code(uint64_t address) {
    // dladdr supplies the Mach-O header; __TEXT's preferred address gives the slide,
    // including for an image from the shared cache.
    Dl_info info;
    if (!dladdr((void *)(uintptr_t)address, &info)) return false;
    const struct mach_header_64 *header = info.dli_fbase;
    if (header->magic != MH_MAGIC_64) return false;
    const uint8_t *commands = (const uint8_t *)(header + 1);
    const uint8_t *at = commands;
    uint64_t slide = 0;
    bool found_text = false;
    size_t count = 0;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *cmd = (const void *)at;
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const void *)at;
            if (strncmp(seg->segname, "__TEXT", sizeof seg->segname) == 0) {
                slide = (uintptr_t)header - seg->vmaddr;
                found_text = true;
            }
            if (seg->initprot & VM_PROT_EXECUTE) count++;
        }
        at += cmd->cmdsize;
    }
    if (!found_text) return false;
    const bool keep = kovac_hosted_room(count);
    bool holds = false;
    at = commands;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *cmd = (const void *)at;
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const void *)at;
            if (seg->initprot & VM_PROT_EXECUTE) {
                const uint64_t start = slide + seg->vmaddr;
                holds = holds || address - start < seg->vmsize;
                if (keep) {
                    kovac_hosted_code[kovac_hosted_code_len][0] = start;
                    kovac_hosted_code[kovac_hosted_code_len++][1] = seg->vmsize;
                }
            }
        }
        at += cmd->cmdsize;
    }
    return holds;
}
