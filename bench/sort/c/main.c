// Sort records by score, then id, with a comparison function: the same algorithm as the
// Kova program, List's push (lib/std/list.kova) and the slice's stable sort
// (lib/std/slice.kova), with no checks. The ceiling for what Kova's checks and
// representations cost.
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

enum { COUNT = 10000000, SCORES = 1000000 };

// A record to sort: its place in the input, and a score with many ties.
typedef struct {
    uint32_t id;
    uint32_t score;
} Record;

// Marsaglia's xorshift32: the same numbers, from the same seed, in every language.
static uint32_t xorshift32(uint32_t *state) {
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *state = x;
    return x;
}

// A growable array of records, as List: the room at least doubles when it grows.
typedef struct {
    Record *items;
    size_t count;
    size_t capacity;
} RecordList;

static void reserve(RecordList *xs, size_t n) {
    if (xs->capacity - xs->count >= n) {
        return;
    }
    size_t room = xs->capacity * 2;
    if (room < xs->count + n) {
        room = xs->count + n;
    }
    if (room < 4) {
        room = 4;
    }
    xs->items = realloc(xs->items, room * sizeof *xs->items);
    if (xs->items == NULL) {
        abort();
    }
    xs->capacity = room;
}

static void push(RecordList *xs, Record x) {
    if (xs->count == xs->capacity) {
        reserve(xs, 1);
    }
    xs->items[xs->count++] = x;
}

typedef bool (*Less)(Record a, Record b);

// The slice's stable sort, function for function: driftsort's design (runs in order kept,
// the stretches between them quicksorted, runs merged in powersort's order), with room for
// half the items.

// Insertion sort of v[0..n), whose first `sorted` items are in order.
static void insert_from(Record *v, size_t n, size_t sorted, Less less) {
    for (size_t i = sorted; i < n; i++) {
        if (less(v[i], v[i - 1])) {
            Record item = v[i];
            v[i] = v[i - 1];
            size_t j = i - 1;
            for (; j > 0 && less(item, v[j - 1]); j--) v[j] = v[j - 1];
            v[j] = item;
        }
    }
}

// The length of the run v[0..n) starts with, ascending or strictly descending (then
// reversed), if at least `least`, else 0.
static size_t leading_run(Record *v, size_t n, size_t least, Less less) {
    size_t k = 2;
    bool down = less(v[1], v[0]);
    if (down) {
        while (k < n && less(v[k], v[k - 1])) k++;
    } else {
        while (k < n && !less(v[k], v[k - 1])) k++;
    }
    if (k < least) return 0;
    if (down) {
        for (size_t i = 0; i < k / 2; i++) {
            Record x = v[i];
            v[i] = v[k - 1 - i];
            v[k - 1 - i] = x;
        }
    }
    return k;
}

// Merges the runs v[0..mid) and v[mid..n) through `room`, which holds the shorter.
static void merge_runs(Record *v, size_t n, size_t mid, Record *room, Less less) {
    if (mid == 0 || mid == n || !less(v[mid], v[mid - 1])) return;
    if (mid <= n - mid) {
        for (size_t k = 0; k < mid; k++) room[k] = v[k];
        size_t a = 0, b = mid, k = 0;
        while (a < mid && b < n) {
            bool right = less(v[b], room[a]);
            v[k++] = right ? v[b] : room[a];
            b += right;
            a += !right;
        }
        while (a < mid) v[k++] = room[a++];
    } else {
        size_t r = n - mid;
        for (size_t k = 0; k < r; k++) room[k] = v[mid + k];
        size_t a = mid, b = r, k = n;
        while (a > 0 && b > 0) {
            bool left = less(room[b - 1], v[a - 1]);
            v[--k] = left ? v[a - 1] : room[b - 1];
            a -= left;
            b -= !left;
        }
        while (b > 0) v[--k] = room[--b];
    }
}

static size_t median_of(const Record *v, size_t a, size_t b, size_t c, Less less) {
    bool x = less(v[a], v[b]);
    if (x == less(v[a], v[c])) return less(v[b], v[c]) != x ? c : b;
    return a;
}

// The median of v[a], v[b], v[c], each the first of e items, or from e = 8 on of the
// pseudo-medians of 3 eighths of those.
static size_t pseudo_median(const Record *v, size_t a, size_t b, size_t c, size_t e, Less less) {
    if (e >= 8) {
        size_t f = e / 8;
        a = pseudo_median(v, a, a + f * 4, a + f * 7, f, less);
        b = pseudo_median(v, b, b + f * 4, b + f * 7, f, less);
        c = pseudo_median(v, c, c + f * 4, c + f * 7, f, less);
    }
    return median_of(v, a, b, c, less);
}

static size_t pivot(const Record *v, size_t n, Less less) {
    size_t e = n / 8;
    return pseudo_median(v, 0, e * 4, e * 7, e, less);
}

// Those `less` puts before v[p] (with `equal`, not after it) first, in order, through room.
static size_t partition(Record *v, size_t n, Record *room, size_t p, bool equal, Less less) {
    size_t first = 0, back = n;
    for (size_t i = 0; i < n; i++) {
        bool before = equal ? !less(v[p], v[i]) : less(v[i], v[p]);
        back--;
        room[before ? first : back + first] = v[i];
        first += before;
    }
    for (size_t k = 0; k < first; k++) v[k] = room[k];
    for (size_t k = first, from = n; k < n; k++) v[k] = room[--from];
    return first;
}

