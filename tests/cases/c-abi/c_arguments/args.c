#include "c.h"
#include <stdarg.h>
#include <stdlib.h>
Color GetColor(unsigned x) { return (Color){x >> 24, x >> 16, x >> 8, x}; }
void ClearBackground(Color c) {
    if (c.r != 0x12 || c.g != 0x23 || c.b != 0x42 || c.a != 255) abort();
}
static unsigned char data = 7;
AudioStream stream(void) { return (AudioStream){&data, 3}; }
bool IsAudioStreamProcessed(AudioStream s) { return s.buffer == &data && s.count == 3; }
void show(unsigned char *pixels) { ++*pixels; }
int sum(AudioStream s, int n, ...) {
    va_list args;
    va_start(args, n);
    int total = s.count + n + va_arg(args, int);
    total += *va_arg(args, const char *);
    total += *va_arg(args, unsigned char *);
    va_end(args);
    return total;
}
unsigned char *buffer(void) { return &data; }
static int turn;
int next(void) { return ++turn; }
Frame frame(void) {
    return (Frame){next(), 0x123456789abcdef0ULL, {{1}, {2}, {3, 4, 5, 6}}};
}
void present(Frame a, int n, Frame b) {
    if (a.tag != 1 || n != 2 || b.tag != 3 || a.wide != 0x123456789abcdef0ULL ||
        b.wide != a.wide || a.colors[1].r != 2 || b.colors[2].a != 6) abort();
}
