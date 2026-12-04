package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.AMQP;
import io.micrometer.prometheusmetrics.PrometheusConfig;
import io.micrometer.prometheusmetrics.PrometheusMeterRegistry;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;

import java.net.ConnectException;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

class RabbitMqMetricsTest {

    private final PrometheusMeterRegistry registry = new PrometheusMeterRegistry(PrometheusConfig.DEFAULT);
    private RabbitMqPublisher publisher;

    @AfterEach
    void stop() {
        if (publisher != null) {
            publisher.close();
        }
    }

    @Test
    void everyReasonIsOnTheMetricsFromTheStartAtZero() {
        publisher = unreachable(10);
        RabbitMqMetrics.bind(publisher, registry);

        String text = registry.scrape();

        for (String reason : List.of("queue_full", "blocked", "no_connection", "publish_failed", "stopping")) {
            assertTrue(text.contains("keycloak_to_rabbitmq_events_dropped_total{reason=\"" + reason + "\"} 0.0"),
                    reason + " is not on the metrics at 0:\n" + text);
        }
        assertTrue(text.contains("keycloak_to_rabbitmq_events_published_total 0.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_queued_events 0.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_blocked 0.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_connected 0.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_connect_failures_total 0.0"), text);
    }

    @Test
    void aDroppedEventIsCountedUnderItsReason() {
        publisher = unreachable(10);
        RabbitMqMetrics.bind(publisher, registry);

        publisher.offer(message());
        publisher.offer(message());
        await(() -> publisher.dropped() == 2);
        publisher.close();
        publisher.offer(message());

        String text = registry.scrape();
        assertTrue(text.contains("keycloak_to_rabbitmq_events_dropped_total{reason=\"no_connection\"} 2.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_events_dropped_total{reason=\"stopping\"} 1.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_events_dropped_total{reason=\"queue_full\"} 0.0"), text);
        assertEquals(2, publisher.dropped(RabbitMqPublisher.Drop.NO_CONNECTION));
        assertEquals(1, publisher.dropped(RabbitMqPublisher.Drop.STOPPING));
        assertEquals(3, publisher.dropped());
    }

    /** The start-up attempt shows on the metrics before any event (a broker it cannot reach). */
    @Test
    void aFailedStartUpConnectionIsOnTheMetrics() {
        publisher = unreachable(10);
        RabbitMqMetrics.bind(publisher, registry);

        publisher.connectInBackground();
        await(() -> publisher.connectFailures() == 1);

        String text = registry.scrape();
        assertTrue(text.contains("keycloak_to_rabbitmq_connect_failures_total 1.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_connected 0.0"), text);
        assertEquals(0, publisher.dropped());
    }

    @Test
    void theMetricsCarryNoRoutingKeyRealmOrPerson() {
        publisher = unreachable(10);
        RabbitMqMetrics.bind(publisher, registry);
        publisher.offer(message());
        await(() -> publisher.dropped() == 1);

        String text = registry.scrape();
        assertFalse(text.contains("KK.EVENT"), text);
        assertFalse(text.contains("e-skylab"), text);
        assertFalse(text.contains("person@example.invalid"), text);
    }

    @Test
    void closingTakesTheMetersOff() {
        publisher = unreachable(10);
        RabbitMqMetrics metrics = RabbitMqMetrics.bind(publisher, registry);

        metrics.close();

        assertFalse(registry.scrape().contains("keycloak_to_rabbitmq_"), registry.scrape());
    }

    /** A publisher whose broker never answers: every event is dropped as no_connection. */
    private static RabbitMqPublisher unreachable(int capacity) {
        return new RabbitMqPublisher("keycloak.events", () -> {
            throw new ConnectException("refused");
        }, capacity, System::currentTimeMillis);
    }

    private static RabbitMqPublisher.Message message() {
        AMQP.BasicProperties properties = new AMQP.BasicProperties.Builder().messageId("id-1").build();
        return new RabbitMqPublisher.Message("KK.EVENT.CLIENT.e-skylab.SUCCESS.app.REGISTER", properties,
                "{\"email\":\"person@example.invalid\"}".getBytes(StandardCharsets.UTF_8));
    }

    private static void await(BooleanSupplier condition) {
        long until = System.nanoTime() + TimeUnit.SECONDS.toNanos(5);
        while (!condition.getAsBoolean()) {
            if (System.nanoTime() > until) {
                throw new AssertionError("the condition did not hold in 5 s");
            }
            try {
                Thread.sleep(10);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                throw new AssertionError(interrupted);
            }
        }
    }
}
