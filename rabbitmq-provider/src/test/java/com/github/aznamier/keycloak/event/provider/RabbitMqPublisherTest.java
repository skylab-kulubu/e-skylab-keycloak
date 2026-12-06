package com.github.aznamier.keycloak.event.provider;

import com.github.aznamier.keycloak.event.provider.FakeBroker.Answer;
import com.github.aznamier.keycloak.event.provider.RabbitMqPublisher.Outcome;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;

import javax.net.ssl.SSLHandshakeException;
import java.io.IOException;
import java.net.ConnectException;
import java.security.cert.CertPathValidatorException;
import java.security.cert.CertificateException;
import java.security.cert.CertificateExpiredException;
import java.util.List;
import java.util.concurrent.atomic.AtomicLong;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

class RabbitMqPublisherTest {

    private final FakeBroker broker = new FakeBroker();
    private final AtomicLong now = new AtomicLong(1_000_000);
    private RabbitMqPublisher publisher;

    @AfterEach
    void stop() {
        if (publisher != null) {
            publisher.close();
        }
    }

    private RabbitMqPublisher publisher() {
        publisher = new RabbitMqPublisher("keycloak.events", broker.connector(), now::get, 200);
        return publisher;
    }

    @Test
    void aBatchGoesOnOneConfirmChannelPersistentAndMandatory() {
        publisher();
        assertTrue(publisher.ready(true));

        List<Outcome> outcomes = publisher.publish(List.of(FakeBroker.message("a"), FakeBroker.message("b")));

        assertEquals(List.of(Outcome.CONFIRMED, Outcome.CONFIRMED), outcomes);
        assertEquals(2, broker.published.size());
        FakeBroker.Published first = broker.published.get(0);
        assertEquals("keycloak.events", first.exchange());
        assertEquals("KK.EVENT.ADMIN.e-skylab.SUCCESS.USER.UPDATE", first.routingKey());
        assertTrue(first.mandatory(), "every message is mandatory");
        assertEquals(2, first.properties().getDeliveryMode());
        assertEquals("a", first.properties().getMessageId());
        assertEquals("{\"id\":\"a\"}", first.body());
        assertEquals(1, broker.calls.stream().filter("confirmSelect"::equals).count(), broker.calls.toString());
        assertEquals(2, publisher.published());

        assertTrue(publisher.ready(false));
        publisher.publish(List.of(FakeBroker.message("c")));
        assertEquals(1, broker.connections.get(), "one connection");
        assertEquals(1, broker.channels.get(), "one channel");
    }

    /** A channel whose confirm.select fails is closed, not left holding one of the connection's channels. */
    @Test
    void aChannelWhoseConfirmSelectFailsIsClosed() {
        publisher();
        broker.failConfirmSelect = true;

        assertFalse(publisher.ready(true));

        assertEquals(1, broker.channels.get());
        assertTrue(broker.calls.contains("channel.close"), broker.calls.toString());
        assertEquals(1, publisher.connectFailures());

        broker.failConfirmSelect = false;
        now.addAndGet(RabbitMqPublisher.MAX_RETRY_MILLIS);
        assertTrue(publisher.ready(false));
    }

    @Test
    void everyMessageOfAMixedBatchGetsItsOwnOutcome() {
        publisher();
        publisher.ready(true);
        broker.answers.addAll(List.of(Answer.ACK, Answer.NACK, Answer.RETURN, Answer.ACK));

        List<Outcome> outcomes = publisher.publish(List.of(FakeBroker.message("a"), FakeBroker.message("b"),
                FakeBroker.message("c"), FakeBroker.message("d")));

        assertEquals(List.of(Outcome.CONFIRMED, Outcome.NACK, Outcome.RETURNED, Outcome.CONFIRMED), outcomes);
        assertEquals(2, publisher.published());
        assertEquals(1, publisher.failures(Outcome.NACK));
        assertEquals(1, publisher.failures(Outcome.RETURNED));
    }

