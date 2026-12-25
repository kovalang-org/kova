// The certificates that Windows trusts as roots for servers (`os::root_store`), for `std::tls`, which checks a server's
// chain itself. They are in a store, the user's own and the machine's together, not in a file, and Windows trusts many of
// them for less than all: some never for servers, some no more since a date, which is a property beside the certificate.
// Whatever Windows would refuse is left out.
#include <wincrypt.h>

// Microsoft's names for these properties, which mingw-w64's header lacks: from when on Windows no longer trusts what a root
// signs, and for which uses.
#define KOVA_CERT_NEW_REFUSED 126 // `CERT_NOT_BEFORE_FILETIME_PROP_ID`
#define KOVA_CERT_NEW_REFUSED_USES 127 // `CERT_NOT_BEFORE_ENHKEY_USAGE_PROP_ID`

// Whether Windows refuses what `c` signs for servers today. It still takes what `c` signed before the date; a list of roots
// can't say so, and leaving the root out errs on the safe side.
static bool kova_root_ended(const CERT_CONTEXT *c) {
    static const uint8_t server[] = {0x06, 0x08, 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01}; // 1.3.6.1.5.5.7.3.1 as DER
    FILETIME date, now;
    DWORD size = sizeof date;
    GetSystemTimeAsFileTime(&now);
    const bool dated = CertGetCertificateContextProperty(c, KOVA_CERT_NEW_REFUSED, &date, &size);
    if (dated && CompareFileTime(&date, &now) > 0) return false;
    uint8_t uses[2048];
    size = sizeof uses;
    if (!CertGetCertificateContextProperty(c, KOVA_CERT_NEW_REFUSED_USES, uses, &size)) return dated; // of every use
    for (DWORD i = 0; i + sizeof server <= size; i++)
        if (memcmp(uses + i, server, sizeof server) == 0) return true;
    return false;
}

// Whether Windows itself takes `c` for a server's root: it knows of every way to distrust one, the user's, a company's and
// Microsoft's own list, and by date and use. It asks nothing of the network for this.
static bool kova_root_trusted(const CERT_CONTEXT *c) {
    char *server = szOID_PKIX_KP_SERVER_AUTH;
    CERT_CHAIN_PARA want = {.cbSize = sizeof want, .RequestedUsage = {USAGE_MATCH_TYPE_AND, {1, &server}}};
    const CERT_CHAIN_CONTEXT *chain;
    if (kova_root_ended(c)) return false;
    if (!CertGetCertificateChain(NULL, c, NULL, NULL, &want, CERT_CHAIN_CACHE_ONLY_URL_RETRIEVAL | CERT_CHAIN_DISABLE_AUTH_ROOT_AUTO_UPDATE, NULL, &chain)) return false;
    const bool trusted = chain->TrustStatus.dwErrorStatus == 0;
    CertFreeCertificateChain(chain);
    return trusted;
}

KOVA_RT uint8_t kova_os_root_store(kova_string *out, const char *at) {
    // The user's view of the store, which has the machine's and a company's in it.
    const HCERTSTORE store = CertOpenStore(CERT_STORE_PROV_SYSTEM_W, 0, 0, CERT_SYSTEM_STORE_CURRENT_USER | CERT_STORE_READONLY_FLAG | CERT_STORE_OPEN_EXISTING_FLAG, L"ROOT");
    if (store == NULL) return kova_os_failure((kova_sys_error)GetLastError());
    size_t len = 0, cap = 65536;
    uint8_t *all = kova_alloc(cap, at);
    for (const CERT_CONTEXT *c = NULL; (c = CertEnumCertificatesInStore(store, c)) != NULL;) {
        if (!kova_root_trusted(c)) continue;
        const size_t size = c->cbCertEncoded;
        // One more for the NUL.
        while (cap - len <= size) {
            all = kova_resize(all, cap * 2, 1, at);
            cap *= 2;
        }
        memcpy(all + len, c->pbCertEncoded, size);
        len += size;
    }
    CertCloseStore(store, 0);
    all[len] = 0;
    kova_drop_string(out);
    *out = (kova_string){all, len, cap};
    return 0;
}
