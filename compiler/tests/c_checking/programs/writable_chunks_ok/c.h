struct runs { unsigned char data[4]; unsigned char other[4]; };

static inline unsigned char write_bytes(unsigned char *out) { return *out = 3; }
static inline unsigned char read_bytes(const unsigned char *bytes) { return *bytes; }
static inline void mix(unsigned char *out, const unsigned char *bytes) { *out = *bytes; }
static inline void write_two(unsigned char *first, unsigned char *second) { *first = *second = 2; }
