package com.github.aznamier.keycloak.event.provider;

import io.micrometer.core.instrument.FunctionCounter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.Meter;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Metrics;
import org.jboss.logging.Logger;

import java.util.ArrayList;
import java.util.List;

/**
 * The publisher's counts on Keycloak's metrics (management interface, {@code /metrics}, port 9000;
 * {@code KC_METRICS_ENABLED=true}), so a dropped event is a number the watchdog reads, not only a
 * WARN line (RabbitMQ audit 2026-12-04, S6):
 * <ul>
 *   <li>{@code keycloak_to_rabbitmq_events_dropped_total{reason}}: events dropped since Keycloak
 *   started, by reason ({@link RabbitMqPublisher.Drop}: queue_full, blocked, no_connection,
 *   publish_failed, stopping); every reason is there from the start, at 0;</li>
 *   <li>{@code keycloak_to_rabbitmq_events_published_total}: events handed to the broker;</li>
 *   <li>{@code keycloak_to_rabbitmq_queued_events}: events waiting in the bounded queue now;</li>
 *   <li>{@code keycloak_to_rabbitmq_blocked}: 1 while the broker blocks publishing;</li>
 *   <li>{@code keycloak_to_rabbitmq_connected}: 1 while the provider holds an open connection to the
 *   broker (it connects at start-up, before the first event);</li>
 *   <li>{@code keycloak_to_rabbitmq_connect_failures_total}: failed connection attempts since Keycloak
 *   started, the start-up one included (a broker that is down, a TLS certificate that fails).</li>
 * </ul>
 * Tags are fixed words: never an event, a routing key, a realm or a person. Keycloak's Micrometer
 * registry is the global one ({@link Metrics#globalRegistry}), as for its own user event metrics.
 * The counters are per Keycloak node and start again at 0 when it restarts (Prometheus counters).
 */
final class RabbitMqMetrics implements AutoCloseable {

    static final String DROPPED = "keycloak.to.rabbitmq.events.dropped";
    static final String PUBLISHED = "keycloak.to.rabbitmq.events.published";
    static final String QUEUED = "keycloak.to.rabbitmq.queued.events";
    static final String BLOCKED = "keycloak.to.rabbitmq.blocked";
    static final String CONNECTED = "keycloak.to.rabbitmq.connected";
    static final String CONNECT_FAILURES = "keycloak.to.rabbitmq.connect.failures";

    private static final Logger LOG = Logger.getLogger(RabbitMqMetrics.class);

    private final MeterRegistry registry;
    private final List<Meter> meters;

    private RabbitMqMetrics(MeterRegistry registry, List<Meter> meters) {
        this.registry = registry;
        this.meters = meters;
    }

    /** The publisher's meters on Keycloak's registry; null (and a WARN) if it cannot have them. */
    static RabbitMqMetrics bindGlobal(RabbitMqPublisher publisher) {
        try {
            return bind(publisher, Metrics.globalRegistry);
        } catch (RuntimeException | LinkageError failure) {
            // Metrics never stop the events: without them the WARN lines still count the drops.
            LOG.warnf("keycloak-to-rabbitmq: its metrics could not be registered (%s); dropped events are "
                    + "counted in the WARN lines only", failure.getClass().getSimpleName());
            return null;
        }
    }

    static RabbitMqMetrics bind(RabbitMqPublisher publisher, MeterRegistry registry) {
        List<Meter> meters = new ArrayList<>();
        for (RabbitMqPublisher.Drop reason : RabbitMqPublisher.Drop.values()) {
            meters.add(FunctionCounter.builder(DROPPED, publisher, p -> p.dropped(reason))
                    .description("Keycloak events the RabbitMQ provider dropped since Keycloak started, by reason; "
                            + "core's user sync closes the gap (ADR-0071 deviation 4)")
                    .tag("reason", reason.tag)
                    .register(registry));
        }
        meters.add(FunctionCounter.builder(PUBLISHED, publisher, RabbitMqPublisher::published)
                .description("Keycloak events the RabbitMQ provider handed to the broker since Keycloak started")
                .register(registry));
        meters.add(Gauge.builder(QUEUED, publisher, RabbitMqPublisher::queued)
                .description("Keycloak events waiting in the RabbitMQ provider's bounded queue (1000)")
                .register(registry));
        meters.add(Gauge.builder(BLOCKED, publisher, p -> p.blocked() ? 1 : 0)
                .description("1 while the broker blocks the RabbitMQ provider's publishing (a resource alarm)")
                .register(registry));
        meters.add(Gauge.builder(CONNECTED, publisher, p -> p.connected() ? 1 : 0)
                .description("1 while the RabbitMQ provider holds an open connection to the broker")
                .register(registry));
        meters.add(FunctionCounter.builder(CONNECT_FAILURES, publisher, RabbitMqPublisher::connectFailures)
                .description("Failed connection attempts of the RabbitMQ provider since Keycloak started")
                .register(registry));
        return new RabbitMqMetrics(registry, meters);
    }

    /** Takes the meters off the registry (Keycloak stops or the factory is made again). */
    @Override
    public void close() {
        for (Meter meter : meters) {
            registry.remove(meter);
        }
        meters.clear();
    }
}
