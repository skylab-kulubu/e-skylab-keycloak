package com.github.aznamier.keycloak.event.provider;

import org.jboss.logging.Logger;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.LongSupplier;

/**
 * The outbox's relay: one background thread per Keycloak node (a polling publisher). Woken when a
 * Keycloak transaction that wrote rows commits, and every {@link #POLL_MILLIS} (rows of another node,
 * rows whose retry time came), it takes the due rows in one database transaction, the oldest first and
 * at most {@link #BATCH} ({@code FOR UPDATE SKIP LOCKED}), publishes them on the confirm channel and,
 * in the same transaction, deletes every row the broker confirmed and puts the others off: 1 s,
 * doubling to {@link #MAX_RETRY_WAIT_MILLIS}. A row confirmed whose delete is lost (the commit fails
 * after the ack) is published again with the same id: consumers drop the repeat by (source, id).
 *
 * <p>While the broker is down or blocks the connection the relay does not touch the database: the
 * rows wait. The relay never gives up a row: it stays until the broker confirms it, however long that
 * takes (as core's core_event_outbox). Every {@link #BACKLOG_EVERY_MILLIS} it reads how many rows wait
 * and when the oldest was written (the skylab_outbox_* metrics): the watchdog alarms when the oldest
 * has waited an hour, instead of an event being lost. Its database work starts once Keycloak has
 * migrated its database ({@link #attach}); Keycloak's start-up never waits for it.
 *
 * <p>A failure the cycle does not expect (an Error: a LinkageError, a StackOverflowError) does not end
 * the thread: it is counted (keycloak_to_rabbitmq_relay_errors_total), logged at ERROR at most once a
 * minute, and the next cycle starts after the usual pause. keycloak_to_rabbitmq_relay_running is 1
 * while the thread runs.
 */
final class OutboxRelay implements AutoCloseable {

    /** The outbox rows, in Keycloak's database (JdbcOutboxStore) or in memory (tests). */
    interface Store {
        /**
         * In one transaction: takes at most limit rows due at now, the oldest first, hands them to the
         * sender and applies its verdicts (deletes the sent rows, puts the others off); returns how
         * many rows it took.
         */
        int relay(long now, int limit, Sender sender) throws Exception;

        OutboxSql.Backlog backlog() throws Exception;
    }

    /** Publishes the rows; one verdict for each, in order. */
    @FunctionalInterface
    interface Sender {
        List<Verdict> send(List<OutboxSql.Row> rows);
    }

    /** A row is deleted (sent) or tried again at nextAttemptAt, its last error reason. */
    record Verdict(boolean sent, long nextAttemptAt, String reason) {
        static final Verdict SENT = new Verdict(true, 0, null);
    }

    static final long POLL_MILLIS = 2_000;
    static final int BATCH = 50;
    static final long BACKLOG_EVERY_MILLIS = 30_000;
    static final long MAX_RETRY_WAIT_MILLIS = TimeUnit.MINUTES.toMillis(5);
    static final long WARN_EVERY_MILLIS = 60_000;
    static final long STOP_MILLIS = 2_000;

    private static final Logger LOG = Logger.getLogger(OutboxRelay.class);

    private final RabbitMqPublisher publisher;
    private final LongSupplier clock;
    private final long pollMillis;
    private final Thread thread;
    private final Object signal = new Object();
    private boolean woken;
    private volatile boolean closing;
    private volatile Store store;
    private final AtomicLong readErrors = new AtomicLong();
    /** The last good backlog read; -1 before the first. */
    private volatile long pending = -1;
    private volatile long oldestCreatedAt;
    private volatile long lastReadAt;
    private long backlogAt;
    private long warnedAt = Long.MIN_VALUE;
    private long crashedAt = Long.MIN_VALUE;
    private final AtomicLong crashes = new AtomicLong();
    private volatile boolean running;

    OutboxRelay(RabbitMqPublisher publisher) {
        this(publisher, System::currentTimeMillis, POLL_MILLIS);
    }

    OutboxRelay(RabbitMqPublisher publisher, LongSupplier clock, long pollMillis) {
        this.publisher = publisher;
        this.clock = clock;
        this.pollMillis = pollMillis;
        this.thread = new Thread(this::run, "keycloak-to-rabbitmq-relay");
        this.thread.setDaemon(true);
    }

    /** Starts the thread: it connects to the broker at once (the start-up attempt), in the background. */
    void start() {
        thread.start();
    }

    /** The outbox is ready (Keycloak migrated its database): the relay starts its database work. */
    void attach(Store outbox) {
        store = outbox;
        wake();
    }

    /** Asks for a pass now: a transaction that wrote rows committed. Never blocks. */
    void wake() {
        synchronized (signal) {
            woken = true;
            signal.notifyAll();
        }
    }

    /** Unexpected failures of the relay's cycle since start (an Error above all); it carried on after each. */
    long crashes() {
        return crashes.get();
    }

    /** True while the relay's thread runs; false before start, after close and if an error ended it. */
    boolean running() {
        return running && thread.isAlive();
    }

    /** Failed backlog reads since start. */
    long readErrors() {
        return readErrors.get();
    }

    /** Rows waiting at the last good read; NaN before the first. */
    double pending() {
        long value = pending;
        return value < 0 ? Double.NaN : value;
    }

