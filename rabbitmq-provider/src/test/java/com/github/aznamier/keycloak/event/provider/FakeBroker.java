package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.AMQP;
import com.rabbitmq.client.BlockedCallback;
import com.rabbitmq.client.Channel;
import com.rabbitmq.client.ConfirmListener;
import com.rabbitmq.client.Connection;
import com.rabbitmq.client.ReturnListener;
import com.rabbitmq.client.ShutdownListener;
import com.rabbitmq.client.ShutdownSignalException;
import com.rabbitmq.client.UnblockedCallback;

import java.lang.reflect.Proxy;
import java.net.ConnectException;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Queue;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

/**
 * A broker in memory for the publisher's and the relay's tests: connections and confirm channels as
 * the RabbitMQ Java client gives them, answering every publish as told ({@link Answer}).
 */
final class FakeBroker {

    /** How the broker answers a publish. */
    enum Answer {
        /** basic.ack. */
        ACK,
        /** basic.nack. */
        NACK,
        /** basic.return, then basic.ack (mandatory, no queue). */
        RETURN,
        /** Nothing (a broker that stopped reading). */
        SILENT,
        /** The channel closes (no such exchange: 404). */
        CLOSE,
        /** basic.ack, then connection.blocked (a resource alarm comes on). */
        ACK_THEN_BLOCK
    }

    record Published(String exchange, String routingKey, boolean mandatory, AMQP.BasicProperties properties, String body) {
    }

    /** The answer to every publish, unless answers holds one for it. */
    volatile Answer answer = Answer.ACK;
    /** One answer per publish, first: a mixed batch. */
    final Queue<Answer> answers = new ConcurrentLinkedQueue<>();
    volatile boolean refuse;
    /** confirm.select fails (the channel opened, the connection broke right after). */
    volatile boolean failConfirmSelect;
    /** Runs in connector.open before the connection is made (a test closes the publisher there). */
    volatile Runnable beforeOpen;
    final List<Published> published = new CopyOnWriteArrayList<>();
    final List<String> calls = new CopyOnWriteArrayList<>();
    final AtomicInteger connections = new AtomicInteger();
    final AtomicInteger channels = new AtomicInteger();
    private final AtomicReference<BlockedCallback> blocked = new AtomicReference<>();
    private final AtomicReference<UnblockedCallback> unblocked = new AtomicReference<>();
    private final AtomicReference<AtomicBoolean> connectionOpen = new AtomicReference<>();

    RabbitMqPublisher.Connector connector() {
        return this::open;
    }

    void block() throws Exception {
        blocked.get().handle("low on memory");
    }

    void unblock() throws Exception {
        unblocked.get().handle();
    }

    /** The broker or the network drops the current connection. */
    void dropConnection() {
        AtomicBoolean open = connectionOpen.get();
        if (open != null) {
            open.set(false);
        }
    }

    boolean connectionOpen() {
        AtomicBoolean open = connectionOpen.get();
        return open != null && open.get();
    }

    private Connection open() throws Exception {
        Runnable before = beforeOpen;
        if (before != null) {
            before.run();
        }
        if (refuse) {
            throw new ConnectException("Connection refused");
        }
        connections.incrementAndGet();
        AtomicBoolean open = new AtomicBoolean(true);
        connectionOpen.set(open);
        return proxy(Connection.class, (method, args) -> switch (method) {
            case "isOpen" -> open.get();
            case "close" -> {
                calls.add("connection.close");
                open.set(false);
                yield null;
            }
            case "abort" -> {
                calls.add("connection.abort");
                open.set(false);
                yield null;
            }
            case "createChannel" -> channel(open);
            case "addBlockedListener" -> {
                if (args.length == 2) {
                    blocked.set((BlockedCallback) args[0]);
                    unblocked.set((UnblockedCallback) args[1]);
                }
                yield null;
            }
            default -> null;
        });
    }

