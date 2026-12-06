package com.github.aznamier.keycloak.event.provider;

import jakarta.persistence.EntityManager;
import org.hibernate.Session;
import org.hibernate.jdbc.ReturningWork;
import org.junit.jupiter.api.Test;
import org.keycloak.connections.jpa.JpaConnectionProvider;
import org.keycloak.connections.jpa.JpaConnectionProviderFactory;
import org.keycloak.models.AbstractKeycloakTransaction;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.models.KeycloakTransaction;
import org.keycloak.models.KeycloakTransactionManager;
import org.keycloak.models.ModelIllegalStateException;
import org.keycloak.services.DefaultKeycloakTransactionManager;
import org.keycloak.tracing.NoopTracingProvider;
import org.keycloak.tracing.TracingProvider;

import java.sql.Connection;
import java.sql.DatabaseMetaData;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertInstanceOf;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

/** The listener's side of the outbox: the INSERT on the transaction's JDBC connection, and its failure. */
class OutboxWriterTest {

    private final List<String> statements = new ArrayList<>();
    private final List<List<Object>> parameters = new ArrayList<>();
    private final AtomicBoolean rollbackOnly = new AtomicBoolean();
    private final List<KeycloakTransaction> prepared = new ArrayList<>();
    private final Map<String, Object> attributes = new HashMap<>();
    /** The session's transaction manager; the proxy below unless a test sets Keycloak's own. */
    private final AtomicReference<KeycloakTransactionManager> manager = new AtomicReference<>();
    private volatile boolean failInsert;
    private volatile boolean failEnlist;
    private volatile String schema;
    private volatile String product = "PostgreSQL";

    @Test
    void anEventIsOneInsertOnTheTransactionsConnection() {
        OutboxWriter writer = new OutboxWriter(() -> 1_000L);
        OutboxMessage message = FakeBroker.message("event-1");

        writer.write(session(), message);

        assertEquals(1, statements.size());
        assertTrue(statements.get(0).startsWith("INSERT INTO SKY_EVENT_OUTBOX (ID, EVENT_ID, ROUTING_KEY, HEADERS, BODY, "
                + "EVENT_TIME, CREATED_AT, ATTEMPTS, NEXT_ATTEMPT_AT)"), statements.get(0));
        List<Object> values = parameters.get(0);
        assertEquals("event-1", values.get(1));
        assertEquals(message.routingKey(), values.get(2));
        assertEquals(Map.of("cloudEvents_specversion", "1.0", "cloudEvents_id", "event-1"),
                OutboxMessage.headers((String) values.get(3)));
        assertEquals("{\"id\":\"event-1\"}", values.get(4));
        assertEquals(1_789_833_600_000L, values.get(5));
        assertEquals(1_000L, values.get(6), "created now");
        assertEquals(1_000L, values.get(7), "due now");
        assertFalse(rollbackOnly.get());
        assertEquals(0, writer.failures());
    }

    @Test
    void theTableIsInKeycloaksSchema() {
        schema = "keycloak";
        new OutboxWriter().write(session(), FakeBroker.message("event-1"));

        assertTrue(statements.get(0).startsWith("INSERT INTO keycloak.SKY_EVENT_OUTBOX "), statements.get(0));
    }

    /**
     * No change without its event, and no success answer for it: a failed write makes the commit fail
     * (a prepare transaction that throws), it does not mark the transaction rollback-only (Keycloak
     * would roll that back silently and answer the request as if it had worked). Once per session.
     */
    @Test
    void aFailedWriteMakesTheCommitFail() {
        failInsert = true;
        OutboxWriter writer = new OutboxWriter();
        KeycloakSession session = session();

        writer.write(session, FakeBroker.message("event-1"));
        writer.write(session, FakeBroker.message("event-2"));

        assertFalse(rollbackOnly.get(), "rollback-only would be rolled back silently, with a success answer");
        assertEquals(1, prepared.size(), "one failing prepare transaction per session");
        KeycloakTransaction failing = prepared.get(0);
        failing.begin();
        ModelIllegalStateException failure = assertThrows(ModelIllegalStateException.class, failing::commit);
        assertEquals(OutboxWriter.FailedWrite.MESSAGE, failure.getMessage());
        assertEquals(2, writer.failures());
    }

