// Where a process this one started crashed, on macOS (`crash_note.kova`). A thread takes every
// crash message of the processes this one starts, so none reaches ReportCrash, which writes a
// report to `~/Library/Logs/DiagnosticReports` for each and takes its time doing so.
#include "hosted.h"

#ifdef __APPLE__
#include <dlfcn.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/ndr.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/proc_info.h>

extern const void *_dyld_get_shared_cache_range(size_t *size);

// The last few notes, more than a run's workers have tests that crash at once on most
// machines: each is read as its test ends.
#define KEPT 16
#define NOTE_SIZE 8192

static struct {
    pthread_mutex_t lock;
    uint64_t count; // note i is in slot i % KEPT while i + KEPT > count
    struct {
        int32_t pid;
        size_t len;
        char text[NOTE_SIZE];
    } kept[KEPT];
} notes = {.lock = PTHREAD_MUTEX_INITIALIZER};

struct note {
    size_t len;
    char text[NOTE_SIZE];
};

// Adds a whole line or nothing.
__attribute__((format(printf, 2, 3))) static void line(struct note *n, const char *format, ...) {
    va_list args;
    va_start(args, format);
    const int k = vsnprintf(n->text + n->len, sizeof n->text - n->len, format, args);
    va_end(args);
    if (k > 0 && (size_t)k < sizeof n->text - n->len) n->len += (size_t)k;
}

#ifdef __aarch64__
// An address without the pointer authentication bits above its 47.
static uint64_t plain(uint64_t word) {
    return word & (((uint64_t)1 << 47) - 1);
}

// `role`, the address, then the region of the process that holds it: its address, the file
// offset `at` is at, and its file, empty for anonymous memory.
static void frame(struct note *n, int pid, const char *role, uint64_t at) {
    struct proc_regionwithpathinfo info;
    memset(&info, 0, sizeof info);
    // The first region that ends past `at`: an unmapped one, as a wild pc, lies before it.
    if (proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, at, &info, sizeof info) != (int)sizeof info ||
        at < info.prp_prinfo.pri_address || at - info.prp_prinfo.pri_address >= info.prp_prinfo.pri_size) {
        line(n, "%s\t%llu\n", role, (unsigned long long)at);
        return;
    }
    const uint64_t region = info.prp_prinfo.pri_address;
    info.prp_vip.vip_path[sizeof info.prp_vip.vip_path - 1] = 0;
    line(n, "%s\t%llu\t%llu\t%llu\t%s\n", role, (unsigned long long)at, (unsigned long long)region,
         (unsigned long long)(at - region + info.prp_prinfo.pri_offset), info.prp_vip.vip_path);
}

static void frames(struct note *n, int pid, mach_port_t task, mach_port_t thread) {
    arm_thread_state64_t state;
    mach_msg_type_number_t words = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &words) != KERN_SUCCESS) return;
    const uint64_t lr = plain((uint64_t)arm_thread_state64_get_lr(state));
    frame(n, pid, "at", plain((uint64_t)arm_thread_state64_get_pc(state)));
    frame(n, pid, "lr", lr);
    // The frame records: each the caller's record and the return address.
    uint64_t fp = plain((uint64_t)arm_thread_state64_get_fp(state)), last = lr;
    for (int i = 0; i < 32 && fp != 0 && fp % 8 == 0; i++) {
        uint64_t record[2];
        vm_size_t got = 0;
        if (vm_read_overwrite(task, fp, sizeof record, (vm_address_t)record, &got) != KERN_SUCCESS ||
            got != sizeof record) return;
        const uint64_t ret = plain(record[1]), up = plain(record[0]);
        if (ret == 0) return;
        if (ret != last) frame(n, pid, "from", ret);
        last = ret;
        if (up <= fp) return;
        fp = up;
    }
}
#endif

// `mach_exception_raise`'s request, as `<mach/mach_exc.defs>` gives it.
#pragma pack(push, 4)
struct raise_request {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t thread, task;
    NDR_record_t ndr;
    exception_type_t exception;
    mach_msg_type_number_t code_count;
    int64_t codes[2];
};
#pragma pack(pop)
#define RAISE_ID 2405

