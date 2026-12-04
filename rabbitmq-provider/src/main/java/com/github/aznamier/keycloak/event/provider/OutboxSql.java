package com.github.aznamier.keycloak.event.provider;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Types;
import java.util.ArrayList;
import java.util.Collection;
import java.util.List;
import java.util.Locale;
import java.util.regex.Pattern;

/**
 * The outbox table's SQL, on a JDBC connection of Keycloak's database. The table is created by the
 * provider's Liquibase changelog ({@link OutboxJpaEntityProviderFactory}); its rows are written and
 * read with plain SQL on the connection of the Keycloak transaction, so a row is committed or rolled
 * back with the change its event reports.
 *
 * <p>{@code SKY_EVENT_OUTBOX}: {@code ID} (the row's own id), {@code EVENT_ID} (Keycloak's id of the
 * event, the message-id), {@code ROUTING_KEY}, {@code HEADERS} and {@code BODY} (JSON),
 * {@code EVENT_TIME}, {@code CREATED_AT}, {@code ATTEMPTS}, {@code NEXT_ATTEMPT_AT} (milliseconds) and
 * {@code LAST_ERROR} (the last failure's word). Identifiers only, like the messages.
 *
 * <p>The image's database is PostgreSQL: the relay takes its rows with {@code FOR UPDATE SKIP LOCKED},
 * so two Keycloak nodes never publish the same row at the same time (MySQL and MariaDB the same). Any
 * other database (H2 in development mode) takes them with a plain {@code FOR UPDATE}.
 */
final class OutboxSql {

    static final String TABLE = "SKY_EVENT_OUTBOX";
    /** The outbox label of the skylab_outbox_* metrics: the table's name, as core names its outboxes. */
    static final String LABEL = "sky_event_outbox";

    private static final Pattern SCHEMA = Pattern.compile("[A-Za-z_][A-Za-z0-9_]{0,62}");
    private static final String COLUMNS = "ID, EVENT_ID, ROUTING_KEY, HEADERS, BODY, EVENT_TIME, CREATED_AT, ATTEMPTS";

    /** A row of the outbox: its message, when it was written and how often it failed. */
    record Row(String id, OutboxMessage message, long createdAt, int attempts) {
    }

    /** How many rows wait and when the oldest was written (0 when none waits). */
    record Backlog(long pending, long oldestCreatedAt) {
    }

    private final String table;

    /** The table in Keycloak's database schema (KC_DB_SCHEMA), or unqualified when there is none. */
    OutboxSql(String schema) {
        if (schema == null || schema.isBlank()) {
            table = TABLE;
        } else if (SCHEMA.matcher(schema).matches()) {
            table = schema + "." + TABLE;
        } else {
            throw new IllegalArgumentException("keycloak-to-rabbitmq: the database schema name is not a plain name");
        }
    }

    String table() {
        return table;
    }

    void insert(Connection connection, String id, OutboxMessage message, long now) throws SQLException {
        try (PreparedStatement statement = connection.prepareStatement("INSERT INTO " + table + " (" + COLUMNS
                + ", NEXT_ATTEMPT_AT) VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)")) {
            statement.setString(1, id);
            statement.setString(2, message.eventId());
            statement.setString(3, message.routingKey());
            statement.setString(4, message.headersJson());
            statement.setString(5, message.body());
            if (message.time() > 0) {
                statement.setLong(6, message.time());
            } else {
                statement.setNull(6, Types.BIGINT);
            }
            statement.setLong(7, now);
            statement.setLong(8, now);
            statement.executeUpdate();
        }
    }

    /** At most limit rows due at now, the oldest first, locked until the transaction ends. */
    List<Row> claim(Connection connection, long now, int limit) throws SQLException {
        String select = "SELECT " + COLUMNS + " FROM " + table + " WHERE NEXT_ATTEMPT_AT <= ? ORDER BY CREATED_AT, ID";
        String sql = skipLocked(connection)
                ? select + " LIMIT ? FOR UPDATE SKIP LOCKED"
                : select + " FETCH FIRST ? ROWS ONLY FOR UPDATE";
        List<Row> rows = new ArrayList<>();
        try (PreparedStatement statement = connection.prepareStatement(sql)) {
            statement.setLong(1, now);
            statement.setInt(2, limit);
            try (ResultSet result = statement.executeQuery()) {
                while (result.next()) {
                    long time = result.getLong(6);
                    OutboxMessage message = new OutboxMessage(result.getString(2), result.getString(3),
                            result.wasNull() ? 0 : time, OutboxMessage.headers(result.getString(4)), result.getString(5));
                    rows.add(new Row(result.getString(1), message, result.getLong(7), result.getInt(8)));
                }
            }
        }
        return rows;
    }

    void delete(Connection connection, Collection<String> ids) throws SQLException {
        if (ids.isEmpty()) {
            return;
        }
        try (PreparedStatement statement = connection.prepareStatement("DELETE FROM " + table + " WHERE ID = ?")) {
            for (String id : ids) {
                statement.setString(1, id);
                statement.addBatch();
            }
            statement.executeBatch();
        }
    }

    /** One more failed attempt: the row waits until nextAttemptAt, its last error is reason. */
    void postpone(Connection connection, String id, long nextAttemptAt, String reason) throws SQLException {
        try (PreparedStatement statement = connection.prepareStatement("UPDATE " + table
                + " SET ATTEMPTS = ATTEMPTS + 1, NEXT_ATTEMPT_AT = ?, LAST_ERROR = ? WHERE ID = ?")) {
            statement.setLong(1, nextAttemptAt);
            statement.setString(2, reason);
            statement.setString(3, id);
            statement.executeUpdate();
        }
    }

    Backlog backlog(Connection connection) throws SQLException {
        try (PreparedStatement statement = connection.prepareStatement("SELECT COUNT(*), MIN(CREATED_AT) FROM " + table);
                ResultSet result = statement.executeQuery()) {
            result.next();
            long pending = result.getLong(1);
            long oldest = result.getLong(2);
            return new Backlog(pending, result.wasNull() ? 0 : oldest);
        }
    }

    /**
     * Deletes the rows written before createdBefore and returns how many: the retention. A row the
     * relay is publishing right now (locked) is left for the next time.
     */
    int expire(Connection connection, long createdBefore) throws SQLException {
        String sql = postgres(connection)
                ? "DELETE FROM " + table + " WHERE ID IN (SELECT ID FROM " + table
                        + " WHERE CREATED_AT < ? FOR UPDATE SKIP LOCKED)"
                : "DELETE FROM " + table + " WHERE CREATED_AT < ?";
        try (PreparedStatement statement = connection.prepareStatement(sql)) {
            statement.setLong(1, createdBefore);
            return statement.executeUpdate();
        }
    }

    private static boolean postgres(Connection connection) throws SQLException {
        return product(connection).contains("postgresql");
    }

    private static boolean skipLocked(Connection connection) throws SQLException {
        String product = product(connection);
        return product.contains("postgresql") || product.contains("mysql") || product.contains("mariadb");
    }

    private static String product(Connection connection) throws SQLException {
        String name = connection.getMetaData().getDatabaseProductName();
        return name == null ? "" : name.toLowerCase(Locale.ROOT);
    }
}