    /**
     * The same with Keycloak's own transaction manager (keycloak-services 26.7.4), closed as
     * DefaultKeycloakSession.closeTransactionManager closes it at the end of the request: the commit
     * throws (the request ends in a server error) and the change's transaction is rolled back, never
     * committed.
     */
    @Test
    void keycloaksTransactionManagerRollsTheChangeBackAndThrows() {
        failInsert = true;
        KeycloakSession session = session();
        DefaultKeycloakTransactionManager transactions = new DefaultKeycloakTransactionManager(session);
        manager.set(transactions);
        Change change = new Change();
        transactions.enlist(change);
        transactions.begin();

        new OutboxWriter().write(session, FakeBroker.message("event-1"));

        assertFalse(transactions.getRollbackOnly());
        RuntimeException failure = assertThrows(RuntimeException.class, () -> closeTransactionManager(transactions));
        assertInstanceOf(ModelIllegalStateException.class, failure);
        assertEquals(List.of("rollback"), change.calls);
        assertFalse(transactions.isActive());
    }

    /** If the failing prepare transaction cannot be enlisted, the change is still rolled back. */
    @Test
    void withoutThePrepareTransactionTheChangeIsStillRolledBack() {
        failInsert = true;
        failEnlist = true;
        OutboxWriter writer = new OutboxWriter();

        writer.write(session(), FakeBroker.message("event-1"));

        assertTrue(rollbackOnly.get());
        assertTrue(prepared.isEmpty());
        assertEquals(1, writer.failures());
    }

    @Test
    void aGoodWriteCommitsWithTheChange() {
        KeycloakSession session = session();
        DefaultKeycloakTransactionManager transactions = new DefaultKeycloakTransactionManager(session);
        manager.set(transactions);
        Change change = new Change();
        transactions.enlist(change);
        transactions.begin();

        new OutboxWriter().write(session, FakeBroker.message("event-1"));
        closeTransactionManager(transactions);

        assertEquals(List.of("commit"), change.calls);
        assertTrue(attributes.isEmpty(), "nothing enlisted to fail the commit");
    }

    /** As DefaultKeycloakSession.closeTransactionManager (Keycloak 26.7.4) ends a request's transaction. */
    static void closeTransactionManager(KeycloakTransactionManager transactions) {
        if (transactions.getRollbackOnly()) {
            transactions.rollback();
        } else {
            transactions.commit();
        }
    }

    /** The change the event reports: a main transaction of the session. */
    static final class Change extends AbstractKeycloakTransaction {
        final List<String> calls = new ArrayList<>();

        @Override
        protected void commitImpl() {
            calls.add("commit");
        }

        @Override
        protected void rollbackImpl() {
            calls.add("rollback");
        }
    }

    @Test
    void theRelayTakesItsRowsWithSkipLockedOnPostgreSql() throws SQLException {
        new OutboxSql(null).claim(connection(), 5, 50);
        assertTrue(statements.get(0).endsWith("WHERE NEXT_ATTEMPT_AT <= ? ORDER BY CREATED_AT, ID LIMIT ? FOR UPDATE SKIP LOCKED"),
                statements.get(0));
    }

    /** Development mode (start-dev) runs on H2: standard SQL, one node. */
    @Test
    void theRelayUsesStandardSqlOnOtherDatabases() throws SQLException {
        product = "H2";
        new OutboxSql(null).claim(connection(), 5, 50);
        assertTrue(statements.get(0).endsWith("ORDER BY CREATED_AT, ID FETCH FIRST ? ROWS ONLY FOR UPDATE"), statements.get(0));
    }

