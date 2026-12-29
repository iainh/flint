#include <inttypes.h>
#include <stdio.h>
#include "clock_sqlite.h"

static int read_hour(sqlite3 *db, int64_t *hour) {
    sqlite3_stmt *stmt;
    if (sqlite3_prepare_v2(db, "SELECT hour()", -1, &stmt, NULL) != SQLITE_OK)
        return 0;
    int ok = sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_type(stmt, 0) == SQLITE_INTEGER;
    if (ok) *hour = sqlite3_column_int64(stmt, 0);
    return sqlite3_finalize(stmt) == SQLITE_OK && ok;
}

int main(void) {
    clock_runtime *runtime = clock_runtime_new(1);
    if (!runtime) return 1;
    sqlite3 *db = NULL;
    unsigned replaced = 0, final = 0, rejected = 0;
    int64_t first, second, third;
    int ok = 0;
    if (sqlite3_open(":memory:", &db) != SQLITE_OK) goto done;
    if (register_hour(db, runtime, 9, 0, &replaced, NULL, NULL) != SQLITE_OK ||
        !read_hour(db, &first) || first != 9 || replaced != 0) goto done;
    if (register_hour(db, runtime, 17, 0, &final, NULL, NULL) != SQLITE_OK ||
        replaced != 1 || !read_hour(db, &second) || second != 17) goto done;
    if (register_hour(db, runtime, 23, -2, &rejected, NULL, NULL) != SQLITE_MISUSE ||
        rejected != 1 || final != 0 || !read_hour(db, &third) || third != 17) goto done;
    ok = 1;

done:
    // DESIGN §18: all steps have returned on this owner thread. Close
    // admission first, then release SQLite's registration before the runtime.
    clock_runtime_close(runtime);
    if (sqlite3_close(db) != SQLITE_OK) return 1;
    if (clock_runtime_free(runtime) != 0) return 1;
    if (!ok || replaced != 1 || rejected != 1 || final != 1) {
        fprintf(stderr, "clock failed: replaced=%u rejected=%u final=%u\n", replaced, rejected, final);
        return 1;
    }
    printf("hours=%" PRId64 ",%" PRId64 ",%" PRId64 " destroyed=%u\n",
           first, second, third, replaced + rejected + final);
    return 0;
}
