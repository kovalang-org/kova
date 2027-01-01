#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { SIDE = 256, NODES = SIDE * SIDE, SOURCES = 16 };

typedef struct { uint32_t to, cost; } Edge;
typedef struct { uint64_t *heap; size_t size; } Queue;

static uint32_t state = 2463534242u;

static uint32_t next(void) {
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return state;
}

static void road(Edge *edges, uint32_t *n, uint32_t to) {
    uint32_t x = next();
    if (x % 8 != 0) edges[(*n)++] = (Edge){to, 1 + (x >> 3) % 30};
}

static void grid(uint32_t *offsets, Edge *edges) {
    uint32_t n = 0;
    offsets[0] = 0;
    for (uint32_t u = 0; u < NODES; u++) {
        if (u % SIDE != 0) road(edges, &n, u - 1);
        if (u % SIDE != SIDE - 1) road(edges, &n, u + 1);
        if (u >= SIDE) road(edges, &n, u - SIDE);
        if (u + SIDE < NODES) road(edges, &n, u + SIDE);
        if (next() % 256 == 0) edges[n++] = (Edge){next() % NODES, 100};
        offsets[u + 1] = n;
    }
}

static void push(Queue *q, uint64_t key) {
    size_t i = ++q->size;
    while (i > 1 && key < q->heap[i / 2]) {
        q->heap[i] = q->heap[i / 2];
        i /= 2;
    }
    q->heap[i] = key;
}

static uint64_t pop(Queue *q) {
    uint64_t *heap = q->heap;
    uint64_t top = heap[1], last = heap[q->size];
    size_t size = --q->size, i = 1;
    while (2 * i <= size) {
        size_t c = 2 * i;
        if (c < size && heap[c + 1] < heap[c]) {
            c += 1;
        }
        if (last <= heap[c]) break;
        heap[i] = heap[c];
        i = c;
    }
    heap[i] = last;
    return top;
}

int main(int argc, char **argv) {
    if (argc != 2 || strcmp(argv[1], "hand") != 0) return 2;
    Edge *edges = malloc(5 * NODES * sizeof(*edges));
    uint32_t *offsets = malloc((NODES + 1) * sizeof(*offsets));
    if (!edges || !offsets) return 1;
    grid(offsets, edges);
    uint32_t sources[SOURCES];
    for (size_t i = 0; i < SOURCES; i++) sources[i] = next() % NODES;

    Queue q = {calloc(offsets[NODES] + 2, sizeof(uint64_t)), 0};
    if (!q.heap) return 1;
    uint64_t checksum = 0, settled = 0;
    for (size_t i = 0; i < SOURCES; i++) {
        uint32_t *dist = malloc(NODES * sizeof(*dist));
        if (!dist) return 1;
        memset(dist, 0xff, NODES * sizeof(*dist));
        dist[sources[i]] = 0;
        push(&q, sources[i]);
        while (q.size) {
            uint64_t key = pop(&q);
            uint32_t u = (uint32_t)key, d = key >> 32;
            if (d != dist[u]) continue;
            settled++;
            checksum = checksum * 31 + key;
            for (uint32_t j = offsets[u]; j < offsets[u + 1]; j++) {
                Edge e = edges[j];
                uint32_t alt = d + e.cost;
                if (alt < dist[e.to]) {
                    dist[e.to] = alt;
                    push(&q, ((uint64_t)alt << 32) | e.to);
                }
            }
        }
        free(dist);
    }
    printf("%" PRIu64 " %" PRIu64 "\n", checksum, settled);
    free(q.heap);
    free(offsets);
    free(edges);
    return 0;
}
