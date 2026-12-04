package com.github.aznamier.keycloak.event.provider;

import org.jboss.logging.Logger;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.models.utils.KeycloakModelUtils;

import java.util.UUID;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.LongSupplier;

/**
 * Writes a catalog event to the outbox in the Keycloak transaction that made it: one INSERT on the
 * transaction's JDBC connection, committed or rolled back with the change the event reports (the
 * transactional outbox). Only catalog events get here (REGISTER, profile and e-mail changes, account
 * deletion, Admin API user, group and membership writes): a sign-in never writes to the outbox.
 *
 * <p>A write that fails rolls the transaction back: the change does not happen without its event.
 * PostgreSQL has already aborted the transaction when the INSERT failed, and the request fails at its
 * commit; the rollback-only mark covers a failure before the INSERT ran. Keycloak's own event store
 * is written in the same transaction and fails a request the same way; when the database is down,
 * Keycloak does not work at all.
 */
final class OutboxWriter implements RabbitMqEventListenerProvider.Outbox {

    private static final Logger LOG = Logger.getLogger(OutboxWriter.class);

    private final AtomicLong failures = new AtomicLong();
    private final LongSupplier clock;
    private volatile OutboxSql sql;

    OutboxWriter() {
        this(System::currentTimeMillis);
    }

    OutboxWriter(LongSupplier clock) {
        this.clock = clock;
    }

    /** Writes that failed since start: each one rolled its transaction back. */
    long failures() {
        return failures.get();
    }

    @Override
    public void write(KeycloakSession session, OutboxMessage message) {
        try {
            if (session.getTransactionManager().isActive()) {
                insert(session, message);
            } else {
                // Not expected (EventBuilder and AdminEventBuilder call listeners in a transaction):
                // the row gets a short transaction of its own.
                KeycloakModelUtils.runJobInTransaction(session.getKeycloakSessionFactory(), own -> insert(own, message));
            }
        } catch (RuntimeException failure) {
            failures.incrementAndGet();
            if (session.getTransactionManager().isActive()) {
                session.getTransactionManager().setRollbackOnly();
            }
            LOG.errorf("keycloak-to-rabbitmq could not write event %s to the outbox (%s); its transaction is rolled back",
                    message.routingKey(), RabbitMqPublisher.causes(failure));
            LOG.debug("keycloak-to-rabbitmq outbox write failure", failure);
        }
    }

    private void insert(KeycloakSession session, OutboxMessage message) {
        OutboxSql statements = sql(session.getKeycloakSessionFactory());
        KeycloakDatabase.onConnection(session, connection -> {
            statements.insert(connection, UUID.randomUUID().toString(), message, clock.getAsLong());
            return null;
        });
    }

    private OutboxSql sql(KeycloakSessionFactory factory) {
        OutboxSql current = sql;
        if (current == null) {
            current = new OutboxSql(KeycloakDatabase.schema(factory));
            sql = current;
        }
        return current;
    }
}
