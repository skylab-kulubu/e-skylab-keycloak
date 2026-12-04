package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.Channel;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ConnectionFactory;
import com.rabbitmq.client.GetResponse;
import liquibase.Liquibase;
import liquibase.database.Database;
import liquibase.database.DatabaseFactory;
import liquibase.database.jvm.JdbcConnection;
import liquibase.resource.ClassLoaderResourceAccessor;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable;
import org.keycloak.connections.jpa.util.JpaUtils;

import java.net.InetAddress;
import java.net.ServerSocket;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * The outbox against a real PostgreSQL and a real RabbitMQ: the Liquibase changelog, the SQL, SKIP
 * LOCKED between two transactions, the relay with publisher confirms. Runs when both are given (it is
 * skipped in the image build, which has neither):
 * <pre>
 * OUTBOX_TEST_POSTGRES_URL=jdbc:postgresql://127.0.0.1:55432/outbox?user=outbox&amp;password=outbox
 * OUTBOX_TEST_RABBITMQ_PORT=55672 OUTBOX_TEST_RABBITMQ_USER=outbox OUTBOX_TEST_RABBITMQ_PASSWORD=outbox
 * </pre>
 * The end-to-end case with Keycloak itself is tests/run-integration.sh.
 */
@EnabledIfEnvironmentVariable(named = "OUTBOX_TEST_POSTGRES_URL", matches = "jdbc:postgresql:.+")
@EnabledIfEnvironmentVariable(named = "OUTBOX_TEST_RABBITMQ_PORT", matches = "[0-9]+")
class OutboxPostgresBrokerTest {

    private static final String URL = System.getenv("OUTBOX_TEST_POSTGRES_URL");
    private static final String EXCHANGE = "outbox-test.events";
    private static final String QUEUE = "outbox-test";
    private static final String NO_ROUTE = "outbox-test.no-route";

    private final OutboxSql sql = new OutboxSql(null);
    private final TestDatabase database = new TestDatabase();
    private final JdbcOutboxStore store = new JdbcOutboxStore(database, sql);
    private volatile boolean brokerDown;
    private RabbitMqPublisher publisher;
    private OutboxRelay relay;
    private Connection admin;
    private Channel adminChannel;

    @BeforeAll
    static void migrate() throws Exception {
        // As Keycloak does at start-up: the provider's changelog, in its own history table. Twice: the
        // second run changes nothing.
        update();
        update();
    }

    private static void update() throws Exception {
        try (java.sql.Connection connection = DriverManager.getConnection(URL)) {
            Database database = DatabaseFactory.getInstance().findCorrectDatabaseImplementation(new JdbcConnection(connection));
            database.setDatabaseChangeLogTableName(JpaUtils.getCustomChangelogTableName(OutboxJpaEntityProviderFactory.ID));
            database.setDatabaseChangeLogLockTableName(JpaUtils.getCustomChangelogTableName(OutboxJpaEntityProviderFactory.ID) + "LOCK");
            new Liquibase(OutboxJpaEntityProviderFactory.CHANGELOG, new ClassLoaderResourceAccessor(), database).update("");
        }
    }

    @BeforeEach
    void start() throws Exception {
        try (java.sql.Connection connection = DriverManager.getConnection(URL)) {
            connection.createStatement().executeUpdate("DELETE FROM " + OutboxSql.TABLE);
        }
        admin = factory().newConnection("outbox-test-admin");
        adminChannel = admin.createChannel();
        adminChannel.exchangeDeclare(EXCHANGE, "topic", false, true, null);
        adminChannel.exchangeDeclare(NO_ROUTE, "topic", false, true, null);
        adminChannel.queueDeclare(QUEUE, false, false, true, null);
        adminChannel.queuePurge(QUEUE);
        adminChannel.queueBind(QUEUE, EXCHANGE, "KK.EVENT.#");
    }

    @AfterEach
    void stop() throws Exception {
        if (relay != null) {
            relay.close();
        }
        if (publisher != null) {
            publisher.close();
        }
        admin.close();
    }

    @Test
    void theChangelogMakesTheTableOnce() throws Exception {
        try (java.sql.Connection connection = DriverManager.getConnection(URL);
                ResultSet result = connection.createStatement().executeQuery(
                        "SELECT COUNT(*) FROM " + JpaUtils.getCustomChangelogTableName(OutboxJpaEntityProviderFactory.ID))) {
            result.next();
            assertEquals(1, result.getInt(1));
        }
        assertEquals("DATABASECHANGELOG_SKY_EVENT_", JpaUtils.getCustomChangelogTableName(OutboxJpaEntityProviderFactory.ID));
    }