    @Test
    void aSchemaNameIsAPlainNameOnly() {
        assertEquals("public.SKY_EVENT_OUTBOX", new OutboxSql("public").table());
        assertEquals("SKY_EVENT_OUTBOX", new OutboxSql(" ").table());
        try {
            new OutboxSql("x; DROP TABLE y");
            throw new AssertionError("a schema that is not a plain name was taken");
        } catch (IllegalArgumentException expected) {
            // refused
        }
    }

    private KeycloakSession session() {
        KeycloakTransactionManager transactions = FakeBroker.proxy(KeycloakTransactionManager.class, (method, args) -> switch (method) {
            case "isActive" -> true;
            case "setRollbackOnly" -> {
                rollbackOnly.set(true);
                yield null;
            }
            case "enlistPrepare" -> {
                if (failEnlist) {
                    throw new IllegalStateException("Transaction already completed");
                }
                prepared.add((KeycloakTransaction) args[0]);
                yield null;
            }
            default -> null;
        });
        TracingProvider tracing = new NoopTracingProvider();
        Session hibernate = FakeBroker.proxy(Session.class, (method, args) -> switch (method) {
            case "doReturningWork" -> ((ReturningWork<?>) args[0]).execute(connection());
            default -> null;
        });
        EntityManager entityManager = FakeBroker.proxy(EntityManager.class, (method, args) ->
                "unwrap".equals(method) && args[0] == Session.class ? hibernate : null);
        JpaConnectionProvider jpa = FakeBroker.proxy(JpaConnectionProvider.class, (method, args) ->
                "getEntityManager".equals(method) ? entityManager : null);
        JpaConnectionProviderFactory jpaFactory = FakeBroker.proxy(JpaConnectionProviderFactory.class, (method, args) ->
                "getSchema".equals(method) ? schema : null);
        KeycloakSessionFactory factory = FakeBroker.proxy(KeycloakSessionFactory.class, (method, args) ->
                "getProviderFactory".equals(method) ? jpaFactory : null);
        return FakeBroker.proxy(KeycloakSession.class, (method, args) -> switch (method) {
            case "getTransactionManager" -> manager.get() != null ? manager.get() : transactions;
            case "getKeycloakSessionFactory" -> factory;
            case "getProvider" -> args[0] == JpaConnectionProvider.class ? jpa : args[0] == TracingProvider.class ? tracing : null;
            case "getAttribute" -> attributes.get((String) args[0]);
            case "setAttribute" -> {
                attributes.put((String) args[0], args[1]);
                yield null;
            }
            default -> null;
        });
    }

    private Connection connection() {
        DatabaseMetaData metadata = FakeBroker.proxy(DatabaseMetaData.class, (method, args) ->
                "getDatabaseProductName".equals(method) ? product : null);
        ResultSet empty = FakeBroker.proxy(ResultSet.class, (method, args) -> null);
        return FakeBroker.proxy(Connection.class, (method, args) -> switch (method) {
            case "getMetaData" -> metadata;
            case "prepareStatement" -> {
                statements.add((String) args[0]);
                List<Object> values = new ArrayList<>();
                parameters.add(values);
                yield FakeBroker.proxy(PreparedStatement.class, (call, callArgs) -> switch (call) {
                    case "setString", "setLong", "setInt" -> {
                        int index = (Integer) callArgs[0] - 1;
                        while (values.size() <= index) {
                            values.add(null);
                        }
                        values.set(index, callArgs[1]);
                        yield null;
                    }
                    case "executeUpdate" -> {
                        if (failInsert) {
                            throw new SQLException("relation \"sky_event_outbox\" does not exist");
                        }
                        yield 1;
                    }
                    case "executeQuery" -> empty;
                    default -> null;
                });
            }
            default -> null;
        });
    }
}
