// A runtime in small: what the shipped one's object may hold, each once.
typedef __SIZE_TYPE__ size_t;
#define HIDDEN __attribute__((visibility("hidden")))

__attribute__((import_module("js"), import_name("write"))) void js_write(const char *text, size_t len);
extern int kova_main(int argument);
extern char __heap_base[], __stack_high[];

// Zeros, wide and aligned; an address and a function's in data; text.
static _Alignas(32) unsigned char block[64];
static int counter;
static const char greeting[] = "hello from C\n";
static const char *const texts[2] = {greeting, greeting + 6};
HIDDEN int kova_twice(int n) { return 2 * n; }
static int negate(int n) { return -n; }
static int (*volatile steps[2])(int) = {kova_twice, negate};

// A second name for a function, and one that another object may replace.
HIDDEN extern __typeof(kova_twice) kova_double __attribute__((alias("kova_twice")));
__attribute__((weak)) HIDDEN int kova_limit(void) { return 7; }

HIDDEN void kova_print(int which) {
    size_t len = 0;
    while (texts[which][len]) len += 1;
    js_write(texts[which], len);
}

HIDDEN int kova_count(int n) {
    counter += n;
    block[counter & 63] += 1;
    return counter + block[counter & 63] - 1;
}

// Dropped, so what it names needn't be there.
extern int absent(int n);
HIDDEN int kova_unused(int n) { return absent(n); }

__attribute__((export_name("run"))) int run(int argument) {
    int total = kova_main(argument);
    for (int i = 0; i < 2; i++) total = steps[i](total);
    if (steps[0] != kova_double) return -1;
    if (((size_t)__heap_base & 15) != 0 || (size_t)__heap_base < (size_t)__stack_high) return -2;
    if (((size_t)block & 31) != 0) return -3;
    return total + kova_limit();
}
