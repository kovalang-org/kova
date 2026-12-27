struct bits { unsigned n : 1; };
struct __attribute__((packed)) direct { unsigned char tag; struct bits b; };
struct __attribute__((packed)) wrapper { struct bits values[1]; };
struct outer { unsigned char tag; struct wrapper w; };
struct __attribute__((aligned(4))) byte { unsigned char n; };
struct __attribute__((packed)) shifted { unsigned char tag; struct byte b; };

int read_direct(struct direct x);
struct outer make_outer(void);
int read_shifted(struct shifted x);
void step_at(struct direct *x);

struct __attribute__((packed)) plain { unsigned char tag; unsigned n; };
struct word { unsigned n; };
struct __attribute__((packed)) nested { unsigned char tag; struct word w; };
struct large { struct direct x; unsigned char pad[12]; };
struct plain step_plain(struct plain x);
struct nested step_nested(struct nested x);
struct wrapper step_wrapper(struct wrapper x);
struct large step_large(struct large x);
int read_wrapper(struct wrapper x);

// The second n is at byte five in both. Only the array splits the compilers.
struct __attribute__((packed)) item { unsigned n; unsigned char tag; };
struct array { struct item items[2]; };
struct pair { struct item first, second; };
int read_array(struct array x);
struct pair step_pair(struct pair x);
