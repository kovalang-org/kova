#include <stdint.h>

typedef int (*char_fn)(char byte);
typedef int (*byte_fn)(uint8_t byte);

static inline int call_char(char_fn callback) { return callback((char)200); }
static inline int call_byte(byte_fn callback) { return callback(200); }
