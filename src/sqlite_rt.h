#include "rt.h"

// Each call consumes its arguments. Providers retain a handle reference for
// explicit cleanup; dropping a handle box alone never runs a SQLite operation.
Word fl_sql_temp(void);
Word fl_sql_remove(Word path);
Word fl_sql_open(Word path);
Word fl_sql_close(Word db);
Word fl_sql_exec(Word db, Word sql);
Word fl_sql_prepare(Word db, Word sql);
Word fl_sql_bind(Word stmt, Word index, Word id);
Word fl_sql_query(Word stmt);
Word fl_sql_query_ints(Word stmt);
Word fl_sql_finalize(Word stmt);
