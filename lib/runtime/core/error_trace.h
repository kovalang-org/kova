// Development-only error provenance. A result's tag is still a boolean in
// its low byte; its high bytes name a snapshot in the current task's log.
#define KOVA_ERROR_SITES 16
#define KOVA_ERROR_LOG_SLOTS 32

struct kova_error_trace {
    const char *sites[KOVA_ERROR_SITES];
    size_t count, omitted;
    bool expired;
};

struct kova_error_log {
    uint32_t last;
    struct kova_error_trace slots[KOVA_ERROR_LOG_SLOTS];
};

KOVA_LOCAL(struct kova_error_log, kova_root_errors)
#define kova_root_errors (*kova_root_errors_here())

static struct kova_error_log *kova_error_log(void) {
    const struct kova_task *t = kova_task_now;
    return t && t->error_log ? t->error_log : &kova_root_errors;
}

static void kova_error_read(struct kova_error_trace *out, uint32_t tag) {
    struct kova_error_log *log = kova_error_log();
    const uint32_t ticket = tag >> 8;
    if (ticket != 0 && ticket <= log->last && log->last - ticket < KOVA_ERROR_LOG_SLOTS) {
        *out = log->slots[ticket % KOVA_ERROR_LOG_SLOTS];
    } else {
        *out = (struct kova_error_trace){.expired = tag != 0};
    }
}

static uint32_t kova_error_save(const struct kova_error_trace *trace) {
    struct kova_error_log *log = kova_error_log();
    // Never reuse a ticket, even on a long-lived thread with a held result.
    if (log->last == UINT32_MAX >> 8) return 1;
    const uint32_t ticket = ++log->last;
    log->slots[ticket % KOVA_ERROR_LOG_SLOTS] = *trace;
    return (ticket << 8) | 1;
}

KOVA_RT uint32_t kova_error_trace_step(uint32_t from, const char *site) {
    struct kova_error_trace trace = {0};
    kova_error_read(&trace, from);
    if (trace.count < KOVA_ERROR_SITES) trace.sites[trace.count++] = site;
    else if (trace.omitted != SIZE_MAX) trace.omitted++;
    return kova_error_save(&trace);
}

static inline void kova_error_print(struct kova_diag *d, const struct kova_error_trace *trace) {
#ifdef KOVA_SYS_RELEASE_CHECKS_HEAP
    if (trace->count == 0 && !trace->expired) return;
#endif
    KOVA_DIAG_RECORD(d, kova_diag_text("error trace:\n"));
    if (trace->expired) KOVA_DIAG_RECORD(d, kova_diag_text("  earlier error sites unavailable\n"));
    for (size_t i = 0; i < trace->count; ++i)
        KOVA_DIAG_RECORD(d, kova_diag_text(trace->sites[i]));
    if (trace->omitted) {
        char count[KOVA_DIAG_DIGITS];
        KOVA_DIAG_RECORD(d, kova_diag_text("  ... "), kova_diag_uint(count, trace->omitted),
                         kova_diag_text(trace->omitted == 1 ? " site omitted\n" : " sites omitted\n"));
    }
}
