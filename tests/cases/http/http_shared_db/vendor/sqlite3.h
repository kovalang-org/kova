// A stand-in for SQLite: the functions this server calls, with SQLite's names, signatures
// and codes, over a list of notes in memory. Its connection is SQLite's built with
// SQLITE_THREADSAFE=2: used on any thread, by one thread at a time, and nothing inside it
// takes a lock. Compiled with the package, so ThreadSanitizer sees every access: two tasks in
// one connection at once would be a race it reports.
#ifndef STANDIN_SQLITE3_H
#define STANDIN_SQLITE3_H

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef long long sqlite3_int64;
typedef void (*sqlite3_destructor_type)(void *);

#define SQLITE_OK 0
#define SQLITE_ERROR 1
#define SQLITE_INTERRUPT 9
#define SQLITE_RANGE 25
#define SQLITE_ROW 100
#define SQLITE_DONE 101
#define SQLITE_TRANSIENT ((sqlite3_destructor_type)-1)

int sqlite3_open(const char *filename, sqlite3 **db);
int sqlite3_close(sqlite3 *db);
int sqlite3_exec(sqlite3 *db, const char *sql, int (*callback)(void *, int, char **, char **), void *arg,
                 char **errmsg);
int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int bytes, sqlite3_stmt **stmt, const char **tail);
int sqlite3_bind_text(sqlite3_stmt *stmt, int i, const char *text, int bytes, void (*destructor)(void *));
int sqlite3_bind_int64(sqlite3_stmt *stmt, int i, sqlite3_int64 n);
int sqlite3_step(sqlite3_stmt *stmt);
const unsigned char *sqlite3_column_text(sqlite3_stmt *stmt, int column);
int sqlite3_finalize(sqlite3_stmt *stmt);
sqlite3_int64 sqlite3_last_insert_rowid(sqlite3 *db);
void sqlite3_progress_handler(sqlite3 *db, int ops, int (*progress)(void *), void *arg);

#endif
