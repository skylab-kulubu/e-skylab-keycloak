package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.ConnectionFactory;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.keycloak.Config;

import javax.net.ssl.KeyManagerFactory;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLHandshakeException;
import javax.net.ssl.SSLServerSocket;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.TrustManagerFactory;
import javax.net.ssl.X509TrustManager;
import java.io.IOException;
import java.io.InputStream;
import java.lang.reflect.Proxy;
import java.net.ConnectException;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyStore;
import java.security.cert.CertificateException;
import java.security.cert.CertificateExpiredException;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.junit.jupiter.api.Assertions.fail;

/**
 * The provider's TLS (3.5.0) against a TLS server in this JVM: no network, no Docker. The test
 * makes two CAs and a server certificate for the name localhost (its only subject alternative
 * name) with the JDK's keytool. The server only does the TLS handshake and then reads the AMQP
 * protocol header the client sends through it, so the AMQP handshake fails after TLS; the tests
 * tell the two apart.
 */
class RabbitMqTlsTest {

    private static final String STORE_PASSWORD = "test-store-password";
    private static final byte[] AMQP_HEADER = {'A', 'M', 'Q', 'P', 0, 0, 9, 1};

    @TempDir
    static Path dir;

    private static Path ca1;
    private static Path ca2;
    private static Path serverStore;
    private static Path expiredServerStore;

    @BeforeAll
    static void certificates() throws Exception {
        ca1 = certificateAuthority("ca1", "CN=keycloak-to-rabbit test CA 1");
        ca2 = certificateAuthority("ca2", "CN=keycloak-to-rabbit test CA 2");
        serverStore = serverCertificate("server");
        // Valid for two days, from five days ago: expired three days ago.
        expiredServerStore = serverCertificate("expired", "-startdate", "-5d");
    }

    /** A PKCS12 store with a key and a certificate for localhost (its only SAN) signed by CA 1. */
    private static Path serverCertificate(String name, String... gencert) throws Exception {
        Path store = dir.resolve(name + ".p12");
        keytool("-genkeypair", "-alias", "server", "-keyalg", "EC", "-groupname", "secp256r1",
                "-dname", "CN=localhost", "-validity", "2", "-keystore", store.toString(), "-storetype", "PKCS12",
                "-storepass", STORE_PASSWORD);
        Path request = dir.resolve(name + ".csr");
        Path certificate = dir.resolve(name + ".pem");
        keytool("-certreq", "-alias", "server", "-keystore", store.toString(), "-storepass", STORE_PASSWORD,
                "-file", request.toString());
        List<String> arguments = new ArrayList<>(List.of("-gencert", "-alias", "ca", "-keystore",
                dir.resolve("ca1.p12").toString(), "-storepass", STORE_PASSWORD, "-infile", request.toString(),
                "-outfile", certificate.toString(), "-rfc", "-validity", "2",
                "-ext", "san=dns:localhost", "-ext", "eku=serverAuth", "-ext", "ku:c=digitalSignature"));
        arguments.addAll(List.of(gencert));
        keytool(arguments.toArray(String[]::new));
        keytool("-importcert", "-alias", "ca", "-keystore", store.toString(), "-storepass", STORE_PASSWORD,
                "-file", ca1.toString(), "-noprompt");
        keytool("-importcert", "-alias", "server", "-keystore", store.toString(), "-storepass", STORE_PASSWORD,
                "-file", certificate.toString(), "-noprompt");
        return store;
    }

    @Test
    void aPemFileWithTwoCertificatesTrustsBoth() throws Exception {
        Path both = dir.resolve("both.pem");
        Files.writeString(both, Files.readString(ca1) + Files.readString(ca2));

        KeyStore trustStore = RabbitMqTls.pemTrustStore(both);

        assertEquals(2, trustStore.size());
        TrustManagerFactory trustManagers = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
        trustManagers.init(trustStore);
        X509TrustManager trustManager = (X509TrustManager) trustManagers.getTrustManagers()[0];
        List<String> roots = new ArrayList<>();
        for (var issuer : trustManager.getAcceptedIssuers()) {
            roots.add(issuer.getSubjectX500Principal().getName());
        }
        assertEquals(List.of("CN=keycloak-to-rabbit test CA 1", "CN=keycloak-to-rabbit test CA 2"),
                roots.stream().sorted().toList());
    }

