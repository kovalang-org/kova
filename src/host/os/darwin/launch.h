// The launch state's start, and this executable.

// The kernel's path of the file this process runs. Not `_NSGetExecutablePath`: that names the
// link it was run by, which an update moves to another version.
static bool kovac_host_own_path(char path[PROC_PIDPATHINFO_MAXSIZE]) {
    return proc_pidpath(getpid(), path, PROC_PIDPATHINFO_MAXSIZE) > 0;
}

__attribute__((constructor)) static void kovac_host_capture(int argc, char **argv, char **envp) {
    (void)envp;
    // dyld gives a constructor the program's arguments.
    kovac_host_take_launch(argc > 1 && argv != NULL && argv[1] != NULL ? argv[1] : "");
}

// This executable's path as a command that starts programs started.
static char *kovac_host_started_as;

static bool kovac_host_keep_self(void) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (!kovac_host_own_path(path)) return false;
    kovac_host_started_as = strdup(path);
    return kovac_host_started_as != NULL;
}

size_t kovac_host_self(uint8_t *out, size_t out_len) {
    // No name of the system's follows the file itself, as Linux' `/proc/self/exe` does.
    const char *exe = kovac_host_started_as;
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (exe == NULL) {
        if (!kovac_host_own_path(path)) return 0;
        exe = path;
    }
    const size_t n = strlen(exe);
    if (n <= out_len) memcpy(out, exe, n);
    return n;
}

// A new installation may already occupy the path returned by dyld. Compare
// the opened file with the vnode backing the main image, not its path.
bool kovac_host_is_self(int32_t fd) {
    // The linker's name for the executable's header. dyld's image 0 can be an injected library.
    extern const struct mach_header_64 _mh_execute_header;
    const uint64_t address = (uintptr_t)&_mh_execute_header;
    struct proc_regionwithpathinfo region;
    if (proc_pidinfo(getpid(), PROC_PIDREGIONPATHINFO, address, &region, sizeof region) != (int)sizeof region ||
        region.prp_prinfo.pri_address != address) return false;
    const struct vinfo_stat *image = &region.prp_vip.vip_vi.vi_stat;
    struct stat opened;
    return fstat(fd, &opened) == 0 && (uint32_t)opened.st_dev == image->vst_dev && opened.st_ino == image->vst_ino;
}
