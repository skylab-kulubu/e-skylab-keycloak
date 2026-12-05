package com.github.aznamier.keycloak.event.provider;

import com.github.aznamier.keycloak.event.provider.FakeBroker.Answer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;

import java.util.List;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.BooleanSupplier;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

class OutboxRelayTest {

    private final FakeBroker broker = new FakeBroker();
    private final AtomicLong now = new AtomicLong(1_789_833_600_000L);
    private final MemoryOutbox outbox = new MemoryOutbox();
    private final RabbitMqPublisher publisher = new RabbitMqPublisher("keycloak.events", broker.connector(), now::get, 200);
    private OutboxRelay relay;

    @AfterEach
    void stop() {
        if (relay != null) {
            relay.close();
        }
        publisher.close();
    }

    private OutboxRelay relay(long pollMillis) {
        relay = new OutboxRelay(publisher, now::get, pollMillis);
        return relay;
    }

    @Test
    void confirmedRowsLeaveTheOutbox() throws Exception {
        relay(60_000);
        outbox.add(FakeBroker.message("a"), now.get());
        outbox.add(FakeBroker.message("b"), now.get());
        publisher.ready(true);

        assertEquals(2, relay.pass(outbox));

        assertEquals(0, outbox.rows.size());
        assertEquals(List.of("a", "b"), broker.published.stream().map(m -> m.properties().getMessageId()).toList());
    }

    @Test
    void aFailedRowWaitsWithItsReasonAndAGrowingPause() throws Exception {
        relay(60_000);
        outbox.add(FakeBroker.message("a"), now.get());
        MemoryOutbox.Row nacked = outbox.add(FakeBroker.message("b"), now.get());
        MemoryOutbox.Row returned = outbox.add(FakeBroker.message("c"), now.get());
        publisher.ready(true);
        broker.answers.addAll(List.of(Answer.ACK, Answer.NACK, Answer.RETURN));

        relay.pass(outbox);

        assertEquals(2, outbox.rows.size());
        assertEquals(1, nacked.attempts);
        assertEquals("nack", nacked.lastError);
        assertEquals(now.get() + 1_000, nacked.nextAttemptAt);
        assertEquals("returned", returned.lastError);

        assertEquals(0, relay.pass(outbox), "not due before its time");
        now.addAndGet(1_000);
        broker.answer = Answer.NACK;
        assertEquals(2, relay.pass(outbox));
        assertEquals(2, nacked.attempts);
        assertEquals(now.get() + 2_000, nacked.nextAttemptAt);
    }

    @Test
    void theRetryWaitDoublesFromASecondToFiveMinutes() {
        assertEquals(1_000, OutboxRelay.retryWait(1));
        assertEquals(2_000, OutboxRelay.retryWait(2));
        assertEquals(256_000, OutboxRelay.retryWait(9));
        assertEquals(300_000, OutboxRelay.retryWait(10));
        assertEquals(300_000, OutboxRelay.retryWait(1_000));
        assertEquals(1_000, OutboxRelay.retryWait(0));
    }

    /** A row the broker confirmed whose delete was lost goes again, with the same id: the consumer drops it. */
    @Test
    void aConfirmedRowWhoseDeleteIsLostIsPublishedAgainWithTheSameId() throws Exception {
        relay(60_000);
        outbox.add(FakeBroker.message("a"), now.get());
        publisher.ready(true);
        outbox.failNextCommit = true;

        assertThrows(IllegalStateException.class, () -> relay.pass(outbox));
        assertEquals(1, outbox.rows.size(), "the transaction rolled back: the row stays");

        relay.pass(outbox);

        assertEquals(0, outbox.rows.size());
        assertEquals(2, broker.published.size());
        assertEquals(broker.published.get(0).properties().getMessageId(), broker.published.get(1).properties().getMessageId());
        assertEquals(broker.published.get(0).properties().getHeaders().get("cloudEvents_id"),
                broker.published.get(1).properties().getHeaders().get("cloudEvents_id"));
    }

    /** Broker down: the rows wait, the database is not touched, nothing is lost; back up, they all go. */
    @Test
    void whileTheBrokerIsDownTheRowsWaitAndGoOnceItIsBack() {
        broker.refuse = true;
        relay(10);
        relay.start();
        outbox.add(FakeBroker.message("a"), now.get());
        outbox.add(FakeBroker.message("b"), now.get());
        relay.attach(outbox);

        await(() -> publisher.connectFailures() >= 1);
        sleep(100);
        assertEquals(0, outbox.transactions.get(), "no relay transaction while the broker is down");
        assertEquals(2, outbox.rows.size());

        broker.refuse = false;
        now.addAndGet(RabbitMqPublisher.MAX_RETRY_MILLIS);
        await(() -> outbox.rows.isEmpty());
        assertEquals(List.of("a", "b"), broker.published.stream().map(m -> m.properties().getMessageId()).toList());
    }