static void merge_sort(Record *v, size_t n, Record *room, Less less) {
    for (size_t lo = 0; lo < n; lo += 24) insert_from(v + lo, n - lo < 24 ? n - lo : 24, 1, less);
    for (size_t width = 24; width < n; width *= 2)
        for (size_t lo = 0; lo + width < n; lo += 2 * width)
            merge_runs(v + lo, n - lo < 2 * width ? n - lo : 2 * width, width, room, less);
}

static void quicksort(Record *v, size_t n, Record *room, Less less) {
    size_t starts[128], ends[128], limits[128], waiting = 0, lo = 0, hi = n, limit = 0;
    for (size_t k = n; k > 1; k >>= 1) limit += 2;
    bool equal = false;
    for (;;) {
        if (hi - lo <= 24) {
            insert_from(v + lo, hi - lo, 1, less);
        } else if (limit == 0) {
            merge_sort(v + lo, hi - lo, room, less);
        } else {
            limit--;
            size_t p = pivot(v + lo, hi - lo, less);
            size_t left = partition(v + lo, hi - lo, room, p, equal, less);
            if (equal) {
                lo += left;
                equal = false;
            } else if (left == 0) {
                equal = true;
            } else {
                starts[waiting] = lo + left;
                ends[waiting] = hi;
                limits[waiting] = limit;
                waiting++;
                hi = lo + left;
            }
            continue;
        }
        if (waiting == 0) return;
        waiting--;
        lo = starts[waiting];
        hi = ends[waiting];
        limit = limits[waiting];
        equal = false;
    }
}

static size_t sqrt_about(size_t n) {
    size_t log = 0;
    while ((n >> (log + 1)) != 0) log++;
    size_t shift = (log + 1) / 2;
    return (((size_t)1 << shift) + (n >> shift)) / 2;
}

static uint64_t leading_zeros(uint64_t x) { return x == 0 ? 64 : (uint64_t)__builtin_clzll(x); }

static void drift(Record *v, size_t n, Record *room, size_t room_len, Less less) {
    uint64_t scale = (((uint64_t)1 << 62) + n - 1) / n;
    size_t least = n - n / 2 < 64 ? n - n / 2 : 64;
    if (n > 4096) least = sqrt_about(n);
    size_t lens[66];
    bool sorted[66];
    uint64_t depths[66];
    size_t top = 0, scan = 0, prev = 0;
    bool prev_sorted = true;
    for (;;) {
        size_t next = 0;
        bool next_sorted = true;
        uint64_t depth = 0;
        if (scan < n) {
            if (n - scan >= least) next = leading_run(v + scan, n - scan, least, less);
            if (next == 0) {
                next = n - scan < least ? n - scan : least;
                next_sorted = false;
            }
            depth = leading_zeros((scale * (2 * scan - prev)) ^ (scale * (2 * scan + next)));
        }
        while (top > 1 && depths[top - 1] >= depth) {
            size_t left = lens[top - 1], start = scan - prev - left;
            if (left + prev > room_len || sorted[top - 1] || prev_sorted) {
                if (!sorted[top - 1]) quicksort(v + start, left, room, less);
                if (!prev_sorted) quicksort(v + start + left, prev, room, less);
                merge_runs(v + start, left + prev, left, room, less);
                prev_sorted = true;
            } else {
                prev_sorted = false;
            }
            prev += left;
            top--;
        }
        lens[top] = prev;
        sorted[top] = prev_sorted;
        depths[top] = depth;
        top++;
        if (scan == n) break;
        scan += next;
        prev = next;
        prev_sorted = next_sorted;
    }
    if (!prev_sorted) quicksort(v, n, room, less);
}

static void sort(RecordList *xs, Less less) {
    const size_t n = xs->count;
    if (n <= 32) {
        insert_from(xs->items, n, 1, less);
        return;
    }
    Record *room = malloc((n - n / 2) * sizeof *room);
    if (room == NULL) {
        abort();
    }
    drift(xs->items, n, room, n - n / 2, less);
    free(room);
}

static bool by_score_then_id(Record a, Record b) {
    if (a.score != b.score) {
        return a.score < b.score;
    }
    return a.id < b.id;
}

// A polynomial hash of the ids in list order, modulo a prime: it changes when any two
// records swap places, and stays below 2^53, so JavaScript's numbers hold it exactly.
static uint64_t checksum(const RecordList *xs) {
    const uint64_t prime = 1000000007;
    uint64_t hash = 0;
    for (size_t i = 0; i < xs->count; i++) {
        hash = (hash * 31 + xs->items[i].id) % prime;
    }
    return hash;
}

int main(void) {
    uint32_t state = 2463534242u;
    RecordList xs = {0};
    for (uint32_t i = 0; i < COUNT; i++) {
        push(&xs, (Record){.id = i, .score = xorshift32(&state) % SCORES});
    }
    sort(&xs, by_score_then_id);
    printf("%llu\n", (unsigned long long)checksum(&xs));
    free(xs.items);
    return 0;
}
