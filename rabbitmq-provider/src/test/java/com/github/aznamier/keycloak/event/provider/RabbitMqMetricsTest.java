package com.github.aznamier.keycloak.event.provider;

import com.github.aznamier.keycloak.event.provider.FakeBroker.Answer;
import io.micrometer.prometheusmetrics.PrometheusConfig;
import io.micrometer.prometheusmetrics.PrometheusMeterRegistry;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;

import java.util.List;
import java.util.concurrent.atomic.AtomicLong;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

class RabbitMqMetricsTest {

    private final PrometheusMeterRegistry registry = new PrometheusMeterRegistry(PrometheusConfig.DEFAULT);
    private final FakeBroker broker = new FakeBroker();
    private final AtomicLong now = new AtomicLong(1_789_833_600_000L);
    private final RabbitMqPublisher publisher = new RabbitMqPublisher("keycloak.events", broker.connector(), now::get, 200);
    private final OutboxRelay relay = new OutboxRelay(publisher, now::get, 60_000);
    private final OutboxWriter writer = new OutboxWriter();
    private final MemoryOutbox outbox = new MemoryOutbox();

    @AfterEach
    void stop() {
        relay.close();
        publisher.close();
    }

    @Test
    void everySeriesIsOnTheMetricsFromTheStart() {
        RabbitMqMetrics.bind(publisher, relay, writer, registry);

        String text = registry.scrape();

        assertTrue(text.contains("skylab_outbox_given_up_total{outbox=\"sky_event_outbox\",reason=\"expired\"} 0.0"), text);
        assertTrue(text.contains("skylab_outbox_read_errors_total 0.0"), text);
        assertTrue(text.contains("skylab_outbox_last_read_timestamp_seconds 0.0"), text);
        // Before the first read the backlog is unknown, not 0.
        assertTrue(text.contains("skylab_outbox_pending{outbox=\"sky_event_outbox\"} NaN"), text);
        assertTrue(text.contains("skylab_outbox_oldest_pending_seconds{outbox=\"sky_event_outbox\"} NaN"), text);
        for (String reason : List.of("nack", "returned", "timeout", "closed", "blocked")) {
            assertTrue(text.contains("keycloak_to_rabbitmq_publish_failures_total{reason=\"" + reason + "\"} 0.0"),
                    reason + " is not on the metrics at 0:\n" + text);
        }
        assertTrue(text.contains("keycloak_to_rabbitmq_events_dropped_total{reason=\"expired\"} 0.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_events_published_total 0.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_outbox_write_failures_total 0.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_blocked 0.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_connected 0.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_connect_failures_total 0.0"), text);
        // The in-memory queue of 3.5.0 is gone.
        assertFalse(text.contains("keycloak_to_rabbitmq_queued_events"), text);
    }

    @Test
    void theBacklogPublishesFailuresAndGivingUpAreCounted() throws Exception {
        RabbitMqMetrics.bind(publisher, relay, writer, registry);
        outbox.add(FakeBroker.message("old"), now.get() - OutboxRelay.RETENTION_MILLIS - 1);
        outbox.add(FakeBroker.message("a"), now.get() - 120_000);
        outbox.add(FakeBroker.message("b"), now.get());
        publisher.ready(true);
        broker.answers.addAll(List.of(Answer.ACK, Answer.NACK));

        relay.readBacklog(outbox, now.get());
        String before = registry.scrape();
        relay.pass(outbox);

        assertTrue(before.contains("skylab_outbox_pending{outbox=\"sky_event_outbox\"} 2.0"), before);
        assertTrue(before.contains("skylab_outbox_oldest_pending_seconds{outbox=\"sky_event_outbox\"} 120.0"), before);
        assertTrue(before.contains("skylab_outbox_last_read_timestamp_seconds " + (now.get() / 1000) + ".0")
                || before.contains("skylab_outbox_last_read_timestamp_seconds 1.7898336E9"), before);
        String text = registry.scrape();
        assertTrue(text.contains("skylab_outbox_given_up_total{outbox=\"sky_event_outbox\",reason=\"expired\"} 1.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_events_dropped_total{reason=\"expired\"} 1.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_events_published_total 1.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_publish_failures_total{reason=\"nack\"} 1.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_connected 1.0"), text);
    }

    /** The start-up attempt shows on the metrics before any event (a broker it cannot reach). */
    @Test
    void aFailedStartUpConnectionIsOnTheMetrics() {
        RabbitMqMetrics.bind(publisher, relay, writer, registry);
        broker.refuse = true;

        publisher.ready(true);

        String text = registry.scrape();
        assertTrue(text.contains("keycloak_to_rabbitmq_connect_failures_total 1.0"), text);
        assertTrue(text.contains("keycloak_to_rabbitmq_connected 0.0"), text);
    }

    @Test
    void theMetricsCarryNoRoutingKeyRealmOrPerson() throws Exception {
        RabbitMqMetrics.bind(publisher, relay, writer, registry);
        outbox.add(FakeBroker.message("a"), now.get());
        publisher.ready(true);
        relay.pass(outbox);

        String text = registry.scrape();
        assertFalse(text.contains("KK.EVENT"), text);
        assertFalse(text.contains("e-skylab"), text);
        assertFalse(text.contains("users/"), text);
    }

    @Test
    void closingTakesTheMetersOff() {
        RabbitMqMetrics metrics = RabbitMqMetrics.bind(publisher, relay, writer, registry);

        metrics.close();

        assertFalse(registry.scrape().contains("keycloak_to_rabbitmq_"), registry.scrape());
        assertFalse(registry.scrape().contains("skylab_outbox_"), registry.scrape());
    }
}