    @Test
    void theRightNameAndCaPassTlsAndTheAmqpHeaderGoesThroughIt() throws Exception {
        try (TlsServer server = new TlsServer()) {
            Exception failure = assertThrows(Exception.class,
                    () -> RabbitMqEventListenerProviderFactory.connector(tls("localhost", server.port(), ca1)).open());

            assertTrue(server.handshake(), "the server's TLS handshake did not complete");
            assertArrayEquals(AMQP_HEADER, server.received(), "the AMQP protocol header did not arrive over TLS");
            // The connection fails only in AMQP: the test server closes after the header.
            assertNull(find(failure, ConnectException.class), () -> chain(failure));
            assertNull(find(failure, SSLHandshakeException.class), () -> "TLS failed: " + chain(failure));
            assertNull(find(failure, CertificateException.class), () -> "TLS failed: " + chain(failure));
        }
    }

    @Test
    void aNameOutsideTheCertificateFailsServerNameVerification() throws Exception {
        try (TlsServer server = new TlsServer()) {
            Exception failure = assertThrows(Exception.class,
                    () -> RabbitMqEventListenerProviderFactory.connector(tls("127.0.0.1", server.port(), ca1)).open());

            assertFalse(server.handshake(), "the server's TLS handshake completed for a name it does not hold");
            assertNull(find(failure, ConnectException.class), () -> chain(failure));
            assertNotNull(find(failure, SSLHandshakeException.class), () -> chain(failure));
            CertificateException certificate = find(failure, CertificateException.class);
            assertNotNull(certificate, () -> chain(failure));
            assertTrue(certificate.getMessage().contains("127.0.0.1"), () -> chain(failure));
            // The WARN line's reason says which name the certificate lacks.
            String causes = RabbitMqPublisher.causes(failure);
            assertTrue(causes.contains("SSLHandshakeException: ") && causes.contains("127.0.0.1"), causes);
        }
    }

    @Test
    void anExpiredServerCertificateFailsAndTheReasonSaysSo() throws Exception {
        try (TlsServer server = new TlsServer(expiredServerStore)) {
            Exception failure = assertThrows(Exception.class,
                    () -> RabbitMqEventListenerProviderFactory.connector(tls("localhost", server.port(), ca1)).open());

            assertFalse(server.handshake(), "the server's TLS handshake completed with an expired certificate");
            assertNotNull(find(failure, CertificateExpiredException.class), () -> chain(failure));
            String causes = RabbitMqPublisher.causes(failure);
            assertTrue(causes.contains("SSLHandshakeException: "), causes);
            assertTrue(causes.contains("CertificateExpiredException: NotAfter"), causes);
        }
    }

    /** TLS 1.3 and 1.2 and no other, the server name check kept with them. */
    @Test
    void theProtocolsAreTls13And12Only() throws Exception {
        RabbitMqConfig config = tls("localhost", 5671, ca1);
        ConnectionFactory factory = RabbitMqEventListenerProviderFactory.connectionFactory(config);
        RabbitMqTls.configure(factory, config);
        try (SSLSocket socket = (SSLSocket) factory.getSocketFactory().createSocket()) {
            factory.getSocketConfigurator().configure(socket);

            assertArrayEquals(new String[]{"TLSv1.3", "TLSv1.2"}, socket.getSSLParameters().getProtocols());
            assertEquals("HTTPS", socket.getSSLParameters().getEndpointIdentificationAlgorithm());
        }
        try (TlsServer server = new TlsServer(serverStore)) {
            assertThrows(Exception.class,
                    () -> RabbitMqEventListenerProviderFactory.connector(tls("localhost", server.port(), ca1)).open());
            assertEquals("TLSv1.3", server.protocol());
        }
        try (TlsServer server = new TlsServer(serverStore, "TLSv1.2")) {
            assertThrows(Exception.class,
                    () -> RabbitMqEventListenerProviderFactory.connector(tls("localhost", server.port(), ca1)).open());
            assertEquals("TLSv1.2", server.protocol());
        }
    }

