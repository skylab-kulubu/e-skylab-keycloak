package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.AMQP;
import com.rabbitmq.client.Channel;
import com.rabbitmq.client.ConfirmListener;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ReturnListener;
import com.rabbitmq.client.ShutdownListener;
import com.rabbitmq.client.ShutdownSignalException;
import org.jboss.logging.Logger;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.TreeMap;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicLongArray;
import java.util.function.LongSupplier;

/**
 * The provider's one connection to the broker, used by the relay's thread only ({@link OutboxRelay}).
 * It publishes a batch of outbox messages on one confirm channel, one after the other without waiting
 * (order is not guaranteed, ADR-0071 decision 5), every message persistent and {@code mandatory},
 * and says for each one whether the broker confirmed it ({@code basic.ack} for a message it did not
 * return) or why not ({@link Outcome}). Only a confirmed message leaves the outbox. RabbitMQ's
 * reliability guide: publisher confirms, persistent messages, mandatory.
 *
 * <p>Nothing here is on a Keycloak request: the listener writes to the outbox table in the request's
 * transaction and returns. A broker that is down, unreachable, slow or blocked by a resource alarm
 * only makes rows wait in the outbox. The connection is opened again after a failure, not sooner than
 * {@link #RETRY_MILLIS}, doubling to {@link #MAX_RETRY_MILLIS}. Automatic recovery is off.
 */
final class RabbitMqPublisher implements AutoCloseable {

    /** Opens a connection (the factory's ConnectionFactory, a fake in tests). */
    @FunctionalInterface
    interface Connector {
        Connection open() throws Exception;
    }

    /** What became of one message of a batch; a failure's tag is a fixed word (metrics, LAST_ERROR). */
    enum Outcome {
        /** basic.ack for a message the broker did not return: it is in a queue (or in unrouted). */
        CONFIRMED(null),
        /** basic.nack: the broker could not take it (an internal error, a full queue with reject-publish). */
        NACK("nack"),
        /** basic.return: mandatory and no queue took it (the exchange has no alternate exchange). */
        RETURNED("returned"),
        /** No confirm within CONFIRM_TIMEOUT_MILLIS: the connection is dropped and opened again. */
        TIMEOUT("timeout"),
        /** The channel closed (no exchange: 404, no permission: 403, the connection lost). */
        CLOSED("closed"),
        /** The broker blocks publishing (a resource alarm, connection.blocked). */
        BLOCKED("blocked");

        final String tag;

        Outcome(String tag) {
            this.tag = tag;
        }
    }

    /** Every failure, in a stable order (the metrics show each from the start). */
    static final List<Outcome> FAILURES = List.of(Outcome.NACK, Outcome.RETURNED, Outcome.TIMEOUT, Outcome.CLOSED,
            Outcome.BLOCKED);

    static final long RETRY_MILLIS = 5_000;
    static final long MAX_RETRY_MILLIS = 60_000;
    static final long CONFIRM_TIMEOUT_MILLIS = 5_000;
    static final long WARN_EVERY_MILLIS = 60_000;
    /** A connection failure's line: at most this many causes, each message at most MESSAGE_CHARS. */
    static final int MAX_CAUSES = 4;
    static final int MESSAGE_CHARS = 200;

    private static final Logger LOG = Logger.getLogger(RabbitMqPublisher.class);

    private final String exchange;
    private final Connector connector;
    private final LongSupplier clock;
    private final long confirmTimeoutMillis;
    private final AtomicLong published = new AtomicLong();
    private final AtomicLong connectFailures = new AtomicLong();
    private final AtomicLongArray failures = new AtomicLongArray(Outcome.values().length);
    private volatile boolean blocked;
    /** close() was called: a connection the relay opens after this is closed at once. */
    private volatile boolean closed;
    private volatile Connection connection;
    private Channel channel;
    private Confirms confirms;
    /** The channel was let go while the broker blocked its connection: closed once it unblocks. */
    private boolean letGo;
    private long retryAt;
    private long retryWait = RETRY_MILLIS;
    private final long[] warnedAt = new long[Outcome.values().length];

    RabbitMqPublisher(String exchange, Connector connector) {
        this(exchange, connector, System::currentTimeMillis, CONFIRM_TIMEOUT_MILLIS);
    }

    RabbitMqPublisher(String exchange, Connector connector, LongSupplier clock, long confirmTimeoutMillis) {
        this.exchange = exchange;
        this.connector = connector;
        this.clock = clock;
        this.confirmTimeoutMillis = confirmTimeoutMillis;
        Arrays.fill(warnedAt, Long.MIN_VALUE);
    }

    /** Messages the broker confirmed since start. */
    long published() {
        return published.get();
    }