    @Test
    void anUnansweredBatchTimesOutAndTheConnectionIsDropped() {
        publisher();
        publisher.ready(true);
        broker.answer = Answer.SILENT;

        List<Outcome> outcomes = publisher.publish(List.of(FakeBroker.message("a"), FakeBroker.message("b")));

        assertEquals(List.of(Outcome.TIMEOUT, Outcome.TIMEOUT), outcomes);
        assertTrue(broker.calls.contains("connection.abort"), broker.calls.toString());
        assertEquals(2, publisher.failures(Outcome.TIMEOUT));
        // A new connection only after the pause.
        broker.answer = Answer.ACK;
        assertFalse(publisher.ready(false));
        now.addAndGet(RabbitMqPublisher.RETRY_MILLIS);
        assertTrue(publisher.ready(false));
        assertEquals(2, broker.connections.get());
        assertEquals(List.of(Outcome.CONFIRMED), publisher.publish(List.of(FakeBroker.message("a"))));
    }

    @Test
    void aClosedChannelClosesTheBatchAndTheNextOneOpensANewChannel() {
        publisher();
        publisher.ready(true);
        broker.answer = Answer.CLOSE;

        List<Outcome> outcomes = publisher.publish(List.of(FakeBroker.message("a"), FakeBroker.message("b")));

        assertEquals(List.of(Outcome.CLOSED, Outcome.CLOSED), outcomes);
        broker.answer = Answer.ACK;
        assertTrue(publisher.ready(false), "the connection stays, a new channel opens");
        assertEquals(1, broker.connections.get());
        assertEquals(2, broker.channels.get());
        assertEquals(List.of(Outcome.CONFIRMED), publisher.publish(List.of(FakeBroker.message("a"))));
    }

    @Test
    void aBlockedBrokerGetsNothingUntilItUnblocks() throws Exception {
        publisher();
        assertTrue(publisher.ready(true));
        broker.block();

        assertTrue(publisher.blocked());
        assertFalse(publisher.ready(false));
        assertEquals(List.of(Outcome.BLOCKED), publisher.publish(List.of(FakeBroker.message("a"))));
        assertEquals(0, broker.published.size(), "nothing is published while the broker blocks");

        broker.unblock();
        assertTrue(publisher.ready(false));
        assertEquals(List.of(Outcome.CONFIRMED), publisher.publish(List.of(FakeBroker.message("a"))));
    }

    @Test
    void aBlockInTheMiddleOfABatchStopsItAndTheChannelIsLetGo() throws Exception {
        publisher();
        publisher.ready(true);
        broker.answers.add(Answer.ACK_THEN_BLOCK);

        List<Outcome> outcomes = publisher.publish(List.of(FakeBroker.message("a"), FakeBroker.message("b")));

        assertEquals(List.of(Outcome.CONFIRMED, Outcome.BLOCKED), outcomes);
        assertEquals(1, broker.published.size());
        assertFalse(publisher.ready(false));
        assertFalse(broker.calls.contains("channel.close"), "no close on a connection the broker does not read");

        broker.unblock();
        assertTrue(publisher.ready(false));
        assertTrue(broker.calls.contains("channel.close"), "the let-go channel is closed once the broker reads again");
        assertEquals(2, broker.channels.get());
    }

    @Test
    void aConnectionLostWhileBlockedIsReplacedAndPublishingGoesOn() throws Exception {
        publisher();
        publisher.ready(true);
        broker.block();
        broker.dropConnection();

        assertTrue(publisher.ready(false), "the blocked flag went with its connection");
        assertEquals(2, broker.connections.get());
        assertEquals(List.of(Outcome.CONFIRMED), publisher.publish(List.of(FakeBroker.message("a"))));
    }