    @Test
    void aServerOfAnotherCaFailsTheChain() throws Exception {
        try (TlsServer server = new TlsServer()) {
            Exception failure = assertThrows(Exception.class,
                    () -> RabbitMqEventListenerProviderFactory.connector(tls("localhost", server.port(), ca2)).open());

            assertFalse(server.handshake(), "the server's TLS handshake completed with a CA the client does not trust");
            assertNull(find(failure, ConnectException.class), () -> chain(failure));
            assertNotNull(find(failure, SSLHandshakeException.class), () -> chain(failure));
            assertTrue(chain(failure).contains("PKIX path building failed"), () -> chain(failure));
        }
    }

    /** The same at every start: Keycloak does not start with them, a release that brings them fails. */
    @Test
    void unreadableTlsSettingsStopStartUp() throws Exception {
        Path empty = Files.writeString(dir.resolve("empty.pem"), "");
        Path text = Files.writeString(dir.resolve("text.pem"), "not a certificate\n");
        Path broken = Files.writeString(dir.resolve("broken.pem"),
                "-----BEGIN CERTIFICATE-----\nbm90IGEgY2VydGlmaWNhdGU=\n-----END CERTIFICATE-----\n");
        Path missing = dir.resolve("missing.pem");
        for (Path file : List.of(empty, text, broken, missing, dir)) {
            RabbitMqConfig config = tls("localhost", 5671, file);

            RabbitMqTls.InvalidTlsSettings failure = assertThrows(RabbitMqTls.InvalidTlsSettings.class,
                    () -> RabbitMqEventListenerProviderFactory.connector(config), file.toString());
            assertTrue(failure.getMessage().startsWith("keycloak-to-rabbitmq: the RabbitMQ TLS settings are invalid ("),
                    failure.getMessage());
        }
    }

    @Test
    void keycloakDoesNotStartWithSettingsItCannotUse() throws Exception {
        Path empty = Files.writeString(dir.resolve("start-empty.pem"), "");
        assertThrows(RabbitMqTls.InvalidTlsSettings.class, () -> init(Map.of(
                "url", "localhost", "use_tls", "true", "ca_cert_file", empty.toString(), "exchange", "keycloak.events")));
        assertThrows(IllegalArgumentException.class, () -> init(Map.of(
                "url", "localhost", "use_tls", "yes", "exchange", "keycloak.events")));
        assertThrows(IllegalArgumentException.class, () -> init(Map.of(
                "url", "localhost", "use_tls", "true", "port", "5672", "ca_cert_file", ca1.toString())));
    }

    /** A broker it cannot reach does not stop Keycloak, nor make its start-up wait. */
    @Test
    void keycloakStartsWithABrokerItCannotReach() throws Exception {
        int closed;
        try (ServerSocket socket = new ServerSocket(0, 1, InetAddress.getLoopbackAddress())) {
            closed = socket.getLocalPort();
        }
        long started = System.nanoTime();
        assertDoesNotThrow(() -> init(Map.of(
                "url", "localhost", "port", Integer.toString(closed), "use_tls", "true", "ca_cert_file", ca1.toString())));
        long tookMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
        assertTrue(tookMillis < 1_000, "init waited " + tookMillis + " ms for the broker");
    }

    /** The factory's init with these settings, closed at once; what init throws is thrown. */
    private static void init(Map<String, String> settings) {
        Config.Scope scope = (Config.Scope) Proxy.newProxyInstance(Config.Scope.class.getClassLoader(),
                new Class<?>[]{Config.Scope.class},
                (proxy, method, arguments) -> method.getName().equals("get") && arguments != null && arguments.length == 1
                        ? settings.get((String) arguments[0])
                        : null);
        RabbitMqEventListenerProviderFactory factory = new RabbitMqEventListenerProviderFactory();
        try {
            factory.init(scope);
        } finally {
            factory.close();
        }
    }

    private static RabbitMqConfig tls(String host, int port, Path caCertFile) {
        return RabbitMqConfig.from(Map.of(
                "url", host, "port", Integer.toString(port), "use_tls", "true", "ca_cert_file", caCertFile.toString())::get);
    }

