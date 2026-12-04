package com.github.aznamier.keycloak.event.provider;

import java.sql.Connection;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;

/** The relay's outbox in a database: each call is one transaction ({@link Database}). */
final class JdbcOutboxStore implements OutboxRelay.Store {

    /** Runs work on a JDBC connection inside one transaction: committed when it returns, rolled back when it throws. */
    interface Database {
        <T> T inTransaction(Work<T> work) throws Exception;
    }

    @FunctionalInterface
    interface Work<T> {
        T run(Connection connection) throws SQLException;
    }

    private final Database database;
    private final OutboxSql sql;

    JdbcOutboxStore(Database database, OutboxSql sql) {
        this.database = database;
        this.sql = sql;
    }

    @Override
    public int relay(long now, int limit, OutboxRelay.Sender sender) throws Exception {
        return database.inTransaction(connection -> {
            List<OutboxSql.Row> rows = sql.claim(connection, now, limit);
            if (rows.isEmpty()) {
                return 0;
            }
            List<OutboxRelay.Verdict> verdicts = sender.send(rows);
            List<String> sent = new ArrayList<>();
            for (int i = 0; i < rows.size(); i++) {
                OutboxRelay.Verdict verdict = verdicts.get(i);
                if (verdict.sent()) {
                    sent.add(rows.get(i).id());
                } else {
                    sql.postpone(connection, rows.get(i).id(), verdict.nextAttemptAt(), verdict.reason());
                }
            }
            sql.delete(connection, sent);
            return rows.size();
        });
    }

    @Override
    public OutboxSql.Backlog backlog() throws Exception {
        return database.inTransaction(sql::backlog);
    }

    @Override
    public int expire(long createdBefore) throws Exception {
        return database.inTransaction(connection -> sql.expire(connection, createdBefore));
    }
}
