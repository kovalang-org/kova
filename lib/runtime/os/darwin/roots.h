// iOS can approve a particular path, not enumerate its trusted roots. Keep the two
// operations distinct even though they share the runtime entry points (std::os).
#define KOVA_SYS_ROOT_STORE 1
#define KOVA_SYS_ROOT_FOR 1

KOVA_RT uint8_t kova_os_root_store(kova_string *out, const char *at) {
    (void)out, (void)at;
    return 254; // ROOTS_BY_PATH
}

struct kova_ios_trust {
    const struct kova_native_bytes *question;
    CFDataRef approved[10];
    size_t size;
};

static void *kova_ios_evaluate(void *context) {
    struct kova_ios_trust *job = context;
    const uint8_t *p = job->question->items;
    size_t left = job->question->count;
    if (left < 13) return NULL;
    uint64_t seconds;
    uint32_t nanos;
    memcpy(&seconds, p, 8);
    memcpy(&nanos, p + 8, 4);
    nanos = CFSwapInt32BigToHost(nanos);
    const size_t length = p[12];
    if (nanos >= 1000000000 || !length || length > left - 13 || memchr(p + 13, 0, length)) return NULL;
    const CFAbsoluteTime when = (int64_t)CFSwapInt64BigToHost(seconds) - kCFAbsoluteTimeIntervalSince1970 + nanos * 1e-9;
    CFStringRef name = CFStringCreateWithBytes(NULL, p + 13, length, kCFStringEncodingASCII, false);
    CFDateRef date = CFDateCreate(NULL, when);
    SecPolicyRef policy = name ? SecPolicyCreateSSL(true, name) : NULL;
    CFMutableArrayRef sent = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    SecTrustRef trust = NULL;
    CFArrayRef path = NULL;
    if (!policy || !date || !sent) goto done;
    p += 13 + length;
    left -= 13 + length;
    if (!left || left > 65535) goto done;
    while (left) {
        if (left < 2 || CFArrayGetCount(sent) >= 10) goto done;
        const size_t n = p[0] * 256 + p[1];
        if (!n || n > left - 2) goto done;
        CFDataRef data = CFDataCreate(NULL, p + 2, n);
        if (!data) goto done;
        SecCertificateRef cert = SecCertificateCreateWithData(NULL, data);
        CFRelease(data);
        if (!cert) goto done;
        CFArrayAppendValue(sent, cert);
        CFRelease(cert);
        p += 2 + n;
        left -= 2 + n;
    }
    // Even a refused site can yield a complete chain. Never inspect it on failure.
    if (SecTrustCreateWithCertificates(sent, policy, &trust) != errSecSuccess || !trust ||
        SecTrustSetVerifyDate(trust, date) != errSecSuccess ||
        SecTrustSetNetworkFetchAllowed(trust, false) != errSecSuccess ||
        !SecTrustEvaluateWithError(trust, NULL)) goto done;
    path = SecTrustCopyCertificateChain(trust);
    if (!path || CFArrayGetCount(path) < 2 || CFArrayGetCount(path) > 10) goto done;
    size_t size = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(path); ++i) {
        job->approved[i] = SecCertificateCopyData((SecCertificateRef)CFArrayGetValueAtIndex(path, i));
        if (!job->approved[i]) goto done;
        size_t n = CFDataGetLength(job->approved[i]);
        if (!n || n > 65535 - size) goto done;
        size += n;
    }
    job->size = size;
done:
    if (path) CFRelease(path);
    if (trust) CFRelease(trust);
    if (sent) CFRelease(sent);
    if (policy) CFRelease(policy);
    if (date) CFRelease(date);
    if (name) CFRelease(name);
    return NULL;
}

KOVA_RT bool kova_os_root_for(const struct kova_native_bytes *chain, kova_string *out, const char *at) {
    // A library may be called on the app's main thread, where Security mustn't evaluate. Not a
    // dispatch queue: its threads are capped, so once callers waiting here hold them all, the
    // evaluations they wait for would never start. The thread's end also frees what Security
    // autoreleased. This task's CPU slot goes to another task meanwhile.
    struct kova_ios_trust job = {.question = chain};
    struct kova_sys_thread worker;
    struct kova_cpu_slots *cpu = kova_cpu_pause();
    const bool ran = kova_sys_thread_start(&worker, 0, kova_ios_evaluate, &job) == 0;
    // The thread borrows this frame: never leave it while the thread may run.
    if (ran && kova_sys_thread_join(&worker) != 0) kova_panic("can't join the thread that checks a server's certificate", at);
    kova_cpu_resume(cpu);
    uint8_t *bytes = job.size ? kova_alloc(job.size + 1, at) : NULL;
    size_t offset = 0;
    for (size_t i = 0; i < 10 && job.approved[i]; ++i) {
        CFDataRef data = job.approved[i];
        if (bytes) {
            size_t n = CFDataGetLength(data);
            memcpy(bytes + offset, CFDataGetBytePtr(data), n);
            offset += n;
        }
        CFRelease(data);
    }
    if (!bytes) return false;
    bytes[offset] = 0;
    kova_drop_string(out);
    *out = (kova_string){bytes, offset, offset + 1};
    return true;
}
