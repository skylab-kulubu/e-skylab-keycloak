package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.ConnectionFactory;
import org.jboss.logging.Logger;
import org.keycloak.Config.Scope;
import org.keycloak.events.EventListenerProvider;
import org.keycloak.events.EventListenerProviderFactory;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;

public final class RabbitMqEventListenerProviderFactory implements EventListenerProviderFactory {

    public static final String PROVIDER_ID = "keycloak-to-rabbitmq";

    static final int CONNECTION_TIMEOUT_MILLIS = 2_000;
    static final int HANDSHAKE_TIMEOUT_MILLIS = 3_000;
    static final int CHANNEL_RPC_TIMEOUT_MILLIS = 3_000;
    static final int SHUTDOWN_TIMEOUT_MILLIS = 1_000;
    static final int HEARTBEAT_SECONDS = 30;

    private static final Logger LOG = Logger.getLogger(RabbitMqEventListenerProviderFactory.class);

    private RabbitMqConfig config;
    private RabbitMqPublisher publisher;
    private RabbitMqMetrics metrics;

    @Override
    public EventListenerProvider create(KeycloakSession session) {
        return new RabbitMqEventListenerProvider(publisher::offer, session, config);
    }

    /**
     * Short limits everywhere: only the publisher thread waits on them, but a stuck attempt delays
     * every event behind it. Automatic recovery is off: the publisher opens a new connection itself.
     * A setting that cannot be used (an unknown boolean, a port, TLS settings that cannot be read)
     * stops Keycloak here: it is the same at every start, and a release that brings it fails at once
     * and is rolled back. A broker that cannot be reached does not: the publisher tries it at start-up
     * in the background and says so (a WARN line, the metrics), and sign-in never waits for it.
     */
    @Override
    public void init(Scope scope) {
        config = RabbitMqConfig.from(scope);
        publisher = new RabbitMqPublisher(config.exchange(), connector(config));
        metrics = RabbitMqMetrics.bindGlobal(publisher);
        publisher.connectInBackground();
    }

    /** How the publisher opens its connection: the factory below, with TLS when use_tls is on. */
    static RabbitMqPublisher.Connector connector(RabbitMqConfig config) {
        ConnectionFactory connectionFactory = connectionFactory(config);
        RabbitMqPublisher.Connector connector = () -> connectionFactory.newConnection("keycloak-event-listener");
        if (!config.useTls()) {
            LOG.infof("keycloak-to-rabbitmq connects to %s:%d without TLS", config.host(), config.port());
            return connector;
        }
        RabbitMqTls.configure(connectionFactory, config);
        LOG.infof("keycloak-to-rabbitmq connects to %s:%d with TLS (%s), verifying the server name %s and its chain "
                + "against %s", config.host(), config.port(), String.join(", ", RabbitMqTls.PROTOCOLS), config.host(),
                RabbitMqTls.trustSource(config));
        return connector;
    }

    static ConnectionFactory connectionFactory(RabbitMqConfig config) {
        ConnectionFactory connectionFactory = new ConnectionFactory();
        connectionFactory.setUsername(config.username());
        connectionFactory.setPassword(config.password());
        connectionFactory.setVirtualHost(config.virtualHost());
        connectionFactory.setHost(config.host());
        connectionFactory.setPort(config.port());
        connectionFactory.setAutomaticRecoveryEnabled(false);
        connectionFactory.setTopologyRecoveryEnabled(false);
        connectionFactory.setConnectionTimeout(CONNECTION_TIMEOUT_MILLIS);
        connectionFactory.setHandshakeTimeout(HANDSHAKE_TIMEOUT_MILLIS);
        connectionFactory.setChannelRpcTimeout(CHANNEL_RPC_TIMEOUT_MILLIS);
        connectionFactory.setShutdownTimeout(SHUTDOWN_TIMEOUT_MILLIS);
        connectionFactory.setRequestedHeartbeat(HEARTBEAT_SECONDS);
        return connectionFactory;
    }

    @Override
    public void postInit(KeycloakSessionFactory factory) {
        // no-op
    }

    @Override
    public void close() {
        if (publisher != null) {
            publisher.close();
        }
        if (metrics != null) {
            metrics.close();
        }
    }

    @Override
    public String getId() {
        return PROVIDER_ID;
    }
}

