// The Kova program's twin: the same inputs, kernels and output.
// `main edit|life|bfs`.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// edit: pairs of runs of a random text over four letters, each run 2,000 to 5,000 bytes long.
enum { TEXT_BYTES = 65536, PAIRS = 10, RUN_MIN = 2000, RUN_SPREAD = 3001 };
// life: a square grid of bytes, 1 alive and 0 dead, with a dead border.
enum { SIDE = 1024, GENERATIONS = 30 };
// bfs: each node has 0 to 16 edges to random nodes, 8 on average.
enum { NODES = 1048576, MAX_DEGREE = 16, SOURCES = 2 };
#define UNSEEN UINT32_MAX
static const char USAGE[] = "usage: index_loops edit|life|bfs\n";

// xorshift32, the generator every program of the benchmark shares.
static uint32_t state = 2463534242u;

static uint32_t next(void) {
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return state;
}

static size_t min(size_t a, size_t b) {
    return a < b ? a : b;
}

// Levenshtein distance: the fewest byte insertions, deletions and substitutions that turn `a` into `b`, from two
// rows of the table.
static size_t distance(const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len) {
    size_t *prev = malloc((b_len + 1) * sizeof *prev);
    size_t *cur = calloc(b_len + 1, sizeof *cur);
    for (size_t j = 0; j <= b_len; j++) prev[j] = j;
    for (size_t i = 0; i < a_len; i++) {
        cur[0] = i + 1;
        for (size_t j = 1; j <= b_len; j++) {
            size_t left = j - 1;
            size_t cost = a[i] != b[left];
            cur[j] = min(min(prev[j], cur[left]) + 1, prev[left] + cost);
        }
        size_t *row = prev;
        prev = cur;
        cur = row;
    }
    size_t result = prev[b_len];
    free(cur);
    free(prev);
    return result;
}

// One generation of Conway's Game of Life: writes `grid`'s next generation into `next` and returns how many cells
// are alive in it. Cells on the border stay dead.
static size_t step(const uint8_t *grid, uint8_t *next, size_t width, size_t height) {
    size_t alive = 0;
    for (size_t y = 1; y < height - 1; y++) {
        size_t row = y * width;
        for (size_t x = 1; x < width - 1; x++) {
            size_t i = row + x;
            uint8_t neighbours = grid[i - width - 1] + grid[i - width] + grid[i - width + 1] + grid[i - 1] + grid[i + 1] +
                                 grid[i + width - 1] + grid[i + width] + grid[i + width + 1];
            uint8_t cell = neighbours == 3 || (neighbours == 2 && grid[i] == 1);
            next[i] = cell;
            alive += cell;
        }
    }
    return alive;
}

// Breadth-first search of a graph in compressed sparse row form: node `u`'s edges go to
// the half-open range of `targets` from `offsets[u]` to `offsets[u + 1]`. Returns the sum of the distances from
// `source` to every node it reaches.
static uint64_t bfs(const uint32_t *offsets, const uint32_t *targets, size_t nodes, uint32_t source) {
    uint32_t *dist = malloc(nodes * sizeof *dist);
    uint32_t *queue = malloc(nodes * sizeof *queue);
    for (size_t i = 0; i < nodes; i++) dist[i] = UNSEEN;
    dist[source] = 0;
    queue[0] = source;
    size_t head = 0, tail = 1;
    uint64_t total = 0;
    while (head < tail) {
        uint32_t u = queue[head++];
        uint32_t d = dist[u] + 1;
        size_t end = offsets[u + 1];
        for (size_t k = offsets[u]; k < end; k++) {
            uint32_t v = targets[k];
            if (dist[v] == UNSEEN) {
                dist[v] = d;
                total += d;
                queue[tail++] = v;
            }
        }
    }
    free(queue);
    free(dist);
    return total;
}

// Folds one result into the checksum.
static uint64_t mix(uint64_t check, uint64_t result) {
    return check * 31 + result;
}

static long long nanos_since(const struct timespec *start) {
    struct timespec end;
    clock_gettime(CLOCK_MONOTONIC, &end);
    return (end.tv_sec - start->tv_sec) * 1000000000ll + (end.tv_nsec - start->tv_nsec);
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fputs(USAGE, stderr);
        return 2;
    }
    const char *kernel = argv[1];
    uint64_t check = 0;
    long long nanos;
    struct timespec start;
    // No result is reused: each pair of runs, each generation and each source is new input.
    if (strcmp(kernel, "edit") == 0) {
        uint8_t *text = malloc(TEXT_BYTES);
        for (size_t i = 0; i < TEXT_BYTES; i++) text[i] = 'a' + next() % 4;
        clock_gettime(CLOCK_MONOTONIC, &start);
        for (int pair = 0; pair < PAIRS; pair++) {
            size_t a_len = RUN_MIN + next() % RUN_SPREAD;
            size_t b_len = RUN_MIN + next() % RUN_SPREAD;
            size_t a_at = next() % (TEXT_BYTES - a_len);
            size_t b_at = next() % (TEXT_BYTES - b_len);
            check = mix(check, distance(text + a_at, a_len, text + b_at, b_len));
        }
        nanos = nanos_since(&start);
        free(text);
    } else if (strcmp(kernel, "life") == 0) {
        uint8_t *grid = calloc(SIDE * SIDE, 1);
        uint8_t *next_grid = calloc(SIDE * SIDE, 1);
        for (size_t y = 1; y < SIDE - 1; y++) {
            for (size_t x = 1; x < SIDE - 1; x++) grid[y * SIDE + x] = next() >> 31;
        }
        clock_gettime(CLOCK_MONOTONIC, &start);
        for (int generation = 0; generation < GENERATIONS; generation++) {
            check = mix(check, step(grid, next_grid, SIDE, SIDE));
            uint8_t *swap = grid;
            grid = next_grid;
            next_grid = swap;
        }
        nanos = nanos_since(&start);
        free(next_grid);
        free(grid);
    } else if (strcmp(kernel, "bfs") == 0) {
        uint32_t *offsets = malloc((NODES + 1) * sizeof *offsets);
        size_t capacity = (size_t)NODES * (MAX_DEGREE / 2), edges = 0;
        uint32_t *targets = malloc(capacity * sizeof *targets);
        offsets[0] = 0;
        for (size_t u = 0; u < NODES; u++) {
            uint32_t degree = next() % (MAX_DEGREE + 1);
            for (uint32_t k = 0; k < degree; k++) {
                if (edges == capacity) {
                    capacity *= 2;
                    targets = realloc(targets, capacity * sizeof *targets);
                }
                targets[edges++] = next() % NODES;
            }
            offsets[u + 1] = edges;
        }
        clock_gettime(CLOCK_MONOTONIC, &start);
        for (int source = 0; source < SOURCES; source++) {
            check = mix(check, bfs(offsets, targets, NODES, next() % NODES));
        }
        nanos = nanos_since(&start);
        free(targets);
        free(offsets);
    } else {
        fputs(USAGE, stderr);
        return 2;
    }
    printf("%llu %lld\n", (unsigned long long)check, nanos);
    return 0;
}