    /** Two relays (two Keycloak nodes) never hold the same row: FOR UPDATE SKIP LOCKED. */
    @Test
    void twoTransactionsNeverTakeTheSameRow() throws Exception {
        for (int i = 0; i < 4; i++) {
            insert("event-" + i, System.currentTimeMillis() + i);
        }
        try (java.sql.Connection first = DriverManager.getConnection(URL);
                java.sql.Connection second = DriverManager.getConnection(URL)) {
            first.setAutoCommit(false);
            second.setAutoCommit(false);
            List<OutboxSql.Row> one = sql.claim(first, System.currentTimeMillis() + 10, 2);
            List<OutboxSql.Row> two = sql.claim(second, System.currentTimeMillis() + 10, 10);
            Set<String> ids = new HashSet<>();
            one.forEach(row -> ids.add(row.id()));
            two.forEach(row -> ids.add(row.id()));
            assertEquals(2, one.size());
            assertEquals(2, two.size());
            assertEquals(4, ids.size(), "no row in both");
            assertEquals(List.of("event-0", "event-1"), one.stream().map(row -> row.message().eventId()).toList());
            first.rollback();
            second.rollback();
        }
    }

    /** Broker unreachable: nothing is lost, the rows wait; it comes back: every event goes, once. */
    @Test
    void eventsWaitWhileTheBrokerIsDownAndAllGoOnceItIsBack() throws Exception {
        brokerDown = true;
        for (int i = 0; i < 5; i++) {
            insert("down-" + i, System.currentTimeMillis());
        }
        startRelay(EXCHANGE);

        await(() -> publisher.connectFailures() >= 1, 10);
        Thread.sleep(500);
        assertEquals(5, pending());
        assertEquals(0, adminChannel.messageCount(QUEUE));

        brokerDown = false;
        await(() -> pendingQuietly() == 0, 30);
        List<GetResponse> messages = take(5);
        assertEquals(Set.of("down-0", "down-1", "down-2", "down-3", "down-4"),
                new HashSet<>(messages.stream().map(m -> m.getProps().getMessageId()).toList()));
        messages.forEach(m -> {
            assertEquals(2, m.getProps().getDeliveryMode());
            assertEquals(m.getProps().getMessageId(), m.getProps().getHeaders().get("cloudEvents_id").toString());
        });
        assertEquals(0, adminChannel.messageCount(QUEUE), "each event once");
    }

    /**
     * The broker confirmed, the delete was lost (the commit failed): the row goes again with the same
     * message-id and cloudEvents_id. A consumer that drops repeats by (source, id) acts once.
     */
    @Test
    void aRedeliveryCarriesTheSameIdSoTheConsumerActsOnce() throws Exception {
        insert("again", System.currentTimeMillis());
        database.failNextCommit = true;
        startRelay(EXCHANGE);

        await(() -> pendingQuietly() == 0, 30);
        List<GetResponse> messages = take(2);
        Set<String> handled = new HashSet<>();
        int effects = 0;
        for (GetResponse message : messages) {
            assertEquals("again", message.getProps().getMessageId());
            String key = message.getProps().getHeaders().get("cloudEvents_source") + " " + message.getProps().getMessageId();
            if (handled.add(key)) {
                effects++;
            }
        }
        assertEquals(1, effects);
    }

    /** mandatory: a message no queue takes is returned, and its row waits (no alternate exchange here). */
    @Test
    void anUnroutableMessageIsReturnedAndItsRowWaits() throws Exception {
        insert("nobody", System.currentTimeMillis());
        startRelay(NO_ROUTE);

        await(() -> "returned".equals(lastError("nobody")), 15);
        assertEquals(1, pending());
        assertTrue(publisher.failures(RabbitMqPublisher.Outcome.RETURNED) >= 1);
    }

    /** No such exchange: the broker closes the channel (404); the row waits. */
    @Test
    void aMissingExchangeClosesTheChannelAndTheRowWaits() throws Exception {
        insert("missing", System.currentTimeMillis());
        startRelay("outbox-test.missing-" + UUID.randomUUID());

        await(() -> "closed".equals(lastError("missing")), 15);
        assertEquals(1, pending());
    }

    /** The backlog on PostgreSQL; the relay never gives up a row, however old (the watchdog alarms on its age). */
    @Test
    void theBacklogOnPostgreSqlAndAnOldRowIsNeverGivenUp() throws Exception {
        long now = System.currentTimeMillis();
        long thirtyDays = TimeUnit.DAYS.toMillis(30);
        insert("old", now - thirtyDays);
        insert("young", now - 60_000);

        assertEquals(new OutboxSql.Backlog(2, now - thirtyDays), store.backlog());
        startRelay(EXCHANGE);

        await(() -> pendingQuietly() == 0, 15);
        assertEquals(new OutboxSql.Backlog(0, 0), store.backlog());
        assertEquals(Set.of("old", "young"),
                new HashSet<>(take(2).stream().map(m -> m.getProps().getMessageId()).toList()));
    }

