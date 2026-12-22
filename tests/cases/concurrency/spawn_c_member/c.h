typedef union { long long whole; double part; } number_t;
typedef struct { number_t value; long long count; } entry_t;
typedef struct { struct { long long left; long long right; }; long long count; } pair_t;
