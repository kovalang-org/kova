// C takes a struct below 2^60 bytes (clang) or 2^63 (gcc); a value here is below 2^50.
struct big {
    char bytes[1ULL << 55];
};

struct refused {
    char bytes[1ULL << 61];
};