    /** Seconds since the oldest waiting row was written, at the last good read's backlog; 0 when none. */
    double oldestPendingSeconds() {
        long value = pending;
        if (value < 0) {
            return Double.NaN;
        }
        if (value == 0) {
            return 0;
        }
        return Math.max(0, clock.getAsLong() - oldestCreatedAt) / 1000.0;
    }

    /** Unix time of the last good backlog read in seconds; 0 before the first. */
    double lastReadSeconds() {
        return lastReadAt / 1000.0;
    }

    private void run() {
        running = true;
        try {
            boolean startUp = true;
            while (!closing) {
                boolean more = false;
                try {
                    if (startUp) {
                        startUp = false;
                        publisher.ready(true);
                    }
                    more = cycle();
                } catch (Throwable failure) {
                    // What pass and readBacklog do not expect, an Error above all (a LinkageError, a
                    // StackOverflowError, an OutOfMemoryError): the thread does not end with it, silently,
                    // leaving the rows unsent. It is counted and logged, and the next cycle starts after
                    // the usual pause (a JVM set to exit on OutOfMemoryError exits all the same).
                    crashed(failure);
                }
                if (!more) {
                    pause();
                }
            }
        } finally {
            running = false;
        }
    }

    /** One cycle of the thread: true if a full batch went (another pass at once). */
    private boolean cycle() {
        Store outbox = store;
        if (outbox == null) {
            publisher.ready(false);
            return false;
        }
        long now = clock.getAsLong();
        if (now >= backlogAt) {
            backlogAt = now + BACKLOG_EVERY_MILLIS;
            readBacklog(outbox, now);
        }
        if (!publisher.ready(false)) {
            return false;
        }
        try {
            return pass(outbox) == BATCH;
        } catch (Exception failure) {
            warn("could not relay the outbox (" + RabbitMqPublisher.causes(failure)
                    + "); the rows stay and are tried again", failure);
            return false;
        }
    }

    /** An unexpected failure of the thread's cycle: counted, an ERROR line (at most one a minute). */
    private void crashed(Throwable failure) {
        crashes.incrementAndGet();
        long now = clock.getAsLong();
        if (crashedAt == Long.MIN_VALUE || now - crashedAt >= WARN_EVERY_MILLIS) {
            crashedAt = now;
            LOG.errorf(failure, "keycloak-to-rabbitmq relay failed unexpectedly (%s); it carries on, the rows stay "
                    + "and are tried again", RabbitMqPublisher.causes(failure));
        }
    }

    /** One pass; returns how many rows it took. */
    int pass(Store outbox) throws Exception {
        return outbox.relay(clock.getAsLong(), BATCH, rows -> {
            List<OutboxMessage> messages = new ArrayList<>(rows.size());
            rows.forEach(row -> messages.add(row.message()));
            List<RabbitMqPublisher.Outcome> outcomes = publisher.publish(messages);
            long now = clock.getAsLong();
            List<Verdict> verdicts = new ArrayList<>(rows.size());
            for (int i = 0; i < rows.size(); i++) {
                RabbitMqPublisher.Outcome outcome = outcomes.get(i);
                verdicts.add(outcome == RabbitMqPublisher.Outcome.CONFIRMED
                        ? Verdict.SENT
                        : new Verdict(false, now + retryWait(rows.get(i).attempts() + 1), outcome.tag));
            }
            return verdicts;
        });
    }

    /** The wait before a row's next try after its attempts-th failure: 1 s doubling, at most 5 min. */
    static long retryWait(int attempts) {
        int n = Math.max(1, attempts);
        if (n > 10) {
            return MAX_RETRY_WAIT_MILLIS;
        }
        return Math.min(1_000L << (n - 1), MAX_RETRY_WAIT_MILLIS);
    }

    /** Reads the backlog (every BACKLOG_EVERY_MILLIS). No row is ever deleted here. */
    void readBacklog(Store outbox, long now) {
        try {
            OutboxSql.Backlog backlog = outbox.backlog();
            oldestCreatedAt = backlog.oldestCreatedAt();
            pending = backlog.pending();
            lastReadAt = clock.getAsLong();
        } catch (Exception failure) {
            readErrors.incrementAndGet();
            warn("could not read the outbox backlog (" + RabbitMqPublisher.causes(failure) + ")", failure);
        }
    }

    /** At most one WARN line a minute. */
    private void warn(String what, Throwable failure) {
        long now = clock.getAsLong();
        if (warnedAt == Long.MIN_VALUE || now - warnedAt >= WARN_EVERY_MILLIS) {
            warnedAt = now;
            LOG.warnf("keycloak-to-rabbitmq %s", what);
        }
        LOG.debug("keycloak-to-rabbitmq relay failure", failure);
    }

    private void pause() {
        synchronized (signal) {
            if (!woken && !closing) {
                try {
                    signal.wait(pollMillis);
                } catch (InterruptedException interrupted) {
                    Thread.currentThread().interrupt();
                    closing = true;
                }
            }
            woken = false;
        }
    }

    /**
     * Stops the thread. A pass in flight ends within STOP_MILLIS, or the connection is dropped so its
     * wait for confirms ends; unconfirmed rows stay in the outbox for the next start.
     */
    @Override
    public void close() {
        closing = true;
        wake();
        try {
            thread.join(STOP_MILLIS);
            if (thread.isAlive()) {
                publisher.abort();
                thread.join(1_000);
            }
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
        }
    }
}
