package com.github.aznamier.keycloak.event.provider;

import org.hibernate.Session;
import org.keycloak.connections.jpa.JpaConnectionProvider;
import org.keycloak.connections.jpa.JpaConnectionProviderFactory;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.models.utils.KeycloakModelUtils;
import org.keycloak.provider.ProviderFactory;

/**
 * Keycloak's database for the outbox: the JDBC connection of a Keycloak transaction, the one its
 * EntityManager uses (the SPI does the same, PersistentLoginCodeFailures). SQL run on it is part of
 * that transaction: committed with it, rolled back with it.
 */
final class KeycloakDatabase implements JdbcOutboxStore.Database {

    private final KeycloakSessionFactory factory;

    KeycloakDatabase(KeycloakSessionFactory factory) {
        this.factory = factory;
    }

    /** A new Keycloak session and transaction for the relay's thread. */
    @Override
    public <T> T inTransaction(JdbcOutboxStore.Work<T> work) {
        return KeycloakModelUtils.runJobInTransactionWithResult(factory, session -> onConnection(session, work));
    }

    /** work on the JDBC connection of the session's transaction. */
    static <T> T onConnection(KeycloakSession session, JdbcOutboxStore.Work<T> work) {
        JpaConnectionProvider jpa = session.getProvider(JpaConnectionProvider.class);
        if (jpa == null) {
            throw new IllegalStateException("keycloak-to-rabbitmq: Keycloak has no JPA connection for the outbox");
        }
        return jpa.getEntityManager().unwrap(Session.class).doReturningWork(work::run);
    }

    /** Keycloak's database schema (KC_DB_SCHEMA), or null when it uses the connection's default. */
    static String schema(KeycloakSessionFactory factory) {
        ProviderFactory<JpaConnectionProvider> jpa = factory.getProviderFactory(JpaConnectionProvider.class);
        return jpa instanceof JpaConnectionProviderFactory connections ? connections.getSchema() : null;
    }
}
