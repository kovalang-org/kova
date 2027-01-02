typedef unsigned __int128 number;
typedef struct { number n; } box;
static inline number boxed(int a, int b, int c, int d, int e, box x, int z) { return x.n + z; }
static inline number early(number x, int a, int b, int c, int d, int e) { return x + e; }
number split(int, int, int, int, int, number);
typedef number (*reader)(int, int, int, int, int, number);
number read_with(reader f);
reader get_reader(void);
struct large { number items[2]; };
struct large triple(number, number, number);
static inline number mixed(int a, int b, double scale, int d, int e, int f, number x) {
    return x + a + b + (int)scale + d + e + f;
}
