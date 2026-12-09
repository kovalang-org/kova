// The stand-in's statements, each known by its text: the table of notes, an INSERT and a
// SELECT by rowid prepared, every row read through sqlite3_exec, and a query that never ends
// until its progress handler interrupts it. Any other text is SQLITE_ERROR.
#define _POSIX_C_SOURCE 200809L  // strdup, under any -std

#include "sqlite3.h"

#include <stdlib.h>
#include <string.h>

struct sqlite3 {
    int made;               // CREATE TABLE ran
    char **notes;           // the rows; rowid = index + 1
    sqlite3_int64 count;
    sqlite3_int64 last_rowid;
    long ops;               // every step counts here: two threads in at once race on it
    int progress_every;
    int (*progress)(void *);
    void *progress_arg;
};

enum kind { INSERT, SELECT_BY_ROWID };

struct sqlite3_stmt {
    sqlite3 *db;
    enum kind kind;
    char *text;
    sqlite3_int64 rowid;
    int stepped;
};

static const char *const CREATE = "CREATE TABLE notes (text TEXT)";
static const char *const ALL = "SELECT text FROM notes";
static const char *const ENDLESS =
    "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) SELECT x FROM n";
static const char *const ADD = "INSERT INTO notes (text) VALUES (?)";
static const char *const BY_ROWID = "SELECT text FROM notes WHERE rowid = ?";

// One unit of work: 1 once the progress handler asks to stop.
static int op(sqlite3 *db) {
    db->ops++;
    return db->progress != NULL && db->ops % db->progress_every == 0 && db->progress(db->progress_arg) != 0;
}

int sqlite3_open(const char *filename, sqlite3 **db) {
    (void)filename;
    *db = calloc(1, sizeof(sqlite3));
    return SQLITE_OK;
}

int sqlite3_close(sqlite3 *db) {
    for (sqlite3_int64 i = 0; i < db->count; i++) free(db->notes[i]);
    free(db->notes);
    free(db);
    return SQLITE_OK;
}

int sqlite3_exec(sqlite3 *db, const char *sql, int (*callback)(void *, int, char **, char **), void *arg,
                 char **errmsg) {
    if (errmsg != NULL) *errmsg = NULL;
    if (strcmp(sql, CREATE) == 0) {
        db->made = 1;
        return op(db) ? SQLITE_INTERRUPT : SQLITE_OK;
    }
    if (strcmp(sql, ALL) == 0 && db->made) {
        char *name = "text";
        for (sqlite3_int64 i = 0; i < db->count; i++) {
            if (op(db)) return SQLITE_INTERRUPT;
            if (callback != NULL && callback(arg, 1, &db->notes[i], &name) != 0) return 4;  // SQLITE_ABORT
        }
        return SQLITE_OK;
    }
    if (strcmp(sql, ENDLESS) == 0) {
        char *value = "1";
        char *name = "x";
        if (callback != NULL && callback(arg, 1, &value, &name) != 0) return 4;  // SQLITE_ABORT
        for (;;) {
            if (op(db)) return SQLITE_INTERRUPT;
        }
    }
    return SQLITE_ERROR;
}

int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int bytes, sqlite3_stmt **stmt, const char **tail) {
    (void)bytes;
    if (tail != NULL) *tail = NULL;
    *stmt = NULL;
    enum kind kind;
    if (strcmp(sql, ADD) == 0) {
        kind = INSERT;
    } else if (strcmp(sql, BY_ROWID) == 0) {
        kind = SELECT_BY_ROWID;
    } else {
        return SQLITE_ERROR;
    }
    if (!db->made) return SQLITE_ERROR;
    *stmt = calloc(1, sizeof(sqlite3_stmt));
    (*stmt)->db = db;
    (*stmt)->kind = kind;
    return SQLITE_OK;
}

int sqlite3_bind_text(sqlite3_stmt *stmt, int i, const char *text, int bytes, void (*destructor)(void *)) {
    (void)bytes;
    (void)destructor;  // always copied, as SQLITE_TRANSIENT asks
    if (i != 1 || stmt->kind != INSERT) return SQLITE_RANGE;
    free(stmt->text);
    stmt->text = strdup(text);
    return SQLITE_OK;
}

int sqlite3_bind_int64(sqlite3_stmt *stmt, int i, sqlite3_int64 n) {
    if (i != 1 || stmt->kind != SELECT_BY_ROWID) return SQLITE_RANGE;
    stmt->rowid = n;
    return SQLITE_OK;
}

int sqlite3_step(sqlite3_stmt *stmt) {
    sqlite3 *db = stmt->db;
    if (stmt->stepped) return SQLITE_DONE;
    stmt->stepped = 1;
    if (op(db)) return SQLITE_INTERRUPT;
    if (stmt->kind == INSERT) {
        db->notes = realloc(db->notes, (size_t)(db->count + 1) * sizeof(char *));
        db->notes[db->count] = strdup(stmt->text != NULL ? stmt->text : "");
        db->count++;
        db->last_rowid = db->count;
        return SQLITE_DONE;
    }
    return stmt->rowid >= 1 && stmt->rowid <= db->count ? SQLITE_ROW : SQLITE_DONE;
}

const unsigned char *sqlite3_column_text(sqlite3_stmt *stmt, int column) {
    if (column != 0 || stmt->kind != SELECT_BY_ROWID || stmt->rowid < 1 || stmt->rowid > stmt->db->count) return NULL;
    return (const unsigned char *)stmt->db->notes[stmt->rowid - 1];
}

int sqlite3_finalize(sqlite3_stmt *stmt) {
    if (stmt == NULL) return SQLITE_OK;
    free(stmt->text);
    free(stmt);
    return SQLITE_OK;
}

sqlite3_int64 sqlite3_last_insert_rowid(sqlite3 *db) {
    return db->last_rowid;
}

void sqlite3_progress_handler(sqlite3 *db, int ops, int (*progress)(void *), void *arg) {
    db->progress_every = ops > 0 ? ops : 1;
    db->progress = ops > 0 ? progress : NULL;
    db->progress_arg = arg;
}
