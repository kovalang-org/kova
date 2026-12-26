#include <stdbool.h>
typedef struct { unsigned char r, g, b, a; } Color;
Color GetColor(unsigned rgba);
void ClearBackground(Color color);
typedef struct { unsigned char *buffer; unsigned count; } AudioStream;
AudioStream stream(void);
bool IsAudioStreamProcessed(AudioStream s);
void show(unsigned char *pixels);
static inline int first(const unsigned char *p) { return *p; }
static inline int label(const char *p) { return *p; }
static inline int count(AudioStream s) { return s.count; }
int sum(AudioStream s, int n, ...);
unsigned char *buffer(void);
static inline int red(Color c) { return c.r; }
static inline int number(int x) { return x; }
typedef struct { unsigned char tag; unsigned long long wide; Color colors[3]; } Frame;
Frame frame(void);
int next(void);
void present(Frame a, int n, Frame b);
