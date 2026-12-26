// Calls the library of this case through cache.h.
#include <stddef.h>
#include <stdio.h>
#if __has_feature(address_sanitizer)
#include <sanitizer/lsan_interface.h>
#endif

#include "cache.h"

// The layout the library gives its `export c struct`s, in drops.kova's words.
_Static_assert(sizeof(Rect) == 20 && offsetof(Rect, max) == 8 && offsetof(Rect, filled) == 16, "Rect");
_Static_assert(offsetof(Sample, b) == 8 && offsetof(Sample, c) == 16 && offsetof(Sample, d) == 18 &&
                   offsetof(Sample, e) == 24 && offsetof(Sample, f) == 40 && sizeof(Sample) == 48,
               "Sample");

int main(void) {
    Cache *cache = cache_new(2);
    printf("cache_new(0) is NULL: %d\n", cache_new(0) == NULL);
    int32_t a = cache_put(cache, "a", 1, "1", 1);
    int32_t b = cache_put(cache, "b", 1, "2", 1);
    int32_t c = cache_put(cache, "c", 1, "3", 1);
    printf("put: %d %d %d\n", a, b, c);
    printf("size: %zu\n", cache_size(cache));
    // Given up and handed back: `cache` is no longer C's.
    Cache *renewed = cache_renew(cache);
    printf("renewed size: %zu\n", cache_size(renewed));
    cache_clear(renewed);
    printf("cleared size: %zu, or: %zu %zu\n", cache_size(renewed), cache_size_or(renewed, 7), cache_size_or(NULL, 7));
    cache_free(renewed);
    cache_free(NULL);

    Shape *shape = shape_square(3);
    printf("shape: %u\n", shape_area(shape));
    shape_free(shape);

    Counter *counter = counter_new();
    counter_add(counter, 2);
    printf("counter: %llu\n", (unsigned long long)counter_add(counter, 3));
    counter_free(counter);

    Rect r = rect_of(2, 3);
    rect_fill(&r, 1);
    printf("rect: %d %d %d %d %d, area %lld, size %zu\n", r.min.x, r.min.y, r.max.x, r.max.y, r.filled,
           (long long)rect_area(r), sizeof(Rect));

    // Each `Closer` dropped once, the tracker counting.
    Tracker *t = tracker_new();
    closer_free(closer_new(t, "a", 1));
    printf("closed after free: %u\n", tracker_closed(t));
    closer_free(NULL);
    Closer *bb = closer_new(t, "bb", 2);
    closer_replace(t, bb);
    printf("closed after replace: %u, len %zu\n", tracker_closed(t), closer_len(bb));
    Closer *renewed_closer = closer_renew(bb);
    printf("closed after renew: %u, len %zu\n", tracker_closed(t), closer_len(renewed_closer));
    Bag *bag = bag_new();
    printf("bag: %zu\n", bag_add(bag, renewed_closer));
    printf("closed after bag_add: %u\n", tracker_closed(t));
    bag_free(bag);
    printf("closed after bag_free: %u\n", tracker_closed(t));
    printf("maybe not: %d\n", closer_maybe(t, false) == NULL);
    Closer *m = closer_maybe(t, true);
    printf("maybe: %zu\n", closer_len(m));
    closer_free(m);
    printf("closed at the end: %u\n", tracker_closed(t));
    tracker_free(t);

    Sample x = sample_of(3);
    printf("sample: %u %g %d %d %d %llu %g, sum %g\n", x.a, x.b, x.c, x.d, x.e.x, (unsigned long long)x.e.y, x.f,
           sample_sum(x));

    Kept *kept = outside_new(4);
    printf("outside: %u\n", outside_n(kept));
    outside_free(kept);
    fflush(stdout);

#if __has_feature(address_sanitizer)
    // Everything given up so far is freed: the stale handle below ends the run before the leak
    // check at exit. Its second drop reads the freed payload before it can free the box again.
    __lsan_do_leak_check();

    // A handle given up twice.
    Counter *twice = counter_new();
    counter_free(twice);
    counter_free(twice);
#endif
    return 0;
}
