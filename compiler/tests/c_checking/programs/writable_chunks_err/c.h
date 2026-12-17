unsigned char write_bytes(unsigned char *out);
unsigned char read_bytes(const unsigned char *bytes);
void mix(unsigned char *out, const unsigned char *bytes);
void read_then_write(const unsigned char *bytes, unsigned char *out);
void write_two(unsigned char *first, unsigned char *second);
unsigned char peek(const unsigned char *bytes, unsigned char after);