    /** While the broker blocks publishing the rows wait too, and go when it unblocks. */
    @Test
    void whileTheBrokerBlocksTheRowsWait() throws Exception {
        relay(10);
        relay.start();
        await(publisher::connected);
        broker.block();
        outbox.add(FakeBroker.message("a"), now.get());
        relay.attach(outbox);

        sleep(100);
        assertEquals(0, outbox.transactions.get());
        assertEquals(1, outbox.rows.size());

        broker.unblock();
        await(() -> outbox.rows.isEmpty());
    }

    @Test
    void aWakeStartsAPassAtOnce() {
        relay(60_000);
        relay.start();
        await(publisher::connected);
        relay.attach(outbox);
        await(() -> outbox.transactions.get() >= 1 || relay.lastReadSeconds() > 0);

        outbox.add(FakeBroker.message("a"), now.get());
        relay.wake();

        await(() -> outbox.rows.isEmpty());
    }

    /**
     * An Error in the relay's cycle (a LinkageError of the JDBC driver) does not end its thread, which
     * would leave every row unsent and say nothing: it is counted and the next cycle sends the rows.
     */
    @Test
    void anErrorDoesNotStopTheRelay() {
        relay(10);
        outbox.failNextRelay = new NoClassDefFoundError("org/postgresql/jdbc/PgResultSet");
        outbox.add(FakeBroker.message("a"), now.get());
        relay.start();
        relay.attach(outbox);

        await(() -> relay.crashes() == 1);
        await(() -> outbox.rows.isEmpty());
        assertTrue(relay.running());
        assertEquals(List.of("a"), broker.published.stream().map(m -> m.properties().getMessageId()).toList());

        relay.close();
        assertFalse(relay.running());
    }

    @Test
    void theBacklogIsReadForTheMetrics() {
        relay(60_000);
        assertTrue(Double.isNaN(relay.pending()), "nothing before the first read");
        assertTrue(Double.isNaN(relay.oldestPendingSeconds()));
        assertEquals(0, relay.lastReadSeconds());

        outbox.add(FakeBroker.message("a"), now.get() - 90_000);
        outbox.add(FakeBroker.message("b"), now.get());
        relay.readBacklog(outbox, now.get());

        assertEquals(2, relay.pending());
        assertEquals(90, relay.oldestPendingSeconds());
        assertEquals(now.get() / 1000.0, relay.lastReadSeconds());
        now.addAndGet(10_000);
        assertEquals(100, relay.oldestPendingSeconds(), "the age grows between reads");

        outbox.rows.clear();
        relay.readBacklog(outbox, now.get());
        assertEquals(0, relay.pending());
        assertEquals(0, relay.oldestPendingSeconds());
    }

    @Test
    void aFailedReadIsCountedAndTheLastValuesStay() {
        relay(60_000);
        outbox.add(FakeBroker.message("a"), now.get());
        relay.readBacklog(outbox, now.get());
        double lastRead = relay.lastReadSeconds();

        outbox.failReads = true;
        now.addAndGet(30_000);
        relay.readBacklog(outbox, now.get());

        assertEquals(1, relay.readErrors());
        assertEquals(1, relay.pending());
        assertEquals(lastRead, relay.lastReadSeconds());
    }

    /**
     * The relay never gives up a row (as core's core_event_outbox): a row the broker has not confirmed
     * for weeks stays, its age shows in the backlog (the watchdog's alarm), and it is published once
     * the broker confirms it.
     */
    @Test
    void anOldRowIsNeverGivenUpAndGoesOnceTheBrokerConfirms() throws Exception {
        relay(60_000);
        long thirtyDays = TimeUnit.DAYS.toMillis(30);
        outbox.add(FakeBroker.message("old"), now.get() - thirtyDays);

        relay.readBacklog(outbox, now.get());

        assertEquals(1, outbox.rows.size());
        assertEquals(1, relay.pending());
        assertEquals(thirtyDays / 1000.0, relay.oldestPendingSeconds());

        publisher.ready(true);
        broker.answers.add(Answer.NACK);
        relay.pass(outbox);
        assertEquals(1, outbox.rows.size());
        assertEquals(1, outbox.rows.values().iterator().next().attempts);

        now.addAndGet(OutboxRelay.MAX_RETRY_WAIT_MILLIS);
        broker.answers.add(Answer.ACK);
        relay.pass(outbox);
        assertTrue(outbox.rows.isEmpty());
        relay.readBacklog(outbox, now.get());
        assertEquals(0, relay.pending());
        assertEquals(0, relay.oldestPendingSeconds());
    }

    private static void sleep(long millis) {
        try {
            Thread.sleep(millis);
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
        }
    }

    static void await(BooleanSupplier condition) {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
        while (!condition.getAsBoolean()) {
            if (System.nanoTime() > deadline) {
                throw new AssertionError("condition not reached in 5 s");
            }
            sleep(5);
        }
    }
}
