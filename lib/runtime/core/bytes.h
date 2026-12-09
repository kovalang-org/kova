// The C layout of `List<u8>`, also used by runtime byte buffers. The compiler writes it, so its
// integers are fixed-width (`kova_string`).
struct kova_bytes {
    void *f_items;
    uint64_t f_count;
    uint64_t f_capacity;
    uint64_t f_gap;
};

// `ptr::read_bytes(p, n)`: own the copy, never a view into C's memory.
KOVA_FN struct kova_bytes kova_read_bytes(const void *p, size_t n, const char *at) {
    if (n == 0) return (struct kova_bytes){0};
    if (p == NULL) kova_panic("ptr::read_bytes cannot read a nonempty buffer from null", at);
    void *copy = kova_alloc(n, at);
    memcpy(copy, p, n);
    return (struct kova_bytes){copy, n, n, 0};
}

// Also used when a call takes a list's items but the caller frees its allocation.
KOVA_FN void *kova_list_base(void *items, size_t gap, size_t size) {
    return gap == 0 ? items : (uint8_t *)items - gap * size;
}

KOVA_FN void kova_bytes_free(struct kova_bytes o) { free(kova_list_base(o.f_items, o.f_gap, 1)); }

KOVA_FN size_t kova_bytes_tail_room(const struct kova_bytes *o) {
    return o->f_capacity - o->f_count - o->f_gap;
}

KOVA_FN void kova_bytes_compact(struct kova_bytes *o) {
    if (o->f_gap == 0) return;
    void *base = kova_list_base(o->f_items, o->f_gap, 1);
    kova_copy(base, o->f_items, o->f_count);
    o->f_items = base;
    o->f_gap = 0;
}

KOVA_FN void kova_bytes_reserve(struct kova_bytes *o, size_t n) {
    if (kova_bytes_tail_room(o) >= n) return;
    const char *at = "a value being formatted";
    if (n > SIZE_MAX - o->f_count) kova_panic("out of memory", at);
    size_t least = o->f_count + n;
    if (o->f_gap >= o->f_count && least <= o->f_capacity) {
        kova_bytes_compact(o);
        return;
    }
    size_t room = o->f_capacity <= SIZE_MAX / 2 ? o->f_capacity * 2 : o->f_capacity;
    if (room < least) room = least;
    if (room < 4) room = 4;
    if (o->f_gap == 0) {
        o->f_items = kova_resize(o->f_items, room, 1, at);
    } else if (room == o->f_capacity) {
        kova_bytes_compact(o);
    } else {
        void *items = kova_resize(NULL, room, 1, at);
        kova_copy(items, o->f_items, o->f_count);
        kova_bytes_free(*o);
        o->f_items = items;
        o->f_gap = 0;
    }
    o->f_capacity = room;
}

KOVA_FN void kova_put(struct kova_bytes *o, const void *p, size_t n) {
    if (n == 0) return;
    kova_bytes_reserve(o, n);
    memcpy((uint8_t *)o->f_items + o->f_count, p, n);
    o->f_count += n;
}

KOVA_FN void kova_puts(struct kova_bytes *o, const char *s) { kova_put(o, s, strlen(s)); }
KOVA_FN void kova_putc(struct kova_bytes *o, char c) { kova_put(o, &c, 1); }

// `String.from(own list)`: the bytes as an owned string,
// which takes over the allocation, with the NUL after them that the length doesn't count.
// A full list grows by that one byte alone; otherwise keep its existing capacity.
KOVA_FN kova_string kova_bytes_string(struct kova_bytes o) {
    if (o.f_count == 0) {
        kova_bytes_free(o);
        return KOVA_STRING("", 0);
    }
    kova_bytes_compact(&o);
    if (o.f_capacity == o.f_count) {
        const char *at = "a value being formatted";
        if (o.f_count == SIZE_MAX) kova_panic("out of memory", at);
        o.f_capacity = o.f_count + 1;
        o.f_items = kova_resize(o.f_items, o.f_capacity, 1, at);
    }
    ((uint8_t *)o.f_items)[o.f_count] = 0;
    return (kova_string){o.f_items, o.f_count, o.f_capacity};
}

// A byte-order read consumes exactly one field, not a prefix of a longer slice.
KOVA_RT_COLD kova_endian_length(size_t want, size_t got, const char *at) {
    char reason[96];
    snprintf(reason, sizeof reason, "byte-order read needs exactly %zu bytes, got %zu", want, got);
    kova_panic(reason, at);
}
