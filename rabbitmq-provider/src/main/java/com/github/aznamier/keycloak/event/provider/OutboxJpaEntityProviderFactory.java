package com.github.aznamier.keycloak.event.provider;

import org.keycloak.Config.Scope;
import org.keycloak.connections.jpa.entityprovider.JpaEntityProvider;
import org.keycloak.connections.jpa.entityprovider.JpaEntityProviderFactory;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;

import java.util.List;

/**
 * The outbox table's schema: Keycloak applies the changelog with its own migration at start-up and
 * records it in its own history table ({@code DATABASECHANGELOG_SKY_EVENT_}). There is no entity
 * class: the provider reads and writes the table with SQL on the JDBC connection of the Keycloak
 * transaction ({@link OutboxSql}), so it does not depend on how the Quarkus distribution discovers
 * entities of a provider JAR. Keycloak documents this SPI as unsupported (it may change without
 * notice); the integration run of every Keycloak upgrade starts it on a real database.
 */
public final class OutboxJpaEntityProviderFactory implements JpaEntityProviderFactory {

    static final String ID = "sky-event-outbox";
    static final String CHANGELOG = "META-INF/sky-event-outbox-changelog.xml";

    private static final JpaEntityProvider PROVIDER = new JpaEntityProvider() {
        @Override
        public List<Class<?>> getEntities() {
            return List.of();
        }

        @Override
        public String getChangelogLocation() {
            return CHANGELOG;
        }

        @Override
        public String getFactoryId() {
            return ID;
        }

        @Override
        public void close() {
            // Nothing is held.
        }
    };

    @Override
    public JpaEntityProvider create(KeycloakSession session) {
        return PROVIDER;
    }

    @Override
    public void init(Scope config) {
        // No settings.
    }

    @Override
    public void postInit(KeycloakSessionFactory factory) {
        // Nothing to do.
    }

    @Override
    public void close() {
        // Nothing is held.
    }

    @Override
    public String getId() {
        return ID;
    }
}
