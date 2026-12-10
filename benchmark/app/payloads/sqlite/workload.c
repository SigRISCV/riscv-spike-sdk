#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "sqlite3.h"

static void execute(sqlite3 *database, const char *sql)
{
    if (sqlite3_exec(database, sql, NULL, NULL, NULL) != SQLITE_OK) {
        fprintf(stderr, "sqlite: %s\n", sqlite3_errmsg(database));
        exit(1);
    }
}

int main(int argc, char **argv)
{
    int transactions = argc > 1 ? atoi(argv[1]) : 1000;
    sqlite3 *database = NULL;
    sqlite3_stmt *statement = NULL;
    sqlite3_int64 sum;
    char query[128];
    if (transactions < 1 || transactions > 1000000) return 2;
    if (sqlite3_open(":memory:", &database) != SQLITE_OK) return 1;
    execute(database, "CREATE TABLE records(id INTEGER PRIMARY KEY, value INTEGER NOT NULL)");
    execute(database, "BEGIN");
    for (int record = 0; record < 10000; ++record) {
        snprintf(query, sizeof(query), "INSERT INTO records VALUES(%d,%d)", record, record);
        execute(database, query);
    }
    execute(database, "COMMIT");
    for (int transaction = 0; transaction < transactions; ++transaction) {
        int key = (transaction * 7919) % 10000;
        execute(database, "BEGIN");
        snprintf(query, sizeof(query), "UPDATE records SET value=value+1 WHERE id=%d", key);
        execute(database, query);
        if (sqlite3_prepare_v2(database, "SELECT value FROM records WHERE id=?", -1,
                               &statement, NULL) != SQLITE_OK) return 1;
        sqlite3_bind_int(statement, 1, key);
        if (sqlite3_step(statement) != SQLITE_ROW || sqlite3_column_int(statement, 0) <= key) return 1;
        sqlite3_finalize(statement);
        execute(database, "COMMIT");
    }
    if (sqlite3_prepare_v2(database, "SELECT count(*),sum(value) FROM records", -1,
                           &statement, NULL) != SQLITE_OK) return 1;
    if (sqlite3_step(statement) != SQLITE_ROW || sqlite3_column_int(statement, 0) != 10000) return 1;
    sum = sqlite3_column_int64(statement, 1);
    sqlite3_finalize(statement);
    if (sum != 49995000 + transactions) return 1;
    if (sqlite3_prepare_v2(database, "PRAGMA integrity_check", -1, &statement, NULL) != SQLITE_OK) return 1;
    if (sqlite3_step(statement) != SQLITE_ROW || strcmp((const char *)sqlite3_column_text(statement, 0), "ok")) return 1;
    sqlite3_finalize(statement);
    if (sqlite3_close(database) != SQLITE_OK) return 1;
    printf("APP_OK sqlite transactions=%d checksum=%lld\n", transactions, (long long)sum);
    return 0;
}