    /** A TLS server on the loopback address for one connection: the handshake, then 8 bytes. */
    private static final class TlsServer implements AutoCloseable {
        private final SSLServerSocket socket;
        private final CompletableFuture<Boolean> handshake = new CompletableFuture<>();
        private final CompletableFuture<byte[]> received = new CompletableFuture<>();
        private final CompletableFuture<String> protocol = new CompletableFuture<>();

        TlsServer() throws Exception {
            this(serverStore);
        }

        /** With protocols, the server allows only those. */
        TlsServer(Path store, String... protocols) throws Exception {
            KeyStore keyStore = KeyStore.getInstance("PKCS12");
            try (InputStream input = Files.newInputStream(store)) {
                keyStore.load(input, STORE_PASSWORD.toCharArray());
            }
            KeyManagerFactory keyManagers = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm());
            keyManagers.init(keyStore, STORE_PASSWORD.toCharArray());
            SSLContext context = SSLContext.getInstance("TLS");
            context.init(keyManagers.getKeyManagers(), null, null);
            socket = (SSLServerSocket) context.getServerSocketFactory().createServerSocket(0, 1, InetAddress.getLoopbackAddress());
            socket.setSoTimeout(10_000);
            if (protocols.length > 0) {
                socket.setEnabledProtocols(protocols);
            }
            Thread thread = new Thread(this::serve, "tls-test-server");
            thread.setDaemon(true);
            thread.start();
        }

        private void serve() {
            try (SSLSocket connection = (SSLSocket) socket.accept()) {
                connection.setSoTimeout(5_000);
                try {
                    connection.startHandshake();
                } catch (IOException failed) {
                    handshake.complete(false);
                    received.complete(new byte[0]);
                    protocol.complete("");
                    return;
                }
                handshake.complete(true);
                protocol.complete(connection.getSession().getProtocol());
                received.complete(connection.getInputStream().readNBytes(AMQP_HEADER.length));
            } catch (IOException failure) {
                handshake.complete(false);
                received.complete(new byte[0]);
                protocol.complete("");
            }
        }

        /** The protocol the handshake agreed on; empty if it failed. */
        String protocol() throws Exception {
            return protocol.get(10, TimeUnit.SECONDS);
        }

        int port() {
            return socket.getLocalPort();
        }

        boolean handshake() throws Exception {
            return handshake.get(10, TimeUnit.SECONDS);
        }

        byte[] received() throws Exception {
            return received.get(10, TimeUnit.SECONDS);
        }

        @Override
        public void close() throws IOException {
            socket.close();
        }
    }

    private static Path certificateAuthority(String name, String subject) throws Exception {
        Path store = dir.resolve(name + ".p12");
        Path certificate = dir.resolve(name + ".pem");
        keytool("-genkeypair", "-alias", "ca", "-keyalg", "EC", "-groupname", "secp256r1", "-dname", subject,
                "-ext", "bc:c", "-ext", "ku:c=keyCertSign,cRLSign", "-validity", "2",
                "-keystore", store.toString(), "-storetype", "PKCS12", "-storepass", STORE_PASSWORD);
        keytool("-exportcert", "-rfc", "-alias", "ca", "-keystore", store.toString(), "-storepass", STORE_PASSWORD,
                "-file", certificate.toString());
        return certificate;
    }

    private static void keytool(String... arguments) throws Exception {
        List<String> command = new ArrayList<>();
        command.add(Path.of(System.getProperty("java.home"), "bin", "keytool").toString());
        command.addAll(List.of(arguments));
        Process process = new ProcessBuilder(command).redirectErrorStream(true).start();
        String output = new String(process.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
        if (!process.waitFor(60, TimeUnit.SECONDS) || process.exitValue() != 0) {
            fail("keytool " + arguments[0] + " failed: " + output);
        }
    }

    private static <T extends Throwable> T find(Throwable failure, Class<T> type) {
        for (Throwable cause = failure; cause != null; cause = cause.getCause()) {
            if (type.isInstance(cause)) {
                return type.cast(cause);
            }
        }
        return null;
    }

    private static String chain(Throwable failure) {
        StringBuilder chain = new StringBuilder();
        for (Throwable cause = failure; cause != null; cause = cause.getCause()) {
            chain.append(cause.getClass().getName()).append(": ").append(cause.getMessage()).append(" <- ");
        }
        return chain.toString();
    }
}