    private void startRelay(String exchange) {
        int port = Integer.parseInt(System.getenv("OUTBOX_TEST_RABBITMQ_PORT"));
        int closed = closedPort();
        ConnectionFactory up = factory();
        ConnectionFactory down = factory();
        down.setPort(closed);
        publisher = new RabbitMqPublisher(exchange, () -> (brokerDown ? down : up).newConnection("outbox-test-relay"),
                System::currentTimeMillis, 2_000);
        relay = new OutboxRelay(publisher, System::currentTimeMillis, 50);
        relay.start();
        relay.attach(store);
        assertTrue(port > 0);
    }

    private static ConnectionFactory factory() {
        ConnectionFactory factory = new ConnectionFactory();
        factory.setHost("127.0.0.1");
        factory.setPort(Integer.parseInt(System.getenv("OUTBOX_TEST_RABBITMQ_PORT")));
        factory.setUsername(System.getenv().getOrDefault("OUTBOX_TEST_RABBITMQ_USER", "guest"));
        factory.setPassword(System.getenv().getOrDefault("OUTBOX_TEST_RABBITMQ_PASSWORD", "guest"));
        factory.setAutomaticRecoveryEnabled(false);
        factory.setConnectionTimeout(2_000);
        return factory;
    }

    private static int closedPort() {
        try (ServerSocket socket = new ServerSocket(0, 1, InetAddress.getLoopbackAddress())) {
            return socket.getLocalPort();
        } catch (Exception failure) {
            throw new IllegalStateException(failure);
        }
    }

    private void insert(String eventId, long createdAt) throws SQLException {
        try (java.sql.Connection connection = DriverManager.getConnection(URL)) {
            OutboxMessage message = FakeBroker.message(eventId);
            java.util.Map<String, Object> headers = new java.util.LinkedHashMap<>(message.headers());
            headers.put("cloudEvents_source", "https://e.yildizskylab.com/realms/e-skylab");
            sql.insert(connection, UUID.randomUUID().toString(),
                    new OutboxMessage(eventId, message.routingKey(), message.time(), headers, message.body()), createdAt);
        }
    }

    private long pending() throws Exception {
        return store.backlog().pending();
    }

    private long pendingQuietly() {
        try {
            return pending();
        } catch (Exception failure) {
            return -1;
        }
    }

    private String lastError(String eventId) {
        try (java.sql.Connection connection = DriverManager.getConnection(URL);
                PreparedStatement statement = connection.prepareStatement(
                        "SELECT LAST_ERROR FROM " + OutboxSql.TABLE + " WHERE EVENT_ID = ?")) {
            statement.setString(1, eventId);
            try (ResultSet result = statement.executeQuery()) {
                return result.next() ? result.getString(1) : null;
            }
        } catch (SQLException failure) {
            return null;
        }
    }

    /** Takes exactly count messages of the test queue (waiting a little for them). */
    private List<GetResponse> take(int count) throws Exception {
        List<GetResponse> messages = new ArrayList<>();
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10);
        while (messages.size() < count && System.nanoTime() < deadline) {
            GetResponse response = adminChannel.basicGet(QUEUE, true);
            if (response == null) {
                Thread.sleep(50);
            } else {
                messages.add(response);
            }
        }
        assertEquals(count, messages.size());
        return messages;
    }

    private static void await(BooleanSupplier condition, int seconds) {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(seconds);
        while (!condition.getAsBoolean()) {
            if (System.nanoTime() > deadline) {
                throw new AssertionError("condition not reached in " + seconds + " s");
            }
            try {
                Thread.sleep(50);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                throw new AssertionError(interrupted);
            }
        }
    }

    /** A transaction per call on a new connection; failNextCommit rolls the next one back after its work. */
    private static final class TestDatabase implements JdbcOutboxStore.Database {
        volatile boolean failNextCommit;

        @Override
        public <T> T inTransaction(JdbcOutboxStore.Work<T> work) throws Exception {
            try (java.sql.Connection connection = DriverManager.getConnection(URL)) {
                connection.setAutoCommit(false);
                try {
                    T result = work.run(connection);
                    if (failNextCommit && result instanceof Integer taken && taken > 0) {
                        failNextCommit = false;
                        throw new SQLException("the commit was lost");
                    }
                    connection.commit();
                    return result;
                } catch (Exception failure) {
                    connection.rollback();
                    throw failure;
                }
            }
        }
    }
}
