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
 * The outbox's and the relay's numbers on Keycloak's metrics (management interface, {@code /metrics},
 * port 9000; {@code KC_METRICS_ENABLED=true}), for the watchdog.
 *
 * <p>The outbox, in the families every SKY LAB outbox shows (core's docs/outbox-metrics.md),
 * {@code outbox="sky_event_outbox"}:
 * <ul>
 *   <li>{@code skylab_outbox_pending{outbox}}: rows waiting at the last read (every 30 s); NaN before
 *   the first good read;</li>
 *   <li>{@code skylab_outbox_oldest_pending_seconds{outbox}}: how long the oldest waiting row has
 *   waited; 0 when none waits;</li>
 *   <li>{@code skylab_outbox_given_up_total{outbox,reason="expired"}}: rows deleted unconfirmed after
 *   the 7-day retention;</li>
 *   <li>{@code skylab_outbox_read_errors_total}, {@code skylab_outbox_last_read_timestamp_seconds}: the
 *   reads of the two gauges.</li>
 * </ul>
 * The provider's own:
 * <ul>
 *   <li>{@code keycloak_to_rabbitmq_events_published_total}: events the broker confirmed;</li>
 *   <li>{@code keycloak_to_rabbitmq_publish_failures_total{reason}}: failed publishes, each attempt
 *   ({@link RabbitMqPublisher.Outcome}: nack, returned, timeout, closed, blocked); the row stays;</li>
 *   <li>{@code keycloak_to_rabbitmq_outbox_write_failures_total}: events that could not be written to
 *   the outbox; each rolled its transaction back;</li>
 *   <li>{@code keycloak_to_rabbitmq_events_dropped_total{reason="expired"}}: the given-up count again,
 *   for the watchdog rule that reads this family;</li>
 *   <li>{@code keycloak_to_rabbitmq_blocked}, {@code keycloak_to_rabbitmq_connected},
 *   {@code keycloak_to_rabbitmq_connect_failures_total}: the broker connection.</li>
 * </ul>
 * Tags are fixed words: never an event, a routing key, a realm or a person. Keycloak's Micrometer
 * registry is the global one ({@link Metrics#globalRegistry}). Counters are per Keycloak node and start
 * again at 0 when it restarts (Prometheus counters); every series is there from the start, at 0.
 */
final class RabbitMqMetrics implements AutoCloseable {

    static final String PUBLISHED = "keycloak.to.rabbitmq.events.published";
    static final String PUBLISH_FAILURES = "keycloak.to.rabbitmq.publish.failures";
    static final String WRITE_FAILURES = "keycloak.to.rabbitmq.outbox.write.failures";
    static final String DROPPED = "keycloak.to.rabbitmq.events.dropped";
    static final String BLOCKED = "keycloak.to.rabbitmq.blocked";
    static final String CONNECTED = "keycloak.to.rabbitmq.connected";
    static final String CONNECT_FAILURES = "keycloak.to.rabbitmq.connect.failures";
    static final String OUTBOX_PENDING = "skylab.outbox.pending";
    static final String OUTBOX_OLDEST = "skylab.outbox.oldest.pending.seconds";
    static final String OUTBOX_GIVEN_UP = "skylab.outbox.given.up";
    static final String OUTBOX_READ_ERRORS = "skylab.outbox.read.errors";
    static final String OUTBOX_LAST_READ = "skylab.outbox.last.read.timestamp.seconds";
    static final String EXPIRED = "expired";

    private static final Logger LOG = Logger.getLogger(RabbitMqMetrics.class);

    private final MeterRegistry registry;
    private final List<Meter> meters;

    private RabbitMqMetrics(MeterRegistry registry, List<Meter> meters) {
        this.registry = registry;
        this.meters = meters;
    }

    /** The meters on Keycloak's registry; null (and a WARN) if it cannot have them. */
    static RabbitMqMetrics bindGlobal(RabbitMqPublisher publisher, OutboxRelay relay, OutboxWriter writer) {
        try {
            return bind(publisher, relay, writer, Metrics.globalRegistry);
        } catch (RuntimeException | LinkageError failure) {
            // Metrics never stop the events: without them the WARN lines still tell.
            LOG.warnf("keycloak-to-rabbitmq: its metrics could not be registered (%s); the outbox and the relay "
                    + "report in their log lines only", failure.getClass().getSimpleName());
            return null;
        }
    }

    static RabbitMqMetrics bind(RabbitMqPublisher publisher, OutboxRelay relay, OutboxWriter writer, MeterRegistry registry) {
        List<Meter> meters = new ArrayList<>();
        meters.add(Gauge.builder(OUTBOX_PENDING, relay, OutboxRelay::pending)
                .description("Rows waiting in Keycloak's event outbox at the last read")
                .tag("outbox", OutboxSql.LABEL)
                .register(registry));
        meters.add(Gauge.builder(OUTBOX_OLDEST, relay, OutboxRelay::oldestPendingSeconds)
                .description("How long the oldest row of Keycloak's event outbox has waited; 0 when none waits")
                .tag("outbox", OutboxSql.LABEL)
                .register(registry));
        meters.add(FunctionCounter.builder(OUTBOX_GIVEN_UP, relay, OutboxRelay::expired)
                .description("Rows of Keycloak's event outbox deleted unconfirmed after the retention")
                .tag("outbox", OutboxSql.LABEL)
                .tag("reason", EXPIRED)
                .register(registry));
        meters.add(FunctionCounter.builder(OUTBOX_READ_ERRORS, relay, OutboxRelay::readErrors)
                .description("Failed reads of Keycloak's event outbox gauges")
                .register(registry));
        meters.add(Gauge.builder(OUTBOX_LAST_READ, relay, OutboxRelay::lastReadSeconds)
                .description("Unix time of the last good read of Keycloak's event outbox gauges; 0 before the first")
                .register(registry));
        meters.add(FunctionCounter.builder(PUBLISHED, publisher, RabbitMqPublisher::published)
                .description("Keycloak events the broker confirmed since Keycloak started")
                .register(registry));
        for (RabbitMqPublisher.Outcome reason : RabbitMqPublisher.FAILURES) {
            meters.add(FunctionCounter.builder(PUBLISH_FAILURES, publisher, p -> p.failures(reason))
                    .description("Failed publishes of Keycloak events since Keycloak started, by reason; the row stays in the outbox")
                    .tag("reason", reason.tag)
                    .register(registry));
        }
        meters.add(FunctionCounter.builder(WRITE_FAILURES, writer, OutboxWriter::failures)
                .description("Keycloak events that could not be written to the outbox; each rolled its transaction back")
                .register(registry));
        meters.add(FunctionCounter.builder(DROPPED, relay, OutboxRelay::expired)
                .description("Keycloak events that left the outbox unpublished (expired: the retention), as skylab_outbox_given_up_total")
                .tag("reason", EXPIRED)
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
