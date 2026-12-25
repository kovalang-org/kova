# Security

Report a security problem privately, through GitHub's private vulnerability reporting: the repository's **Security** tab, then **Report a vulnerability**. Do not open a public issue for it.

Kova is experimental and nothing in it has been audited. In particular, the TLS protocol code in `std::tls` and the certificate checks in `std::x509` are Kova's own. Although the cryptographic primitives under them are vendored, formally verified C (HACL\*, fiat-crypto, Vale, mlkem-native; the SHA-256 block function in the CPU's own instructions, and AES-GCM on arm64 and on x86-64 CPUs without the instructions Vale's needs, are widely used C that isn't verified), the code that combines them is not.

Reports are welcome all the same, and so are reports of a program Kova accepts that reads or writes memory it should not.
