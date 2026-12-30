struct a {
    char pad;
    struct b { int x; } m;
};

static inline struct b member(struct a v) { return v.m; }