    /** Messages that failed for this reason since start (each failed attempt counts). */
    long failures(Outcome reason) {
        return failures.get(reason.ordinal());
    }

    /** Failed connection attempts since start (the start-up one included). */
    long connectFailures() {
        return connectFailures.get();
    }

    /** The publisher holds an open connection to the broker now. */
    boolean connected() {
        Connection current = connection;
        return current != null && current.isOpen();
    }

    boolean blocked() {
        return blocked;
    }

    /**
     * A confirm channel to publish on: the open one, or a new one when the retry pause allows; false
     * while the broker blocks the connection or none can be opened. startUp only names the attempt in
     * its log lines.
     */
    boolean ready(boolean startUp) {
        if (closed) {
            return false;
        }
        Connection current = connection;
        if (blocked) {
            if (current != null && current.isOpen()) {
                return false;
            }
            // The blocked connection is gone (the broker restarted to clear its alarm, the network
            // dropped it): the broker never sends it connection.unblocked, so the flag goes with it.
            blocked = false;
        }
        if (channel != null && channel.isOpen() && !letGo) {
            return true;
        }
        closeChannel();
        if (clock.getAsLong() < retryAt) {
            return false;
        }
        try {
            if (current == null || !current.isOpen()) {
                current = connector.open();
                if (closed) {
                    // close() returned while this thread was connecting: nobody would close it.
                    closeQuietly(current);
                    return false;
                }
                current.addBlockedListener(reason -> {
                    blocked = true;
                    LOG.warnf("keycloak-to-rabbitmq: the broker blocks publishing (%s); events wait in the outbox until it unblocks",
                            reason);
                }, () -> {
                    blocked = false;
                    LOG.info("keycloak-to-rabbitmq: the broker unblocked publishing");
                });
                blocked = false;
                connection = current;
                retryWait = RETRY_MILLIS;
                LOG.infof("keycloak-to-rabbitmq connected to the broker%s", startUp ? " at start-up" : "");
            }
            Channel opened = current.createChannel();
            if (opened == null) {
                // The connection's channel limit: wait as after a failed attempt.
                pause();
                return false;
            }
            Confirms listener = new Confirms();
            try {
                opened.addConfirmListener(listener);
                opened.addReturnListener(listener);
                opened.addShutdownListener(listener);
                opened.confirmSelect();
            } catch (Exception | Error failure) {
                // The channel opened but is no confirm channel: closed here, or it holds one of the
                // connection's channels until the connection goes.
                closeQuietly(opened);
                throw failure;
            }
            channel = opened;
            confirms = listener;
            return true;
        } catch (Exception exception) {
            long wait = retryWait;
            LOG.warnf("keycloak-to-rabbitmq could not connect to the broker%s: %s; authentication remains available, "
                    + "events wait in the outbox until it connects, the next attempt not before %d s",
                    startUp ? " at start-up" : "", causes(exception), wait / 1000);
            LOG.debug("keycloak-to-rabbitmq connection failure", exception);
            closeChannel();
            pause();
            // Last: who reads the count sees the retry pause already set.
            connectFailures.incrementAndGet();
            return false;
        }
    }

    /**
     * Publishes the messages on the confirm channel ({@link #ready} first) and waits for the broker's
     * confirms, at most CONFIRM_TIMEOUT_MILLIS; returns each message's outcome, in order.
     */
    List<Outcome> publish(List<OutboxMessage> messages) {
        int count = messages.size();
        Outcome[] outcomes = new Outcome[count];
        Channel current = channel;
        Confirms listener = confirms;
        if (current == null || listener == null || !current.isOpen() || letGo || blocked) {
            Arrays.fill(outcomes, blocked ? Outcome.BLOCKED : Outcome.CLOSED);
            return finish(messages, outcomes, Set.of());
        }
        listener.begin(count);
        int sent = 0;
        boolean stoppedByBlock = false;
        try {
            for (OutboxMessage message : messages) {
                if (blocked) {
                    stoppedByBlock = true;
                    break;
                }
                long sequence = current.getNextPublishSeqNo();
                listener.sent(sequence, sent);
                current.basicPublish(exchange, message.routingKey(), true, message.properties(), message.bodyBytes());
                sent++;
            }
        } catch (Exception exception) {
            LOG.debug("keycloak-to-rabbitmq publish failed", exception);
            listener.broke();
        }
        long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(confirmTimeoutMillis);
        try {
            listener.await(deadline);
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
        }
        Set<String> returned = listener.results(outcomes);
        boolean timedOut = false;
        for (int i = 0; i < count; i++) {
            if (outcomes[i] != null) {
                continue;
            }
            if (i >= sent) {
                outcomes[i] = stoppedByBlock || blocked ? Outcome.BLOCKED : Outcome.CLOSED;
            } else if (listener.shut()) {
                outcomes[i] = Outcome.CLOSED;
            } else if (blocked) {
                outcomes[i] = Outcome.BLOCKED;
            } else {
                outcomes[i] = Outcome.TIMEOUT;
                timedOut = true;
            }
        }
        listener.end();
        if (timedOut) {
            // The broker left a publish unanswered: the connection goes, a new one is opened later.
            LOG.debug("keycloak-to-rabbitmq: no confirm in time, the connection is dropped");
            abortConnection();
            pause();
        } else if (listener.shut() || !current.isOpen()) {
            closeChannel();
        } else if (blocked && Arrays.asList(outcomes).contains(Outcome.BLOCKED)) {
            // Closing the channel would wait for a broker that does not read the connection now.
            letGo = true;
        }
        return finish(messages, outcomes, returned);
    }

