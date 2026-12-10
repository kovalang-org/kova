# TLS handshake cases

Keep each group a separate case: hosted native tests lower and verify shared TLS code for each entry, and the sanitized-runtime build also does so if its combined build encounters a native decline. Keep the small groups with existing declines separate from the groups that can share one sanitized-runtime build.

| TLS 1.2 case | Coverage |
| --- | --- |
| `tls12` | ChaCha20-Poly1305 handshakes across key kinds and groups |
| `tls12_aes128` | AES-128-GCM handshakes across key kinds and groups |
| `tls12_aes256` | AES-256-GCM handshakes (SHA-384's PRF) across key kinds and groups |
| `tls12_flight` | Server flight, extensions, and client certificate request |
| `tls12_ccs` | Message ordering and record handling around ChangeCipherSpec |
| `tls12_client` | ClientHello and HTTPS integration |
| `tls12_refusals` | ServerHello refusals |
| `tls12_refusals_certificate` | Certificate and key-exchange refusals |

| TLS 1.3 case | Coverage |
| --- | --- |
| `tls13` | Initial handshake failures, timeout, and trust roots |
| `tls13_extensions` | EncryptedExtensions and BoGo compatibility |
| `tls13_flight` | Encrypted flight framing and message ordering |
| `tls13_flight_certificate` | Certificate validation and expiry |
| `tls13_flight_verify` | CertificateVerify and premature Finished |
| `tls13_hello` | ClientHello, ServerHello, and cancellation |
| `tls13_negotiation` | Version selection and hybrid key shares |
| `tls13_retry` | P-256 retry and ServerHello after retry |
| `tls13_retry_cookies` | Retry cookies and ClientHello length limits |
| `tls13_retry_refusals` | Invalid or repeated HelloRetryRequest |
| `tls13_retry_suites` | Cipher suites and retry transcript hashes |

The cases use private copies of the peer fixtures (a flat case package cannot import a sibling case). Keep changes to shared fixture behavior in sync across copies.
