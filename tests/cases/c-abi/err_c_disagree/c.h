// Aro defines `__ARO_EMULATE__`; the C compiler doesn't.
#ifdef __ARO_EMULATE__
#define WIDTH 1
#else
#define WIDTH 2
#endif
int abs(int);
// What a pointer parameter points to, which the two read at other widths: C would write 8
// bytes into a 4-byte `i32`.
#ifdef __ARO_EMULATE__
typedef int count_t;
#else
typedef long count_t;
#endif
void set_count(count_t *n);

// The ABI width and sign agree, but the typedef does not name the same C type.
#ifdef __ARO_EMULATE__
typedef long long rank_t;
#else
typedef long rank_t;
#endif
static inline rank_t add_one(rank_t n) { return n + 1; }

#ifdef __ARO_EMULATE__
typedef long long *rank_ptr_t;
typedef unsigned long long result_rank_t;
#else
typedef long *rank_ptr_t;
typedef unsigned long result_rank_t;
#endif
static inline void set_rank(rank_ptr_t n) { *n = 1; }
static inline const result_rank_t *read_rank(void) { return 0; }