    /** Counts the outcomes, turns a confirmed message the broker returned into RETURNED, warns. */
    private List<Outcome> finish(List<OutboxMessage> messages, Outcome[] outcomes, Set<String> returned) {
        int[] failed = new int[Outcome.values().length];
        for (int i = 0; i < outcomes.length; i++) {
            if (outcomes[i] == Outcome.CONFIRMED && returned.contains(messages.get(i).eventId())) {
                outcomes[i] = Outcome.RETURNED;
            }
            if (outcomes[i] == Outcome.CONFIRMED) {
                published.incrementAndGet();
                LOG.tracef("keycloak-to-rabbitmq published event: %s", messages.get(i).routingKey());
            } else {
                failures.incrementAndGet(outcomes[i].ordinal());
                failed[outcomes[i].ordinal()]++;
            }
        }
        long now = clock.getAsLong();
        for (Outcome reason : FAILURES) {
            int n = failed[reason.ordinal()];
            // The first failure of each reason, then at most one line a minute for it.
            if (n > 0 && (warnedAt[reason.ordinal()] == Long.MIN_VALUE || now - warnedAt[reason.ordinal()] >= WARN_EVERY_MILLIS)) {
                warnedAt[reason.ordinal()] = now;
                LOG.warnf("keycloak-to-rabbitmq could not publish %d event(s) (%s); they wait in the outbox and are tried again",
                        n, reason.tag);
            }
        }
        return List.of(outcomes);
    }

    private void pause() {
        retryAt = clock.getAsLong() + retryWait;
        retryWait = Math.min(retryWait * 2, MAX_RETRY_MILLIS);
    }

    /**
     * The failure and its causes, short: "Type: message" for each, the outermost first, a cause whose
     * message its wrapper already says left out, the root cause always kept (an expired certificate,
     * a name the certificate does not hold, a refused connection). Exception messages of the TLS and
     * AMQP stacks carry no password.
     */
    static String causes(Throwable failure) {
        List<String> parts = new ArrayList<>();
        String previous = null;
        Throwable cause = failure;
        for (int depth = 0; cause != null && depth < 10; depth++, cause = cause.getCause()) {
            String message = cause.getMessage() == null ? "" : cause.getMessage().replaceAll("\\s+", " ").trim();
            boolean root = cause.getCause() == null || cause.getCause() == cause || depth == 9;
            boolean said = previous != null && (message.isEmpty() || previous.contains(message));
            if (said && !root) {
                continue;
            }
            if (!said) {
                previous = message;
            }
            if (said || message.isEmpty()) {
                parts.add(cause.getClass().getSimpleName());
            } else {
                parts.add(cause.getClass().getSimpleName() + ": "
                        + (message.length() > MESSAGE_CHARS ? message.substring(0, MESSAGE_CHARS) + "…" : message));
            }
            if (cause.getCause() == cause) {
                break;
            }
        }
        if (parts.size() > MAX_CAUSES) {
            List<String> kept = new ArrayList<>(parts.subList(0, MAX_CAUSES - 1));
            kept.add(parts.get(parts.size() - 1));
            parts = kept;
        }
        return String.join(" <- ", parts);
    }

    private void closeChannel() {
        Channel current = channel;
        channel = null;
        confirms = null;
        letGo = false;
        if (current == null || !current.isOpen()) {
            return;
        }
        try {
            current.close();
        } catch (Exception exception) {
            LOG.debug("Could not close RabbitMQ channel", exception);
        }
    }

    private void abortConnection() {
        channel = null;
        confirms = null;
        letGo = false;
        Connection current = connection;
        connection = null;
        if (current != null) {
            try {
                current.abort(1_000);
            } catch (Exception exception) {
                LOG.debug("Could not abort RabbitMQ connection", exception);
            }
        }
        blocked = false;
    }

