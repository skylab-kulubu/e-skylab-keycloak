package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.ConnectionFactory;
import org.jboss.logging.Logger;

import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLParameters;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.TrustManagerFactory;
import java.io.IOException;
import java.io.InputStream;
import java.net.Socket;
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
 * (KK_TO_RMQ_KEY_STORE, PKCS12) is optional; the broker does not ask for one. The protocols are
 * TLS 1.3 and 1.2 and no other, whatever the JVM would allow (NIST SP 800-52r2, the broker's
 * {@code ssl_options.versions}).
 *
 * <p>Settings that cannot be read (a CA file that is missing, unreadable or holds no certificate, a
 * trust or key store that does not open) stop Keycloak at start-up: they are the same at every
 * start, so a release that brings them fails at once and is rolled back, instead of running with
 * every event dropped. {@link #configure} writes an ERROR line (no secret in it) and throws.
 */
final class RabbitMqTls {

    /** The only protocols offered to the broker, the newest first. */
    static final String[] PROTOCOLS = {"TLSv1.3", "TLSv1.2"};

    private static final Logger LOG = Logger.getLogger(RabbitMqTls.class);

    /** The TLS settings cannot be used: Keycloak does not start with them. */
    static final class InvalidTlsSettings extends IllegalStateException {
        InvalidTlsSettings(String reason, Throwable cause) {
            super("keycloak-to-rabbitmq: the RabbitMQ TLS settings are invalid (" + reason + ")", cause);
        }
    }

    private RabbitMqTls() {
    }

    /**
     * Turns on TLS 1.3/1.2 and server name verification on the factory; with settings that cannot
     * be read, an ERROR line and {@link InvalidTlsSettings}, which stops Keycloak's start-up.
     */
    static void configure(ConnectionFactory factory, RabbitMqConfig config) {
        SSLContext context;
        try {
            context = context(config);
        } catch (Exception failure) {
            String reason = RabbitMqPublisher.causes(failure);
            LOG.errorf("keycloak-to-rabbitmq: the TLS settings are invalid (%s); Keycloak does not start until "
                    + "they are fixed", reason);
            throw new InvalidTlsSettings(reason, failure);
        }
        factory.useSslProtocol(context);
        // amqp-client 5.36's useSslProtocol(SSLContext) already does this; said here so a change of
        // the client's default cannot turn it off.
        factory.enableHostnameVerification();
        // After it: the hostname check is a socket configurator too, and this one keeps it.
        factory.setSocketConfigurator(factory.getSocketConfigurator().andThen(RabbitMqTls::pinProtocols));
    }

    /** Offers PROTOCOLS alone on a TLS socket; the server name check set before stays. */
    static void pinProtocols(Socket socket) {
        if (socket instanceof SSLSocket tls) {
            SSLParameters parameters = tls.getSSLParameters();
            parameters.setProtocols(PROTOCOLS.clone());
            tls.setSSLParameters(parameters);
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

        SSLContext context = SSLContext.getInstance("TLS");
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
