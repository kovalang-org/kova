#include <err.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zsv.h>
#include <zsv/utils/writer.h>

struct scan {
    zsv_parser parser;
    int lengths;
    const char *column, *value;
    size_t index, length, rows, total;
};

static void count(void *ctx) {
    struct scan *s = ctx;
    s->rows++;
    s->total += zsv_cell_count(s->parser);
}

static void lengths(void *ctx) {
    struct scan *s = ctx;
    s->rows++;
    size_t n = zsv_cell_count(s->parser);
    for (size_t i = 0; i < n; i++) s->total += zsv_get_cell(s->parser, i).len;
}

static void filter(void *ctx) {
    struct scan *s = ctx;
    struct zsv_cell cell = zsv_get_cell(s->parser, s->index);
    s->rows++;
    if (cell.len == s->length && !memcmp(cell.str, s->value, cell.len)) s->total++;
}

static void header(void *ctx) {
    struct scan *s = ctx;
    if (!s->column) {
        zsv_set_row_handler(s->parser, s->lengths ? lengths : count);
        return;
    }
    for (size_t i = 0; i < zsv_cell_count(s->parser); i++) {
        struct zsv_cell cell = zsv_get_cell(s->parser, i);
        if (cell.len == strlen(s->column) && !memcmp(cell.str, s->column, cell.len)) {
            s->index = i;
            zsv_set_row_handler(s->parser, filter);
            return;
        }
    }
    errx(1, "missing column %s", s->column);
}

static void emit(zsv_csv_writer w, const struct zsv_cell *cells) {
    for (int i = 0; i < 6; i++) {
        if (zsv_writer_cell(w, i == 0, cells[i].str, cells[i].len, 1))
            errx(1, "write failed");
    }
}

int main(int argc, char **argv) {
    struct scan s = {0};
    if (!strcmp(argv[2], "write")) {
        size_t pairs = strtoul(argv[4], NULL, 10);
        struct zsv_csv_writer_options opts = {.output_path = argv[3]};
        zsv_csv_writer w = zsv_writer_new(&opts);
        if (!w) err(1, "writer");
        struct zsv_cell cells[18];
        for (int i = 0; i < 18; i++) {
            cells[i].str = (unsigned char *)argv[5 + i];
            cells[i].len = strlen(argv[5 + i]);
        }
        emit(w, cells);
        for (size_t i = 0; i < pairs; i++) {
            emit(w, cells + 6);
            emit(w, cells + 12);
            s.rows += 2;
            s.total += 12;
        }
        if (zsv_writer_delete(w)) errx(1, "flush failed");
    } else {
        FILE *file = fopen(argv[3], "rb");
        if (!file) err(1, "%s", argv[3]);
        s.lengths = !strcmp(argv[2], "lengths");
        if (!strcmp(argv[2], "filter")) {
            s.column = argv[4];
            s.value = argv[5];
            s.length = strlen(s.value);
        }
        struct zsv_opts opts = {.stream = file, .buffsize = 65536, .max_row_size = 32768,
                                .ctx = &s, .row_handler = header,
                                .scan_engine = !strcmp(argv[1], "fast") ? 3 : 0};
        s.parser = zsv_new(&opts);
        if (!s.parser) errx(1, "parser");
        enum zsv_status status;
        do { status = zsv_parse_more(s.parser); } while (status == zsv_status_ok);
        if (status != zsv_status_no_more_input || ferror(file) || zsv_finish(s.parser))
            errx(1, "read failed (%d)", status);
        zsv_delete(s.parser);
        fclose(file);
    }
    printf("%zu %zu\n", s.rows, s.total);
}
