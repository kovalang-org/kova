/* foot without its window. pgo/pgo.c is foot's own: it replaces the window code by empty functions so that foot can be trained on
   files. It is included unchanged; only its main is not used. The settings below are the ones of term_init (terminal.c) and foot's
   defaults (config.c). */
#define main pgo_main
#include "pgo/pgo.c"
#undef main
#include "composed.h"
#include "grid.h"
#include "terminal.h"

/* Only a unit test inside terminal.c calls these; foot runs those tests at the start of a -D_DEBUG build, not included here. */
struct fdm *fdm_init(void) { return NULL; }
void fdm_destroy(struct fdm *fdm) { (void)fdm; }

static void utf8(uint32_t c) {
    if (c < 0x80) putchar((int)c);
    else if (c < 0x800) printf("%c%c", 0xC0 | c >> 6, 0x80 | (c & 63));
    else if (c < 0x10000) printf("%c%c%c", 0xE0 | c >> 12, 0x80 | (c >> 6 & 63), 0x80 | (c & 63));
    else printf("%c%c%c%c", 0xF0 | c >> 18, 0x80 | (c >> 12 & 63), 0x80 | (c >> 6 & 63), 0x80 | (c & 63));
}
static struct grid new_grid(int lines, int cols, int rows) {
    unsigned n = 1u << (32 - __builtin_clz((unsigned)lines)); /* as render_resize does */
    struct grid g = {.num_rows = (int)n, .num_cols = cols, .rows = calloc(n, sizeof(struct row *))};
    for (int i = 0; i < rows; i++) g.rows[i] = grid_row_alloc(cols, true);
    g.cur_row = g.rows[0];
    return g;
}
static int timer(void) { return timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC | TFD_NONBLOCK); } /* never waited on */
static struct config conf;
static struct wayland wayl;
static struct terminal term;

int main(int argc, const char *const *argv) {
    if (argc < 4) return 2;
    int cols = atoi(argv[1]), rows = atoi(argv[2]), quiet = argc > 4 && !strcmp(argv[4], "-q");
    int fd = open(argv[3], O_RDONLY);
    if (fd < 0) return 1;
    conf = (struct config){.title = "foot", .app_id = "foot", .tweak = {.delayed_render_lower_ns = 500000, .delayed_render_upper_ns = 16666666 / 2,
        .grapheme_shaping = true, .grapheme_width_method = GRAPHEME_WIDTH_DOUBLE, .sixel = true}, .scrollback = {.lines = 10000}};
    term = (struct terminal){.conf = &conf, .wl = &wayl, .window_title = strdup("foot"), .ptmx = -1, .slave = -1, .grid = &term.normal,
        .normal = new_grid(10000 + rows - 1, cols, rows), .alt = new_grid(rows, cols, rows), .scale = 1, .width = cols * 8, .height = rows * 15,
        .cols = cols, .rows = rows, .cell_width = 8, .cell_height = 15, .scroll_region = {0, rows}, .reverse_wrap = true, .auto_margin = true,
        .selection = {.coords = {{-1, -1}, {-1, -1}}, .pivot = {{-1, -1}, {-1, -1}}, .auto_scroll = {.fd = -1}}, .blink = {.fd = -1}, .cursor_blink = {.fd = -1},
        .meta = {true, true}, .num_lock_modifier = true, .bell_action_enabled = true, .grapheme_shaping = true,
        .render = {.scrollback_lines = 10000, .app_sync_updates = {.timer_fd = timer()}, .title = {.timer_fd = timer()}, .icon = {.timer_fd = timer()}, .app_id = {.timer_fd = timer()}},
        .delayed_render_timer = {.lower_fd = timer(), .upper_fd = timer()},
        .sixel = {.scrolling = true, .use_private_palette = true, .palette_size = SIXEL_MAX_COLORS, .max_width = SIXEL_MAX_WIDTH, .max_height = SIXEL_MAX_HEIGHT}};
    for (int c = 0; c < cols; c += 8) tll_push_back(term.tab_stops, c);
    term_update_ascii_printer(&term);
    tll_push_back(wayl.terms, &term);

    static uint8_t buf[65536];
    ssize_t n;
    while ((n = read(fd, buf, sizeof buf)) > 0) {
        vt_from_slave(&term, buf, (size_t)n);
        tll_free(term.normal.scroll_damage); /* what the window would have drawn */
        tll_free(term.alt.scroll_damage);
    }
    if (quiet) return 0;
    for (int r = 0; r < rows; r++) {
        const struct row *row = grid_row(term.grid, r);
        int end = 0;
        for (int x = 0; x < cols; x++) if (row->cells[x].wc && row->cells[x].wc != ' ' && row->cells[x].wc != '\t' && row->cells[x].wc < CELL_SPACER) end = x + 1;
        for (int x = 0, w; x < end; x += w) {
            const struct cell *c = &row->cells[x];
            for (w = 1; x + w < cols && row->cells[x + w].wc > CELL_SPACER; w++) {}
            const struct composed *co = c->wc >= CELL_COMB_CHARS_LO && c->wc <= CELL_COMB_CHARS_HI ? composed_lookup(term.composed, c->wc - CELL_COMB_CHARS_LO) : NULL;
            uint32_t first = co ? co->chars[0] : c->wc && c->wc < CELL_SPACER ? c->wc : ' ';
            if (first == '\t') first = ' '; /* foot remembers where a tab was */
            utf8(first);
            for (int i = 1; co && i < co->count; i++) utf8(co->chars[i]);
        }
        putchar('\n');
    }
    printf("cursor %d %d\n", term.grid->cursor.point.row, term.grid->cursor.point.col);
}
