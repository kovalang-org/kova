// Past the largest array that clang takes.
struct refused {
    char bytes[1ULL << 61];
};