    private Channel channel(AtomicBoolean connection) {
        channels.incrementAndGet();
        AtomicBoolean open = new AtomicBoolean(true);
        AtomicReference<ConfirmListener> confirms = new AtomicReference<>();
        AtomicReference<ReturnListener> returns = new AtomicReference<>();
        AtomicReference<ShutdownListener> shutdown = new AtomicReference<>();
        long[] next = {1};
        AtomicReference<Channel> self = new AtomicReference<>();
        Channel channel = proxy(Channel.class, (method, args) -> {
            switch (method) {
                case "isOpen":
                    return open.get() && connection.get();
                case "confirmSelect":
                    calls.add("confirmSelect");
                    if (failConfirmSelect) {
                        throw new java.io.IOException("connection reset");
                    }
                    return null;
                case "addConfirmListener":
                    if (args.length == 1 && args[0] instanceof ConfirmListener listener) {
                        confirms.set(listener);
                    }
                    return null;
                case "addReturnListener":
                    if (args.length == 1 && args[0] instanceof ReturnListener listener) {
                        returns.set(listener);
                    }
                    return null;
                case "addShutdownListener":
                    shutdown.set((ShutdownListener) args[0]);
                    return null;
                case "getNextPublishSeqNo":
                    return next[0];
                case "close":
                    calls.add("channel.close");
                    open.set(false);
                    return null;
                case "basicPublish":
                    if (!open.get() || !connection.get()) {
                        throw new com.rabbitmq.client.AlreadyClosedException(
                                new ShutdownSignalException(false, false, null, self.get()));
                    }
                    long sequence = next[0]++;
                    AMQP.BasicProperties properties = (AMQP.BasicProperties) args[3];
                    published.add(new Published((String) args[0], (String) args[1], (Boolean) args[2], properties,
                            new String((byte[]) args[4], StandardCharsets.UTF_8)));
                    Answer now = answers.poll();
                    switch (now == null ? answer : now) {
                        case ACK -> confirms.get().handleAck(sequence, false);
                        case NACK -> confirms.get().handleNack(sequence, false);
                        case RETURN -> {
                            returns.get().handleReturn(312, "NO_ROUTE", (String) args[0], (String) args[1], properties,
                                    (byte[]) args[4]);
                            confirms.get().handleAck(sequence, false);
                        }
                        case SILENT -> {
                        }
                        case CLOSE -> {
                            open.set(false);
                            shutdown.get().shutdownCompleted(new ShutdownSignalException(false, false, null, self.get()));
                        }
                        case ACK_THEN_BLOCK -> {
                            confirms.get().handleAck(sequence, false);
                            blocked.get().handle("low on memory");
                        }
                    }
                    return null;
                default:
                    return null;
            }
        });
        self.set(channel);
        return channel;
    }

    @FunctionalInterface
    interface Handler {
        Object answer(String method, Object[] args) throws Exception;
    }

    static <T> T proxy(Class<T> type, Handler handler) {
        return type.cast(Proxy.newProxyInstance(
                FakeBroker.class.getClassLoader(),
                new Class<?>[] {type},
                (target, method, args) -> {
                    if (method.getDeclaringClass() == Object.class) {
                        return switch (method.getName()) {
                            case "hashCode" -> System.identityHashCode(target);
                            case "equals" -> target == args[0];
                            default -> type.getSimpleName();
                        };
                    }
                    Object result = handler.answer(method.getName(), args == null ? new Object[0] : args);
                    if (result == null && method.getReturnType() == boolean.class) {
                        return false;
                    }
                    if (result == null && method.getReturnType() == int.class) {
                        return 0;
                    }
                    if (result == null && method.getReturnType() == long.class) {
                        return 0L;
                    }
                    return result;
                }));
    }

    /** A message as the relay hands one over: its event id is the message-id. */
    static OutboxMessage message(String id) {
        java.util.Map<String, Object> headers = new java.util.LinkedHashMap<>();
        headers.put("cloudEvents_specversion", "1.0");
        headers.put("cloudEvents_id", id);
        return new OutboxMessage(id, "KK.EVENT.ADMIN.e-skylab.SUCCESS.USER.UPDATE", 1_789_833_600_000L, headers,
                "{\"id\":\"" + id + "\"}");
    }
}
