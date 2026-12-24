#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "vterm.h"

/* libvterm keeps no scrollback: it hands each line that leaves the screen to the program using it. This is what Neovim does with
   it: a copy of the cells in a list of 10,000 lines (terminal.c, term_sb_push), here a ring; the oldest line's memory is reused. */
#define SB 10000
typedef struct { size_t cols; VTermScreenCell cells[]; } Line;
static Line *sb[SB];
static size_t sb_at;
static int push(int cols, const VTermScreenCell *cells, void *user) {
    (void)user;
    Line *l = sb[sb_at];
    if (!l || l->cols != (size_t)cols) {
        free(l);
        l = malloc(sizeof *l + (size_t)cols * sizeof *cells);
        if (!l) abort();
        l->cols = (size_t)cols;
        sb[sb_at] = l;
    }
    memcpy(l->cells, cells, (size_t)cols * sizeof *cells);
    sb_at = (sb_at + 1) % SB;
    return 1;
}

static void utf8(uint32_t c) {
    if (c < 0x80) putchar((int)c);
    else if (c < 0x800) printf("%c%c", 0xC0 | c >> 6, 0x80 | (c & 63));
    else if (c < 0x10000) printf("%c%c%c", 0xE0 | c >> 12, 0x80 | (c >> 6 & 63), 0x80 | (c & 63));
    else printf("%c%c%c%c", 0xF0 | c >> 18, 0x80 | (c >> 12 & 63), 0x80 | (c >> 6 & 63), 0x80 | (c & 63));
}
int main(int argc, char **argv) {
    if (argc < 4) return 2;
    int cols = atoi(argv[1]), rows = atoi(argv[2]), quiet = argc > 4 && !strcmp(argv[4], "-q");
    int fd = open(argv[3], O_RDONLY);
    if (fd < 0) return 1;
    VTerm *vt = vterm_new(rows, cols);
    vterm_set_utf8(vt, 1);
    VTermScreen *s = vterm_obtain_screen(vt);
    static const VTermScreenCallbacks cb = {.sb_pushline = push};
    vterm_screen_set_callbacks(s, &cb, NULL);
    vterm_screen_enable_altscreen(s, 1);
    vterm_screen_set_damage_merge(s, VTERM_DAMAGE_SCROLL);
    vterm_screen_reset(s, 1);
    static char buf[65536];
    ssize_t n;
    while ((n = read(fd, buf, sizeof buf)) > 0) {
        vterm_input_write(vt, buf, (size_t)n);
        vterm_output_read(vt, (char[4096]){0}, 4096); /* replies, thrown away */
    }
    vterm_screen_flush_damage(s);
    if (quiet) return 0;
    for (int r = 0; r < rows; r++) {
        int end = 0;
        VTermScreenCell c;
        for (int x = 0; x < cols; x += c.width > 0 ? c.width : 1) {
            vterm_screen_get_cell(s, (VTermPos){r, x}, &c);
            if (c.chars[0] && c.chars[0] != ' ') end = x + 1;
        }
        for (int x = 0; x < end; x += c.width > 0 ? c.width : 1) {
            vterm_screen_get_cell(s, (VTermPos){r, x}, &c);
            if (!c.chars[0]) putchar(' ');
            for (int i = 0; i < VTERM_MAX_CHARS_PER_CELL && c.chars[i]; i++) utf8(c.chars[i]);
        }
        putchar('\n');
    }
    VTermPos pos;
    vterm_state_get_cursorpos(vterm_obtain_state(vt), &pos);
    printf("cursor %d %d\n", pos.row, pos.col);
}
