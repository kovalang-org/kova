typedef int (*answer_fn)(void);
static inline int answer(void) { return 42; }
static inline void clear_number(int *n) { *n = 0; }
