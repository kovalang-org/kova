struct sample {
    enum kind { FIRST = 23 } item;
    enum { SECOND = FIRST + 1 } other;
};

static inline int valid(struct sample s) {
    return s.item == FIRST && s.other == SECOND;
}
