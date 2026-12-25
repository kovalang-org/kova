struct pair {
    long long a, b;
};

typedef long long (*step_fn)(long long);

static inline long long pair_sum(struct pair p, double scale, int n, long long last) {
    return (long long)((double)(p.a + p.b) * scale) + n + last;
}

static inline long long run_step(step_fn step, long long n) {
    return step(n);
}
