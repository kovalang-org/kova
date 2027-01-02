#include "widen.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

typedef unsigned __int128 pair;
typedef struct kova_u256 words;
static const words value = {{1, 2, 3, UINT64_MAX}};
static const pair id = ((pair)7 << 64) | 9;

static words swap(pair x, words y) {
    assert(x == id && !memcmp(&y, &value, sizeof y));
    y.words[0] = 8;
    return y;
}

static pair next_pair(pair x) { return x + 1; }
static Token next_token(Token x) { ++x.id; return x; }

int main(void) {
    assert(sizeof(words) == 32 && offsetof(Amount, number) == 16);
    assert(sizeof(Amount) == 48 && sizeof(Entry) == 80);
    assert(widen_pair(id) == id && widen_pair(5) == 5);
    assert(widen_spill(1, 2, 3, 4, 5, 6, id, 1.25, 7) == id);
    words x = widen_words(value);
    Token t = {id};
    assert(widen_call_pair(next_pair, id) == id + 1);
    assert(widen_call_token(next_token, t).id == id + 1);
    assert(widen_token(t).id == id);
    Record r0 = {{value}};
    Record r1 = widen_record(r0);
    assert(!memcmp(&r1.fields.x, &value, sizeof value));
    words later = widen_stack(1, 2, 3, 4, 5, 6, 7, 8, 9, value, 10);
    assert(!memcmp(&later, &value, sizeof later));
    assert(widen_macro() == (((pair)1 << 100) | 3));
    words max = widen_max();
    assert(max.words[0] == UINT64_MAX && max.words[1] == UINT64_MAX);
    assert(max.words[2] == 0 && max.words[3] == 0);
    words imported = widen_import(id, value);
    assert(!memcmp(&imported, &value, sizeof imported));
    assert(!memcmp(&x, &value, sizeof x));
    words y = widen_call(swap, id, value);
    assert(y.words[0] == 8 && y.words[3] == UINT64_MAX);
    widen_store(&y, x);
    assert(!memcmp(&y, &value, sizeof y));
    Entry entry = {id, {6, value}, 1.25};
    Entry r = widen_entry(entry);
    assert(r.id == id && r.amount.tag == 6 && r.scale == 1.25);
    assert(!memcmp(&r.amount.number, &value, sizeof value));
    __int128 debt = -((__int128)1 << 100);
    assert(widen_difference(-4) == debt - 6);
    assert(widen_packed(1, 2, 3, 4, 5, 6, 7, 8, 9, 12, debt, 10, 11, 17) == debt - 17);
    struct kova_i256 neg = {{UINT64_MAX, 2, 3, UINT64_MAX - 8}};
    struct kova_i256 next = widen_increment(neg);
    assert(next.words[0] == 1 && next.words[1] == 3 && next.words[2] == 3 && next.words[3] == UINT64_MAX - 8);
    struct kova_i256 zero = {{0}};
    struct kova_i256 min = widen_increment(zero);
    assert(min.words[0] == 0 && min.words[1] == (uint64_t)((pair)debt >> 64));
    assert(min.words[2] == UINT64_MAX && min.words[3] == UINT64_MAX);
    puts("wide values match");
    return 0;
}
