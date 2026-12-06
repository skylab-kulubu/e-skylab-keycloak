package com.github.aznamier.keycloak.event.provider;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;

/** The outbox in memory for the relay's tests: one transaction is one synchronized call. */
final class MemoryOutbox implements OutboxRelay.Store {

    /** A row as the table holds it. */
    static final class Row {
        final String id;
        final OutboxMessage message;
        final long createdAt;
        int attempts;
        long nextAttemptAt;
        String lastError;

        Row(String id, OutboxMessage message, long createdAt) {
            this.id = id;
            this.message = message;
            this.createdAt = createdAt;
            this.nextAttemptAt = createdAt;
        }
    }

    final Map<String, Row> rows = new LinkedHashMap<>();
    final AtomicInteger transactions = new AtomicInteger();
    /** The next relay transaction fails at its commit, after the sender ran (the delete is lost). */
    volatile boolean failNextCommit;
    /** The next relay call throws this (an Error the relay does not expect, a LinkageError). */
    volatile Error failNextRelay;
    /** backlog() fails (the database cannot be read). */
    volatile boolean failReads;

    private int written;

    /** A row; ids grow with each row, so rows written at the same time are taken in their order. */
    synchronized Row add(OutboxMessage message, long createdAt) {
        Row row = new Row(String.format("row-%08d", ++written), message, createdAt);
        rows.put(row.id, row);
        return row;
    }

    @Override
    public synchronized int relay(long now, int limit, OutboxRelay.Sender sender) throws Exception {
        Error failure = failNextRelay;
        if (failure != null) {
            failNextRelay = null;
            throw failure;
        }
        transactions.incrementAndGet();
        List<Row> due = rows.values().stream()
                .filter(row -> row.nextAttemptAt <= now)
                .sorted(Comparator.comparingLong((Row row) -> row.createdAt).thenComparing(row -> row.id))
                .limit(limit)
                .toList();
        if (due.isEmpty()) {
            return 0;
        }
        List<OutboxSql.Row> claimed = new ArrayList<>();
        due.forEach(row -> claimed.add(new OutboxSql.Row(row.id, row.message, row.createdAt, row.attempts)));
        List<OutboxRelay.Verdict> verdicts = sender.send(claimed);
        if (failNextCommit) {
            failNextCommit = false;
            throw new IllegalStateException("the commit failed");
        }
        for (int i = 0; i < due.size(); i++) {
            Row row = due.get(i);
            OutboxRelay.Verdict verdict = verdicts.get(i);
            if (verdict.sent()) {
                rows.remove(row.id);
            } else {
                row.attempts++;
                row.nextAttemptAt = verdict.nextAttemptAt();
                row.lastError = verdict.reason();
            }
        }
        return due.size();
    }

    @Override
    public synchronized OutboxSql.Backlog backlog() {
        if (failReads) {
            throw new IllegalStateException("the database cannot be read");
        }
        long oldest = rows.values().stream().mapToLong(row -> row.createdAt).min().orElse(0);
        return new OutboxSql.Backlog(rows.size(), oldest);
    }
}