    private static void closeQuietly(Channel opened) {
        try {
            if (opened.isOpen()) {
                opened.close();
            }
        } catch (Exception exception) {
            LOG.debug("Could not close RabbitMQ channel", exception);
        }
    }

    private static void closeQuietly(Connection current) {
        try {
            current.close(1_000);
        } catch (Exception exception) {
            LOG.debug("Could not close RabbitMQ connection", exception);
        }
    }

    /**
     * Drops the connection without waiting for the broker: what the relay is waiting on ends at once
     * (Keycloak stops and the relay is still waiting for confirms).
     */
    void abort() {
        Connection current = connection;
        if (current != null) {
            try {
                current.abort(1_000);
            } catch (Exception exception) {
                LOG.debug("Could not abort RabbitMQ connection", exception);
            }
        }
    }

    /** Closes the connection. Unconfirmed rows stay in the outbox; nothing is lost. */
    @Override
    public void close() {
        closed = true;
        Connection current = connection;
        if (current != null && current.isOpen()) {
            closeQuietly(current);
        }
    }

    /**
     * The confirms, returns and shutdown of one channel, for the batch in flight. The channel's
     * listener thread calls the handlers; the relay's thread waits in {@link #await}.
     */
    private static final class Confirms implements ConfirmListener, ReturnListener, ShutdownListener {
        private final Object lock = new Object();
        /** Sequence number of every sent, unconfirmed message: its index in the batch. */
        private final TreeMap<Long, Integer> unconfirmed = new TreeMap<>();
        private final Set<String> returned = new HashSet<>();
        private Outcome[] outcomes;
        private boolean shut;
        private boolean broke;

        void begin(int count) {
            synchronized (lock) {
                unconfirmed.clear();
                returned.clear();
                outcomes = new Outcome[count];
                broke = false;
            }
        }

        void sent(long sequence, int index) {
            synchronized (lock) {
                unconfirmed.put(sequence, index);
            }
        }

        void broke() {
            synchronized (lock) {
                broke = true;
                lock.notifyAll();
            }
        }

        boolean shut() {
            synchronized (lock) {
                return shut || broke;
            }
        }

        /** Until every sent message is confirmed, the channel shuts, publishing broke, or the deadline. */
        void await(long deadlineNanos) throws InterruptedException {
            synchronized (lock) {
                while (!unconfirmed.isEmpty() && !shut && !broke) {
                    long left = deadlineNanos - System.nanoTime();
                    if (left <= 0) {
                        return;
                    }
                    TimeUnit.NANOSECONDS.timedWait(lock, left);
                }
            }
        }

        /** Copies the confirmed and nacked outcomes into outcomes; returns the returned message ids. */
        Set<String> results(Outcome[] into) {
            synchronized (lock) {
                for (int i = 0; i < into.length && outcomes != null && i < outcomes.length; i++) {
                    into[i] = outcomes[i];
                }
                return Set.copyOf(returned);
            }
        }

        /** The batch is over: a late confirm of it is ignored. */
        void end() {
            synchronized (lock) {
                outcomes = null;
                unconfirmed.clear();
            }
        }

        @Override
        public void handleAck(long deliveryTag, boolean multiple) {
            resolve(deliveryTag, multiple, Outcome.CONFIRMED);
        }

        @Override
        public void handleNack(long deliveryTag, boolean multiple) {
            resolve(deliveryTag, multiple, Outcome.NACK);
        }

        private void resolve(long deliveryTag, boolean multiple, Outcome outcome) {
            synchronized (lock) {
                if (outcomes == null) {
                    return;
                }
                if (multiple) {
                    var confirmed = unconfirmed.headMap(deliveryTag, true);
                    confirmed.values().forEach(index -> outcomes[index] = outcome);
                    confirmed.clear();
                } else {
                    Integer index = unconfirmed.remove(deliveryTag);
                    if (index != null) {
                        outcomes[index] = outcome;
                    }
                }
                lock.notifyAll();
            }
        }

        /** Comes before the ack of the same message (RabbitMQ: a returned mandatory message). */
        @Override
        public void handleReturn(int replyCode, String replyText, String exchange, String routingKey,
                AMQP.BasicProperties properties, byte[] body) {
            synchronized (lock) {
                if (properties != null && properties.getMessageId() != null) {
                    returned.add(properties.getMessageId());
                }
            }
        }

        @Override
        public void shutdownCompleted(ShutdownSignalException cause) {
            synchronized (lock) {
                shut = true;
                lock.notifyAll();
            }
        }
    }
}