// Notes the crash a message reports, while the process waits for it to be read. Not a
// SIGABRT, which ends every panic: its message is on standard error.
static void take(const struct raise_request *r) {
    if (r->header.msgh_id != RAISE_ID || r->header.msgh_size < sizeof *r || r->exception != EXC_CRASH ||
        r->code_count != 2) return;
    // The first code: the signal (bits 24 to 31), the exception that raised it (20 to 23) and
    // that exception's own first code; the second is that exception's second.
    const uint64_t first = (uint64_t)r->codes[0];
    const unsigned sig = first >> 24 & 0xff;
    if (sig == SIGABRT) return;
    int pid = -1;
    (void)pid_for_task(r->task.name, &pid);
    char name[64] = "";
    (void)proc_name(pid, name, sizeof name);
    static struct note n; // this thread's alone
    n.len = 0;
    line(&n, "%u\t%u\t%llu\t%llu\t%s\n", sig, (unsigned)(first >> 20 & 15), (unsigned long long)(first & 0xfffff),
         (unsigned long long)r->codes[1], name);
#ifdef __aarch64__
    frames(&n, pid, r->task.name, r->thread.name);
#endif
    pthread_mutex_lock(&notes.lock);
    const size_t slot = notes.count++ % KEPT;
    notes.kept[slot].pid = pid;
    notes.kept[slot].len = n.len;
    memcpy(notes.kept[slot].text, n.text, n.len);
    pthread_mutex_unlock(&notes.lock);
}

static void *receive(void *arg) {
    const mach_port_t port = (mach_port_t)(uintptr_t)arg;
    static union {
        mach_msg_header_t header;
        struct raise_request raise;
        char room[4096];
    } message;
    for (;;) {
        // The kernel drops a message too large for `message` itself.
        if (mach_msg(&message.header, MACH_RCV_MSG, 0, sizeof message, port, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL) !=
            MACH_MSG_SUCCESS) continue;
        take(&message.raise);
        // Lets the process go on to its end.
        mach_msg_destroy(&message.header);
    }
    return NULL;
}

// The kernel sends a dying process's crash to its task's exception port before the system's,
// and the processes a task starts inherit its ports, through `exec` too. The thread runs before
// the port is set and never blocks on anything else: a crashing process waits until its message
// is read, for good while the port lives and no one reads it.
bool kova_hosted_note_crashes(void) {
    const mach_port_t task = mach_task_self();
    mach_port_t port = MACH_PORT_NULL;
    if (mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS ||
        mach_port_insert_right(task, port, port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) return false;
    pthread_t thread;
    if (pthread_create(&thread, NULL, receive, (void *)(uintptr_t)port) != 0) return false;
    pthread_detach(thread);
    return task_set_exception_ports(task, EXC_MASK_CRASH | EXC_MASK_CORPSE_NOTIFY, port,
                                    (exception_behavior_t)(EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES), THREAD_STATE_NONE) == KERN_SUCCESS;
}

uint64_t kova_hosted_crash_mark(void) {
    pthread_mutex_lock(&notes.lock);
    const uint64_t count = notes.count;
    pthread_mutex_unlock(&notes.lock);
    return count;
}

size_t kova_hosted_crash_note(uint64_t *from, int32_t pid, uint8_t *out, size_t out_len) {
    size_t len = 0;
    pthread_mutex_lock(&notes.lock);
    if (notes.count > KEPT && *from < notes.count - KEPT) *from = notes.count - KEPT;
    while (len == 0 && *from < notes.count) {
        const size_t slot = (*from)++ % KEPT;
        if (notes.kept[slot].pid != pid || notes.kept[slot].len > out_len) continue;
        len = notes.kept[slot].len;
        memcpy(out, notes.kept[slot].text, len);
    }
    pthread_mutex_unlock(&notes.lock);
    return len;
}

size_t kova_hosted_shared_code(uint64_t at, uint8_t *out, size_t out_len) {
    size_t size = 0;
    const uintptr_t cache = (uintptr_t)_dyld_get_shared_cache_range(&size);
    Dl_info info;
    if (cache == 0 || at < cache || at - cache >= size || dladdr((const void *)(uintptr_t)at, &info) == 0) return 0;
    const char *slash = strrchr(info.dli_fname, '/');
    const char *image = slash != NULL ? slash + 1 : info.dli_fname;
    const int k = info.dli_sname == NULL
                      ? snprintf((char *)out, out_len, "%s", image)
                      : snprintf((char *)out, out_len, "%s`%s+0x%llx", image, info.dli_sname,
                                 (unsigned long long)(at - (uintptr_t)info.dli_saddr));
    return k > 0 && (size_t)k < out_len ? (size_t)k : 0;
}
#else
bool kova_hosted_note_crashes(void) {
    return false;
}

uint64_t kova_hosted_crash_mark(void) {
    return 0;
}

size_t kova_hosted_crash_note(uint64_t *from, int32_t pid, uint8_t *out, size_t out_len) {
    (void)from;
    (void)pid;
    (void)out;
    (void)out_len;
    return 0;
}

size_t kova_hosted_shared_code(uint64_t at, uint8_t *out, size_t out_len) {
    (void)at;
    (void)out;
    (void)out_len;
    return 0;
}
#endif
