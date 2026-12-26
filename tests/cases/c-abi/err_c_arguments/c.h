typedef struct { unsigned char *data; int n; } Stream;
int count(Stream s);
int extra(int n, ...);
void show(unsigned char *pixels);
void pair(unsigned char *a, unsigned char *b);
void display(unsigned char *pixels, int width);
void check(Stream s, int n);
void update(Stream before, Stream *after);
void inspect(const unsigned char *data);
