#include <stdbool.h>
#include <stdio.h>

// Defined in `vendor/chars.c`.
int same_char(char c, int n);
char char_of(int n);

// Each `same_` says whether C reads its first argument as `n` made its type; each `_of`
// gives `n` made its type.
static inline int same_char_inline(char c, int n) { return c == (char)n; }
static inline char char_of_inline(int n) { return (char)n; }
static inline int same_schar(signed char c, int n) { return c == (signed char)n; }
static inline signed char schar_of(int n) { return (signed char)n; }
static inline int same_uchar(unsigned char c, int n) { return c == (unsigned char)n; }
static inline unsigned char uchar_of(int n) { return (unsigned char)n; }
static inline int same_short(short c, int n) { return c == (short)n; }
static inline short short_of(int n) { return (short)n; }
static inline int same_ushort(unsigned short c, int n) { return c == (unsigned short)n; }
static inline unsigned short ushort_of(int n) { return (unsigned short)n; }
static inline int same_bool(bool b, int n) { return b == (n != 0); }
static inline bool bool_of(int n) { return n != 0; }

enum level : unsigned char { LEVEL_LOW = 1, LEVEL_HIGH = 200 };
static inline int same_level(enum level l, int n) { return l == (enum level)n; }
static inline enum level level_of(int n) { return (enum level)n; }
