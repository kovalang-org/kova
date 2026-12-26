// Memory (`os/sys.h`) on Windows. `VirtualAlloc` gives and `VirtualFree` takes whole mappings, each
// from a multiple of 64 KiB.

#ifdef KOVA_LIBRARY
KOVA_SYS void *kova_sys_alloc_aligned(size_t n, size_t alignment) {
    return kova_dll_allocate(n, alignment);
}
#else
KOVA_SYS size_t kova_sys_usable_size(void *p) {
    return kova__mi_usable_size(p);
}

KOVA_SYS void *kova_sys_alloc_aligned(size_t n, size_t alignment) {
    return kova__mi_malloc_aligned(n, alignment);
}

#endif

// On x86-64 and arm64 alike.
KOVA_SYS size_t kova_sys_page(void) {
    return 4096;
}

KOVA_SYS void kova_sys_drop_pages(void *p, size_t n) {
    const DWORD saved = GetLastError();
    (void)DiscardVirtualMemory(p, n);
    SetLastError(saved);
}

#define KOVA_WINDOWS_MAPS_AT ((size_t)64 << 10)

KOVA_SYS void *kova_sys_map(size_t n, size_t alignment) {
    const DWORD saved = GetLastError();
    void *p;
    if (alignment <= KOVA_WINDOWS_MAPS_AT) {
        p = VirtualAlloc(NULL, n, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    } else {
        MEM_ADDRESS_REQUIREMENTS where = {.Alignment = alignment};
        MEM_EXTENDED_PARAMETER asked = {.Type = MemExtendedParameterAddressRequirements, .Pointer = &where};
        p = VirtualAlloc2(NULL, NULL, n, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE, &asked, 1);
    }
    SetLastError(saved);
    return p;
}

KOVA_SYS bool kova_sys_deny(void *p, size_t n) {
    const DWORD saved = GetLastError();
    const bool denied = VirtualFree(p, n, MEM_DECOMMIT);
    SetLastError(saved);
    return denied;
}

KOVA_SYS void kova_sys_unmap(void *p, size_t n) {
    (void)n; // 0 for `VirtualFree`: the whole of what was mapped at `p`
    const DWORD saved = GetLastError();
    (void)VirtualFree(p, 0, MEM_RELEASE);
    SetLastError(saved);
}

// Asked of the system, so of any address. A guard page is one no read has reached yet: it would fault.
static size_t kova_readable_bytes(uintptr_t p) {
    const DWORD saved = GetLastError(), unreadable = PAGE_NOACCESS | PAGE_EXECUTE | PAGE_GUARD;
    MEMORY_BASIC_INFORMATION at;
    const bool known = VirtualQuery((const void *)p, &at, sizeof at) != 0;
    SetLastError(saved);
    if (!known || at.State != MEM_COMMIT || (at.Protect & unreadable)) return 0;
    return at.RegionSize - (p - (uintptr_t)at.BaseAddress);
}

KOVA_SYS bool kova_sys_readable(uintptr_t p) {
    return kova_readable_bytes(p) != 0;
}
