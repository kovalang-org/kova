struct at_limit { unsigned char tag, bytes[(1ULL << 50) - 1]; };
struct above_limit { unsigned char tag, bytes[1ULL << 50]; };
struct below_limit { unsigned char tag, bytes[(1ULL << 50) - 2]; };
