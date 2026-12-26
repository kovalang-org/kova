struct kovac_hosted_search {
    uint64_t address;
};

// The loader's list of objects gives each one's segments, so nothing searches a symbol table,
// as `dladdr` does for the nearest symbol. 1 once an object holds the address.
static int kovac_hosted_each(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size;
    const uint64_t address = ((struct kovac_hosted_search *)data)->address;
    size_t count = 0;
    bool holds = false;
    for (size_t i = 0; i < info->dlpi_phnum; i++) {
        const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
        if (ph->p_type != PT_LOAD || !(ph->p_flags & PF_X)) continue;
        count++;
        holds = holds || address - (info->dlpi_addr + ph->p_vaddr) < ph->p_memsz;
    }
    if (!holds) return 0;
    if (kovac_hosted_room(count)) {
        for (size_t i = 0; i < info->dlpi_phnum; i++) {
            const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
            if (ph->p_type != PT_LOAD || !(ph->p_flags & PF_X)) continue;
            kovac_hosted_code[kovac_hosted_code_len][0] = info->dlpi_addr + ph->p_vaddr;
            kovac_hosted_code[kovac_hosted_code_len][1] = ph->p_memsz;
            kovac_hosted_code_len++;
        }
    }
    return 1;
}

static bool kovac_hosted_find_code(uint64_t address) {
    struct kovac_hosted_search search = {address};
    return dl_iterate_phdr(kovac_hosted_each, &search) != 0;
}
