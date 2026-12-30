#include <Kova_probe/Kova_probe.h>
#include <Security/Security.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// Control for a simulator that retains trust across a keychain reset. Ask Security
// directly, without Kova, about the same local server's one-certificate chain.
static void control(void) {
    static const UInt8 bytes[] = {LEAF_BYTES};
    CFDataRef der = CFDataCreate(NULL, bytes, sizeof bytes);
    SecCertificateRef cert = SecCertificateCreateWithData(NULL, der);
    SecPolicyRef policy = SecPolicyCreateSSL(true, CFSTR("127.0.0.1"));
    CFDateRef date = CFDateCreate(NULL, CFAbsoluteTimeGetCurrent());
    SecTrustRef trust = NULL;
    if (!cert || !policy || !date || SecTrustCreateWithCertificates(cert, policy, &trust) ||
        SecTrustSetVerifyDate(trust, date) || SecTrustSetNetworkFetchAllowed(trust, false)) abort();
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    bool ok = SecTrustEvaluateWithError(trust, NULL);
    printf("SecTrust: %d (%llu ns)\n", ok, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start);
    CFRelease(trust);
    CFRelease(date);
    CFRelease(policy);
    CFRelease(cert);
    CFRelease(der);
}

// An app that calls from its global queue can hold every thread the queue may have. The calls must
// still end: none may wait for work that needs one of those threads.
static void many(const char *url) {
    __block atomic_int answered = 0;
    dispatch_group_t group = dispatch_group_create();
    for (int i = 0; i < 200; i++)
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            if (https_read((char *)url, strlen(url))) answered++;
        });
    bool stuck = dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
    printf("many: %d answered%s\n", answered, stuck ? ", stuck" : "");
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "many")) {
        many(argv[2]);
        return 0;
    }
    for (int i = 1; i < argc; i++) printf("read %s: %u\n", argv[i], https_read(argv[i], strlen(argv[i])));
    control();
}
