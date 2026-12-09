// Not HACL*: a function that takes its name.
int Hacl_Hash_SHA2_hash_256(void) { return 7; }
// Not mlkem-native: a function that takes the name of its SHA-3 in `std`'s C.
int std_mlkem_sha3_256(void) { return 8; }
// `kova_`, as mlkem-native's SHA-3 was named in `std`'s C before it was `std_mlkem`.
int kova_mlkem_sha3_256(void) { return 9; }