    @Test
    void anUnreachableBrokerIsTriedAgainAfterAGrowingPause() {
        publisher();
        broker.refuse = true;

        assertFalse(publisher.ready(true));
        assertEquals(1, publisher.connectFailures());
        assertFalse(publisher.ready(false));
        assertEquals(1, publisher.connectFailures(), "not again inside the pause");

        now.addAndGet(RabbitMqPublisher.RETRY_MILLIS);
        assertFalse(publisher.ready(false));
        assertEquals(2, publisher.connectFailures());

        now.addAndGet(RabbitMqPublisher.RETRY_MILLIS);
        assertFalse(publisher.ready(false));
        assertEquals(2, publisher.connectFailures(), "the pause doubled to 10 s");
        now.addAndGet(RabbitMqPublisher.RETRY_MILLIS);
        assertFalse(publisher.ready(false));
        assertEquals(3, publisher.connectFailures());

        broker.refuse = false;
        now.addAndGet(RabbitMqPublisher.MAX_RETRY_MILLIS);
        assertTrue(publisher.ready(false));
        assertTrue(publisher.connected());
    }

    @Test
    void thePauseStopsAtAMinute() {
        publisher();
        broker.refuse = true;
        for (int attempt = 0; attempt < 10; attempt++) {
            now.addAndGet(RabbitMqPublisher.MAX_RETRY_MILLIS);
            publisher.ready(false);
        }
        long failures = publisher.connectFailures();
        now.addAndGet(RabbitMqPublisher.MAX_RETRY_MILLIS - 1);
        publisher.ready(false);
        assertEquals(failures, publisher.connectFailures());
        now.addAndGet(1);
        publisher.ready(false);
        assertEquals(failures + 1, publisher.connectFailures());
    }

    @Test
    void aConnectionMadeAfterClosingIsClosedAtOnce() {
        publisher();
        broker.beforeOpen = () -> publisher.close();

        assertFalse(publisher.ready(true));
        assertFalse(broker.connectionOpen());
        assertFalse(publisher.connected());
    }

    @Test
    void closingClosesTheConnection() {
        publisher();
        publisher.ready(true);

        publisher.close();

        assertFalse(broker.connectionOpen());
        assertFalse(publisher.ready(false));
    }

    /** The WARN line's reason: each cause once, the root always, no repeated message. */
    @Test
    void theReasonOfAFailedConnectionNamesItsCauses() {
        CertPathValidatorException validator = new CertPathValidatorException("validity check failed",
                new CertificateExpiredException("NotAfter: Mon Dec 01 06:20:00 TRT 2026"));
        SSLHandshakeException expired = new SSLHandshakeException(
                "PKIX path validation failed: java.security.cert.CertPathValidatorException: validity check failed");
        expired.initCause(validator);
        assertEquals("SSLHandshakeException: PKIX path validation failed: java.security.cert.CertPathValidatorException: "
                        + "validity check failed <- CertificateExpiredException: NotAfter: Mon Dec 01 06:20:00 TRT 2026",
                RabbitMqPublisher.causes(expired));

        SSLHandshakeException name = new SSLHandshakeException("No subject alternative DNS name matching rabbitmq found.");
        name.initCause(new CertificateException("No subject alternative DNS name matching rabbitmq found."));
        assertEquals("SSLHandshakeException: No subject alternative DNS name matching rabbitmq found. <- CertificateException",
                RabbitMqPublisher.causes(name));

        assertEquals("ConnectException: Connection refused", RabbitMqPublisher.causes(new ConnectException("Connection refused")));

        Exception deep = new IOException("level 0", new IOException("level 1", new IOException("level 2",
                new IOException("level 3", new IOException("level 4", new IOException("x".repeat(300)))))));
        String causes = RabbitMqPublisher.causes(deep);
        assertEquals(RabbitMqPublisher.MAX_CAUSES, causes.split(" <- ").length, causes);
        assertTrue(causes.startsWith("IOException: level 0 <- IOException: level 1 <- IOException: level 2 <- IOException: xxx"), causes);
        assertTrue(causes.endsWith("x…"), causes);
        assertEquals(RabbitMqPublisher.MESSAGE_CHARS, causes.substring(causes.lastIndexOf(": ") + 2).length() - 1);
    }
}
