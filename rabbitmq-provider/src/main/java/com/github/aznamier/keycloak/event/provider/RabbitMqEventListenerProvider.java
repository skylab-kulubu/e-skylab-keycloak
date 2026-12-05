package com.github.aznamier.keycloak.event.provider;

import org.keycloak.events.Event;
import org.keycloak.events.EventListenerProvider;
import org.keycloak.events.admin.AdminEvent;
import org.keycloak.models.AbstractKeycloakTransaction;
import org.keycloak.models.KeycloakSession;

import java.util.Map;

/**
 * Writes the catalog events of one Keycloak session, without personal data
 * ({@link RabbitMqConfig#publishes}, {@link EventMessages}), as CloudEvents in binary mode
 * ({@link CloudEvents}) to the outbox, in the session's transaction ({@link Outbox}); once that
 * transaction has committed it wakes the relay, which publishes them ({@link OutboxRelay}). Nothing
 * here touches the network: the request that made the event never waits for the broker. Keycloak's
 * event builders create their listeners with {@code factory.create(session)} and never close them, so
 * the provider holds nothing but the session.
 */
final class RabbitMqEventListenerProvider implements EventListenerProvider {

    /** Where a catalog event goes: the outbox table, in the session's transaction. */
    @FunctionalInterface
    interface Outbox {
        void write(KeycloakSession session, OutboxMessage message);
    }

    private final RabbitMqConfig config;
    private final Outbox outbox;
    private final Runnable wake;
    private final KeycloakSession session;
    private final AfterCommit afterCommit = new AfterCommit();
    private boolean enlisted;

    RabbitMqEventListenerProvider(Outbox outbox, Runnable wake, KeycloakSession session, RabbitMqConfig config) {
        this.outbox = outbox;
        this.wake = wake;
        this.session = session;
        this.config = config;
    }

    /** Only a catalog event is written; every other one is dropped here, unread. */
    @Override
    public void onEvent(Event event) {
        if (config.publishes(event)) {
            String id = EventMessages.id(event.getId());
            write(RabbitMqConfig.routingKey(event, session), id, event.getTime(),
                    CloudEvents.user(event, id, RabbitMqConfig.realmName(event, session)), EventMessages.user(event, id));
        }
    }

    /** The representation is never written, whatever includeRepresentation says. */
    @Override
    public void onEvent(AdminEvent event, boolean includeRepresentation) {
        if (config.publishes(event)) {
            String id = EventMessages.id(event.getId());
            write(RabbitMqConfig.routingKey(event, session), id, event.getTime(),
                    CloudEvents.admin(event, id, RabbitMqConfig.realmName(event, session)), EventMessages.admin(event, id));
        }
    }

    private void write(String routingKey, String id, long time, Map<String, Object> headers, Object body) {
        if (!enlisted && session.getTransactionManager().isActive()) {
            // Once per listener: after the commit the relay is woken. Rolled back, the rows are gone
            // with the transaction and nothing is woken.
            session.getTransactionManager().enlistAfterCompletion(afterCommit);
            enlisted = true;
        }
        outbox.write(session, new OutboxMessage(id, routingKey, time, headers, RabbitMqConfig.json(body)));
        afterCommit.written = true;
        if (!session.getTransactionManager().isActive()) {
            // Written in a transaction of its own (OutboxWriter), already committed.
            wake.run();
        }
    }

    /** Wakes the relay when the session's transaction committed with rows of this listener. */
    private final class AfterCommit extends AbstractKeycloakTransaction {
        private boolean written;

        @Override
        protected void commitImpl() {
            if (written) {
                wake.run();
            }
        }

        @Override
        protected void rollbackImpl() {
            written = false;
        }
    }

    @Override
    public void close() {
        // Nothing is held.
    }
}
