# Security

Report a security problem privately, through GitHub's private vulnerability reporting: the repository's **Security** tab, then **Report a vulnerability**. Don't open a public issue for it.

Kova is experimental and nothing in it has been audited. In particular, the TLS protocol code in `std::tls` and the certificate checks in `std::x509` are Kova's own. The cryptographic primitives under them are vendored, formally verified C (HACL\*, fiat-crypto, Vale, mlkem-native), but the code that combines them is not. Don't rely on it to protect anything yet.

Reports are welcome all the same, and so are reports of a program Kova accepts that reads or writes memory it shouldn't.
