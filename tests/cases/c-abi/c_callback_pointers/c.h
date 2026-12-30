struct node;
typedef void *(*entry_fn)(void *);

void *start(void *p);
static inline const int *number(const int *p) { return p; }
static inline struct node *node(struct node *p) { return p; }
static inline int **slot(int **p) { return p; }
static inline entry_fn entry(entry_fn f) { return f; }

struct hooks {
    entry_fn start;
    const int *(*number)(const int *);
    struct node *(*node)(struct node *);
    int **(*slot)(int **);
    entry_fn (*entry)(entry_fn);
};

static inline int run(void *(*a)(void *), const int *(*b)(const int *),
                      struct node *(*c)(struct node *), int **(*d)(int **),
                      entry_fn (*e)(entry_fn)) {
    int n = 42, *p = &n;
    return a(p) == p && b(p) == p && c(0) == 0 && d(&p) == &p && e(a) == a;
}

static inline int fire(const struct hooks *h) {
    return run(h->start, h->number, h->node, h->slot, h->entry);
}

static inline int launch(void *(*entry)(void *), void *ctx) {
    return entry(ctx) == ctx;
}
