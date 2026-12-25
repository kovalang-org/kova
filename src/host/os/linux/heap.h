// The compiler's own heap, as it starts.

#if defined(__GLIBC__)
// The compiler and its exec helpers link the private heap. Its startup
// options belong to the user's runtime, not to every process on the way to
// it. Bracket the bundled heap's priority-101 constructor; restore the
// original vector before any command, loaded runtime or child sees it.
//
// What the heap sees instead is one choice of the compiler's own. It asks for huge pages 1 GiB at
// a time, and a page fault there that finds no free 2 MiB block stops to compact memory, mostly in
// vain: a third of the compiler's time on a host whose memory is fragmented. So it asks only where
// Linux has that 1 GiB free in such blocks now. The choice is the heap's, not the process's: no
// child inherits it, and a program the compiler runs in memory has a heap of its own.
//
// Without huge pages, the in-memory helper's heap also gives each page back as it is freed. Loading
// the image leaves several times its size free, and each test is forked from there: a fork copies the
// page table entry of every page still resident, and the test's exit takes each one down again. A
// huge page is one entry, and keeping it saves the faults of touching the memory again. Kept whole: by
// default the heap gives back what has been free for 10 ms, so a helper slow to load would split its
// huge pages, and each fork copy the entries of what is left of them.
static size_t free_huge_pages(void) {
    // `Node 0, zone   Normal   34476  65000 ...`: the free blocks of 1, 2, 4 ... pages.
    char text[8192];
    const int fd = open("/proc/buddyinfo", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    size_t len = 0;
    for (ssize_t n; len < sizeof text - 1 && (n = read(fd, text + len, sizeof text - 1 - len)) > 0;) len += (size_t)n;
    close(fd);
    text[len] = 0;
    size_t pages = 0;
    for (char *at = text; (at = strstr(at, "zone")) != NULL;) {
        at += strlen("zone");
        at += strspn(at, " ");
        at += strcspn(at, " \n");
        for (int order = 0; *(at += strspn(at, " ")) >= '0' && *at <= '9'; order++) {
            const size_t blocks = strtoul(at, &at, 10);
            if (order >= 9) pages += blocks << (order - 9);
        }
    }
    return pages;
}

// Whether a heap that asks can get them: never with pages over 4 KiB, where mimalloc doesn't ask, nor
// where the process inherited a refusal or the system refuses. Unread, as in a sandbox without /sys, it
// is taken to allow them.
static bool huge_pages_allowed(void) {
    if (sysconf(_SC_PAGESIZE) != 4096 || prctl(PR_GET_THP_DISABLE, 0, 0, 0, 0) > 0) return false;
    char text[64];
    const int fd = open("/sys/kernel/mm/transparent_hugepage/enabled", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return true;
    const ssize_t n = read(fd, text, sizeof text - 1);
    close(fd);
    text[n > 0 ? n : 0] = 0;
    return strstr(text, "[never]") == NULL;
}

static char **launch_environment;
static void compiler_heap_environment(int argc, char **argv, char **envp) {
    (void)envp;
    static char *asks[] = {NULL};
    static char *never_asks[] = {"MIMALLOC_ALLOW_THP=0", NULL};
    static char *gives_back[] = {"MIMALLOC_ALLOW_THP=0", "MIMALLOC_PURGE_DELAY=0", NULL};
    static char *keeps[] = {"MIMALLOC_PURGE_DELAY=-1", NULL};
    launch_environment = environ;
    const bool ready = free_huge_pages() >= 512;
    const bool helper = argc > 1 && strcmp(argv[1], NATIVE_HELPER) == 0;
    if (helper) environ = ready && huge_pages_allowed() ? keeps : gives_back;
    else environ = ready ? asks : never_asks;
}
__attribute__((used, section(".init_array.00100")))
static void (*const before_heap)(int, char **, char **) = compiler_heap_environment;

__attribute__((constructor(102))) static void restore_environment(void) {
    environ = launch_environment;
}
#endif
