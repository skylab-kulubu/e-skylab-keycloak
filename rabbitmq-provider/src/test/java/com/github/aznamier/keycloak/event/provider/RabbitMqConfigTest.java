package com.github.aznamier.keycloak.event.provider;

import org.junit.jupiter.api.Test;
import org.keycloak.events.Event;
import org.keycloak.events.EventType;
import org.keycloak.events.admin.OperationType;

import java.util.List;
import java.util.Map;
import java.util.Set;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

class RabbitMqConfigTest {

    @Test
    void normalizesRoutingKeySegments() {
        assertEquals("e-skylab_org", RabbitMqConfig.normalize("e-skylab org!"));
    }

    @Test
    void removesDotsFromTopicSegments() {
        assertEquals("myyildizskylabcom", RabbitMqConfig.withoutDots("my.yildizskylab.com"));
    }

    @Test
    void theCatalogIsTheDefault() {
        RabbitMqConfig config = RabbitMqConfig.from(name -> null);

        assertEquals(List.of(EventType.REGISTER, EventType.UPDATE_EMAIL, EventType.UPDATE_PROFILE, EventType.DELETE_ACCOUNT,
                        EventType.UPDATE_CREDENTIAL, EventType.REMOVE_CREDENTIAL,
                        EventType.FEDERATED_IDENTITY_LINK, EventType.REMOVE_FEDERATED_IDENTITY),
                List.copyOf(config.eventTypes()));
        assertEquals(List.of("USER", "GROUP", "GROUP_MEMBERSHIP"), List.copyOf(config.adminResources()));
    }

    @Test
    void eachAdminResourceHasItsOwnOperations() {
        assertEquals(Map.of(
                        "USER", Set.of(OperationType.CREATE, OperationType.UPDATE, OperationType.DELETE),
                        "GROUP", Set.of(OperationType.DELETE),
                        "GROUP_MEMBERSHIP", Set.of(OperationType.CREATE, OperationType.DELETE)),
                RabbitMqConfig.CATALOG_ADMIN_OPERATIONS);
        assertEquals(Map.of("USER", Set.of(OperationType.CREATE, OperationType.UPDATE, OperationType.DELETE)),
                RabbitMqConfig.from(Map.of("admin_resources", "USER")::get).adminOperations());
    }

    @Test
    void aListNarrowsTheCatalogAndNothingOutsideItPasses() {
        assertEquals(Set.of(EventType.REGISTER, EventType.UPDATE_EMAIL),
                RabbitMqConfig.eventTypes(" register , UPDATE_EMAIL,LOGIN,REGISTER_ERROR,,NOT_A_TYPE "));
        assertEquals(Set.of("USER"), RabbitMqConfig.adminResources("user, REALM, CLIENT"));
        assertEquals(Set.of("GROUP"), RabbitMqConfig.adminResources(" group ,CLIENT_ROLE_MAPPING"));
        assertEquals(Set.of("USER", "GROUP", "GROUP_MEMBERSHIP"),
                RabbitMqConfig.adminResources("USER,GROUP, group_membership"));
    }

    @Test
    void anEmptyListSelectsNothing() {
        assertEquals(Set.of(), RabbitMqConfig.eventTypes(""));
        assertEquals(Set.of(), RabbitMqConfig.eventTypes(" , "));
        assertEquals(Set.of(), RabbitMqConfig.adminResources(""));
    }

    @Test
    void theSettingsComeFromTheirNames() {
        Map<String, String> settings = Map.of(
                "url", "rabbitmq", "port", "5673", "username", "keycloak-events", "password", "secret",
                "vhost", "skylab", "exchange", "keycloak.events", "event_types", "UPDATE_PROFILE",
                "admin_resources", "");
        RabbitMqConfig config = RabbitMqConfig.from(settings::get);

        assertEquals("rabbitmq", config.host());
        assertEquals(5673, config.port());
        assertEquals("keycloak-events", config.username());
        assertEquals("skylab", config.virtualHost());
        assertEquals("keycloak.events", config.exchange());
        assertEquals(Set.of(EventType.UPDATE_PROFILE), config.eventTypes());
        assertEquals(Set.of(), config.adminResources());
    }

    @Test
    void tlsIsOffAndPlainAmqpOn5672ByDefault() {
        RabbitMqConfig config = RabbitMqConfig.from(name -> null);

        assertEquals(false, config.useTls());
        assertEquals(5672, config.port());
        assertEquals("", config.caCertFile());
    }

    @Test
    void withTlsAnUnsetPortIs5671() {
        assertEquals(5671, RabbitMqConfig.from(Map.of("use_tls", "true")::get).port());
        assertEquals(5671, RabbitMqConfig.from(Map.of("use_tls", "true", "port", " ")::get).port());
        assertEquals(5672, RabbitMqConfig.from(Map.of("use_tls", "false")::get).port());
    }

    @Test
    void aConfiguredPortIsKeptWithAndWithoutTls() {
        assertEquals(5673, RabbitMqConfig.from(Map.of("use_tls", "true", "port", "5673")::get).port());
        assertEquals(5671, RabbitMqConfig.from(Map.of("use_tls", "false", "port", "5671")::get).port());
    }

    /** TLS to plain AMQP's port could never connect: Keycloak does not start with it. */
    @Test
    void withTlsThePlainPortStopsStartUp() {
        IllegalArgumentException failure = assertThrows(IllegalArgumentException.class,
                () -> RabbitMqConfig.from(Map.of("use_tls", "true", "port", "5672")::get));

        assertTrue(failure.getMessage().contains("KK_TO_RMQ_PORT"), failure.getMessage());
    }

    /** use_tls is true or false: a typo would have read as false and sent events in the clear. */
    @Test
    void useTlsIsTrueOrFalseAndNothingElse() {
        assertEquals(true, RabbitMqConfig.from(Map.of("use_tls", " true ")::get).useTls());
        assertEquals(false, RabbitMqConfig.from(Map.of("use_tls", "false")::get).useTls());
        assertEquals(false, RabbitMqConfig.from(Map.of("use_tls", "")::get).useTls());
        for (String value : List.of("yes", "1", "on", "TRUE", "True", "ture")) {
            IllegalArgumentException failure = assertThrows(IllegalArgumentException.class,
                    () -> RabbitMqConfig.from(Map.of("use_tls", value)::get), value);
            assertTrue(failure.getMessage().contains("use_tls (KK_TO_RMQ_USE_TLS) must be true or false"), failure.getMessage());
        }
    }

    @Test
    void theCaCertFileIsReadFromItsName() {
        RabbitMqConfig config = RabbitMqConfig.from(Map.of(
                "use_tls", "true", "ca_cert_file", "/etc/rabbitmq-ca/ca.crt", "trust_store", "/old/trust.jks")::get);

        assertEquals(true, config.useTls());
        assertEquals("/etc/rabbitmq-ca/ca.crt", config.caCertFile());
        assertEquals("/old/trust.jks", config.trustStore());
        assertEquals("CA file /etc/rabbitmq-ca/ca.crt", RabbitMqTls.trustSource(config));
    }

    @Test
    void aFieldWithoutAValueIsLeftOut() {
        Event event = new Event();
        event.setType(EventType.DELETE_ACCOUNT);
        event.setRealmId("realm-uuid");
        event.setTime(1L);

        assertEquals(List.of("id", "type", "realmId", "time"), List.copyOf(EventMessages.user(event, "event-id").keySet()));
    }
}
