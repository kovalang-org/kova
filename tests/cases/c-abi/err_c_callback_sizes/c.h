#include <stddef.h>
#include <stdint.h>

void output(void (*put)(size_t *));
void input(void (*read)(const size_t *, size_t));
void convert(size_t (*value)(size_t));
void wide(uint64_t (*value)(uint64_t));
void result(size_t (*value)(void));
void inspect(void (*read)(const size_t *));

struct totals { long long n; };
struct other { long long n; };
void view(void (*visit)(const struct totals *));
void update(void (*visit)(struct other *));
