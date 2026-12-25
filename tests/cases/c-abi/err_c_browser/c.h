#include <stddef.h>
#include <stdint.h>
struct exact { long double value; };
struct holder { int n; struct exact items[2]; };
union either { double d; long double value; };
struct exact exact_of(double n);
double exact_read(struct exact e);
double holder_read(struct holder h);
double either_read(union either e);
double exact_look(const struct exact *e);
typedef double (*read_fn)(struct exact e);
double exact_call(read_fn f);

size_t grow(size_t n);
long keep(long n);
unsigned int twice(unsigned int n);
void sizes(size_t *out);
void counts(unsigned int *out);
typedef size_t (*size_fn)(size_t n);
size_t apply(size_fn f);
typedef void (*sizes_fn)(size_t *out);
void each(sizes_fn f);
typedef void (*longs_fn)(long *out);
void longs(longs_fn f);
