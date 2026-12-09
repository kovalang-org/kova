// The SQLite functions the case calls, as <sqlite3.h> declares them.
typedef struct sqlite3 sqlite3;

#define SQLITE_OK 0

int sqlite3_open(const char *filename, sqlite3 **db);
int sqlite3_close(sqlite3 *db);
int sqlite3_exec(sqlite3 *db, const char *sql, int (*callback)(void *, int, char **, char **), void *arg,
                 char **errmsg);
