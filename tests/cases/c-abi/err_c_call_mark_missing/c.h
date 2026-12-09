typedef int (*tick_fn)(void);
static inline int tick(void) { return 1; }
static inline int wrap(int n) { return n; }
