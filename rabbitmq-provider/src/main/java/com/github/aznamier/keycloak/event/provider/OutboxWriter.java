package com.github.aznamier.keycloak.event.provider;

import org.jboss.logging.Logger;
import org.keycloak.models.AbstractKeycloakTransaction;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.models.KeycloakTransactionManager;
import org.keycloak.models.ModelIllegalStateException;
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
 * <p>A write that fails rolls the transaction back and fails the request: the change does not happen
 * without its event, and the client is not told it did. Keycloak's event builders catch what a listener
 * throws (EventBuilder.sendNow, AdminEventBuilder.send: {@code catch (Throwable)}, logged only), and a
 * transaction marked rollback-only is rolled back silently when the request's session closes
 * (DefaultKeycloakSession.closeTransactionManager calls rollback(), which never throws), so the client
 * would get its 2xx for a change that was rolled back. Instead the writer enlists a prepare transaction
 * that fails ({@link FailedWrite}): DefaultKeycloakTransactionManager.commit commits the prepare
 * transactions first and, when one throws, rolls every main transaction back (the JTA one included)
 * and rethrows. The request then ends in a server error: KeycloakErrorHandler answers 500 for a
 * {@link ModelIllegalStateException}, and the Admin API's user update, which commits in the resource,
 * answers it with 500 too. If something else marks the transaction rollback-only meanwhile, the change
 * is rolled back all the same. PostgreSQL has also aborted the transaction when the INSERT failed. The
 * failure also shows in the ERROR line and in keycloak_to_rabbitmq_outbox_write_failures_total. When
 * the database is down, Keycloak does not work at all.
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

    /** Writes that failed since start: each one rolled its transaction back and failed its request. */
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
        } catch (RuntimeException | Error failure) {
            // An Error too (a LinkageError of the JDBC driver): the change must not commit without its
            // event. The event builder catches whatever is thrown on from here.
            failures.incrementAndGet();
            boolean failsCommit = failCommit(session);
            LOG.errorf("keycloak-to-rabbitmq could not write event %s to the outbox (%s); %s",
                    message.routingKey(), RabbitMqPublisher.causes(failure),
                    failsCommit ? "its transaction is rolled back and the request fails" : "the event is lost");
            LOG.debug("keycloak-to-rabbitmq outbox write failure", failure);
            if (failure instanceof VirtualMachineError fatal) {
                throw fatal;
            }
        }
    }

    /**
     * Makes the commit of the session's transaction fail, once per session: true if it did. A session
     * without an open transaction wrote in a transaction of its own, which has rolled back already.
     */
    private static boolean failCommit(KeycloakSession session) {
        KeycloakTransactionManager transactions = session.getTransactionManager();
        if (!transactions.isActive()) {
            return false;
        }
        if (session.getAttribute(FailedWrite.ATTRIBUTE) == null) {
            try {
                transactions.enlistPrepare(new FailedWrite());
            } catch (RuntimeException notEnlisted) {
                // Not expected while the transaction is active. The change is rolled back all the same,
                // silently: the ERROR line and the counter are what show it.
                transactions.setRollbackOnly();
                LOG.debug("keycloak-to-rabbitmq could not enlist the failing prepare transaction", notEnlisted);
                return true;
            }
            session.setAttribute(FailedWrite.ATTRIBUTE, Boolean.TRUE);
        }
        return true;
    }

    /**
     * A prepare transaction whose commit fails: Keycloak rolls the session's transactions back and the
     * request ends in a server error. Its message reaches the client (a 500's error description), so it
     * holds no event, routing key or cause: those are in the ERROR line.
     */
    static final class FailedWrite extends AbstractKeycloakTransaction {
        static final String ATTRIBUTE = "keycloak-to-rabbitmq.outbox-write-failed";
        static final String MESSAGE = "An event could not be written to the event outbox; the change was rolled back";

        @Override
        protected void commitImpl() {
            throw new ModelIllegalStateException(MESSAGE);
        }

        @Override
        protected void rollbackImpl() {
            // Nothing was done.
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
