typedef int (*char_fn)(char byte);

static inline int call_char(char_fn callback) { return callback((char)200); }
