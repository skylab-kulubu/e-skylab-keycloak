package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.ConnectionFactory;
import org.jboss.logging.Logger;

import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;
import javax.net.ssl.TrustManagerFactory;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.security.cert.Certificate;
import java.security.cert.CertificateFactory;
import java.util.Collection;

/**
 * TLS to the broker (3.5.0; ADR-0071 TLS addendum). The server's chain is checked against the CA
 * of KK_TO_RMQ_CA_CERT_FILE (PEM, one or more certificates), else the JKS trust store of
 * KK_TO_RMQ_TRUST_STORE, else the JVM's default trust store; the server's name is always checked:
 * it is KK_TO_RMQ_URL, which the certificate's subject alternative names must hold (RabbitMQ's TLS
 * guide: hostname verification is a separate switch of the Java client). A client certificate
 * (KK_TO_RMQ_KEY_STORE, PKCS12) is optional; the broker does not ask for one.
 *
 * <p>Settings that cannot be read never stop Keycloak: sign-in does not depend on the event
 * listener. {@link #configure} then writes an ERROR line (no secret in it) and returns a connector
 * that fails every attempt, so each event is dropped and counted as {@code no_connection} by the
 * publisher's usual path.
 */
final class RabbitMqTls {

    /** Also offers TLS 1.2: the Java client negotiates 1.3 or 1.2, the broker accepts both. */
    static final String PROTOCOL = "TLSv1.3";

    private static final Logger LOG = Logger.getLogger(RabbitMqTls.class);

    /** Every connection attempt fails with this while the TLS settings are invalid. */
    static final class InvalidTlsSettings extends IOException {
        InvalidTlsSettings(String reason) {
            super("RabbitMQ TLS settings are invalid: " + reason);
        }
    }

    private RabbitMqTls() {
    }

    /**
     * Turns on TLS and server name verification on the factory and returns the connector; with
     * settings that cannot be read, an ERROR line and a connector that always fails instead.
     */
    static RabbitMqPublisher.Connector configure(ConnectionFactory factory, RabbitMqConfig config,
                                                 RabbitMqPublisher.Connector connector) {
        try {
            factory.useSslProtocol(context(config));
            // amqp-client 5.36's useSslProtocol(SSLContext) already does this; said here so a
            // change of the client's default cannot turn it off.
            factory.enableHostnameVerification();
            return connector;
        } catch (Exception failure) {
            String reason = failure.getClass().getSimpleName()
                    + (failure.getMessage() == null ? "" : ": " + failure.getMessage());
            LOG.errorf("keycloak-to-rabbitmq: the TLS settings are invalid (%s); Keycloak keeps running, every "
                    + "event is dropped (no_connection) until the settings are fixed and Keycloak restarts", reason);
            InvalidTlsSettings invalid = new InvalidTlsSettings(reason);
            return () -> {
                throw invalid;
            };
        }
    }

    /** Where the server's chain is checked, for the start-up line. */
    static String trustSource(RabbitMqConfig config) {
        if (!config.caCertFile().isBlank()) {
            return "CA file " + config.caCertFile();
        }
        if (!config.trustStore().isBlank()) {
            return "trust store " + config.trustStore();
        }
        return "the JVM's default trust store";
    }

    static SSLContext context(RabbitMqConfig config) throws GeneralSecurityException, IOException {
        KeyStore trustStore = null;
        if (!config.caCertFile().isBlank()) {
            if (!config.trustStore().isBlank()) {
                LOG.infof("keycloak-to-rabbitmq: ca_cert_file is set, trust_store %s is not used", config.trustStore());
            }
            trustStore = pemTrustStore(Path.of(config.caCertFile()));
        } else if (!config.trustStore().isBlank()) {
            trustStore = KeyStore.getInstance("JKS");
            try (InputStream input = Files.newInputStream(Path.of(config.trustStore()))) {
                trustStore.load(input, config.trustStorePassword().toCharArray());
            }
        }
        TrustManagerFactory trustManagers = null;
        if (trustStore != null) {
            trustManagers = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
            trustManagers.init(trustStore);
        }

        KeyManagerFactory keyManagers = null;
        if (!config.keyStore().isBlank()) {
            KeyStore keyStore = KeyStore.getInstance("PKCS12");
            char[] password = config.keyStorePassword().toCharArray();
            try (InputStream input = Files.newInputStream(Path.of(config.keyStore()))) {
                keyStore.load(input, password);
            }
            keyManagers = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
            keyManagers.init(keyStore, password);
        }

        SSLContext context = SSLContext.getInstance(PROTOCOL);
        context.init(
                keyManagers == null ? null : keyManagers.getKeyManagers(),
                trustManagers == null ? null : trustManagers.getTrustManagers(),
                null);
        return context;
    }

    /** Every certificate of a PEM file as a trusted root of an in-memory trust store (no password). */
    static KeyStore pemTrustStore(Path file) throws GeneralSecurityException, IOException {
        Collection<? extends Certificate> certificates;
        try (InputStream input = Files.newInputStream(file)) {
            certificates = CertificateFactory.getInstance("X.509").generateCertificates(input);
        }
        if (certificates.isEmpty()) {
            throw new GeneralSecurityException("CA file " + file + " holds no certificate");
        }
        KeyStore trustStore = KeyStore.getInstance(KeyStore.getDefaultType());
        trustStore.load(null, null);
        int index = 0;
        for (Certificate certificate : certificates) {
            trustStore.setCertificateEntry("ca-" + index++, certificate);
        }
        return trustStore;
    }
}
