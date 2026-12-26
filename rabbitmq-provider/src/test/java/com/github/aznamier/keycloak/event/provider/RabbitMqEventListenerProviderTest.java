package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.AMQP;
import org.junit.jupiter.api.Test;
import org.keycloak.events.Event;
import org.keycloak.events.EventType;
import org.keycloak.events.admin.AdminEvent;
import org.keycloak.events.admin.AuthDetails;
import org.keycloak.events.admin.OperationType;
import org.keycloak.models.KeycloakContext;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakTransaction;
import org.keycloak.models.KeycloakTransactionManager;
import org.keycloak.util.JsonSerialization;

import java.lang.reflect.Proxy;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

class RabbitMqEventListenerProviderTest {

    private static final String ADDRESS = "ayse.yilmaz@example.invalid";
    private static final String IP = "192.0.2.10";

    private final List<Published> published = new ArrayList<>();
    private final AtomicReference<KeycloakTransaction> afterCompletion = new AtomicReference<>();
    private final AtomicInteger wakes = new AtomicInteger();
    private final AtomicBoolean active = new AtomicBoolean(true);

    private record Published(String routingKey, AMQP.BasicProperties properties, String body) {
    }

    @Test
    void theEventIsWrittenInTheTransactionAndTheRelayIsWokenAfterTheCommit() {
        RabbitMqEventListenerProvider provider = provider();

        provider.onEvent(userAdminEvent(OperationType.CREATE), false);
        provider.onEvent(userEvent(EventType.REGISTER));

        // In the transaction: the outbox rows commit or roll back with the change they report.
        assertEquals(2, published.size());
        assertEquals(0, wakes.get(), "the relay is woken only after the commit");
        commit();
        assertEquals(1, wakes.get(), "one wake for the transaction, not one per event");
    }

    @Test
    void aListenerOutsideATransactionWakesTheRelayAtOnce() {
        active.set(false);
        RabbitMqEventListenerProvider provider = provider();

        provider.onEvent(userEvent(EventType.UPDATE_PROFILE));

        assertEquals(1, published.size());
        assertEquals(null, afterCompletion.get(), "nothing to enlist without a transaction");
        assertEquals(1, wakes.get());
    }

    @Test
    void aRegisterEventCarriesIdentifiersOnly() throws Exception {
        RabbitMqEventListenerProvider provider = provider();
        Event event = userEvent(EventType.REGISTER);

        provider.onEvent(event);
        commit();

        assertEquals(1, published.size());
        Published message = published.get(0);
        assertEquals("KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.REGISTER", message.routingKey());
        Map<?, ?> body = JsonSerialization.readValue(message.body(), Map.class);
        assertEquals(List.of("id", "type", "realmId", "clientId", "userId", "time"), List.copyOf(body.keySet()));
        assertEquals(event.getId(), body.get("id"));
        assertEquals("REGISTER", body.get("type"));
        assertEquals("realm-uuid", body.get("realmId"));
        assertEquals("account.center", body.get("clientId"));
        assertEquals("user-uuid", body.get("userId"));
        assertEquals(1_789_833_600_000L, ((Number) body.get("time")).longValue());
        assertNoPersonalData(message.body());
        assertEquals(event.getId(), message.properties().getMessageId());
        assertEquals("Keycloak", message.properties().getAppId());
        assertEquals("application/json", message.properties().getContentType());
        // content-encoding is a content coding (gzip), not a charset: none is applied.
        assertEquals(null, message.properties().getContentEncoding());
        assertEquals(2, message.properties().getDeliveryMode());
        assertEquals(Map.of(
                "cloudEvents_specversion", "1.0",
                "cloudEvents_id", event.getId(),
                "cloudEvents_source", "https://e.yildizskylab.com/realms/e-skylab",
                "cloudEvents_type", "com.yildizskylab.keycloak.register",
                "cloudEvents_time", "2026-09-19T16:00:00Z",
                "cloudEvents_subject", "users/user-uuid",
                "cloudEvents_dataschema", "tag:yildizskylab.com,2026:schema:keycloak.user-event:1"),
                message.properties().getHeaders());
        assertNoPersonalData(message.properties().getHeaders().toString());
    }

    @Test
    void anAdminEventIsACloudEventInBinaryMode() {
        RabbitMqEventListenerProvider provider = provider();
        AdminEvent event = groupAdminEvent(OperationType.DELETE);

        provider.onEvent(event, true);
        commit();

        Map<String, Object> headers = published.get(0).properties().getHeaders();
        assertEquals("com.yildizskylab.keycloak.admin.group.delete", headers.get("cloudEvents_type"));
        assertEquals("groups/group-uuid", headers.get("cloudEvents_subject"));
        assertEquals("tag:yildizskylab.com,2026:schema:keycloak.admin-event:1", headers.get("cloudEvents_dataschema"));
        assertEquals(event.getId(), headers.get("cloudEvents_id"));
        assertFalse(headers.toString().contains("Ekip"), "the group's name");
    }

    @Test
    void aRealmNameIsOnePathSegmentOfTheSource() {
        assertEquals("https://e.yildizskylab.com/realms/e-skylab", CloudEvents.source("e-skylab"));
        assertEquals("https://e.yildizskylab.com/realms/a%20b%2Fc", CloudEvents.source("a b/c"));
        assertEquals("https://e.yildizskylab.com/realms/UNKNOWN", CloudEvents.source(null));
    }

    @Test
    void everyCatalogUserEventIsPublished() {
        RabbitMqEventListenerProvider provider = provider();
        for (EventType type : List.of(EventType.REGISTER, EventType.UPDATE_EMAIL, EventType.UPDATE_PROFILE,
                EventType.DELETE_ACCOUNT, EventType.UPDATE_CREDENTIAL, EventType.REMOVE_CREDENTIAL,
                EventType.FEDERATED_IDENTITY_LINK, EventType.REMOVE_FEDERATED_IDENTITY)) {
            provider.onEvent(userEvent(type));
        }

        commit();

        assertEquals(List.of(
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.REGISTER",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.UPDATE_EMAIL",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.UPDATE_PROFILE",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.DELETE_ACCOUNT",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.UPDATE_CREDENTIAL",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.REMOVE_CREDENTIAL",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.FEDERATED_IDENTITY_LINK",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.REMOVE_FEDERATED_IDENTITY"), routingKeys());
        published.forEach(message -> assertNoPersonalData(message.body()));
    }

    /** The provider's alias and the linked account's username (a school address) stay in Keycloak. */
    @Test
    void aSignInAccountEventIsIdentifiersOnlyAndTheFlowsOwnEventsAreNotPublished() throws Exception {
        RabbitMqEventListenerProvider provider = provider();
        for (EventType type : List.of(EventType.IDENTITY_PROVIDER_FIRST_LOGIN, EventType.IDENTITY_PROVIDER_LINK_ACCOUNT,
                EventType.FEDERATED_IDENTITY_OVERRIDE_LINK, EventType.FEDERATED_IDENTITY_LINK_ERROR,
                EventType.REMOVE_FEDERATED_IDENTITY_ERROR, EventType.FEDERATED_IDENTITY_LINK,
                EventType.REMOVE_FEDERATED_IDENTITY)) {
            Event event = userEvent(type);
            Map<String, String> details = new HashMap<>(event.getDetails());
            details.put("identity_provider", "OBS-alias");
            details.put("identity_provider_username", "okul.adresi@example.invalid");
            event.setDetails(details);
            provider.onEvent(event);
        }

        commit();

        assertEquals(List.of(
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.FEDERATED_IDENTITY_LINK",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.REMOVE_FEDERATED_IDENTITY"), routingKeys());
        for (Published message : published) {
            assertEquals(List.of("id", "type", "realmId", "clientId", "userId", "time"),
                    List.copyOf(JsonSerialization.readValue(message.body(), Map.class).keySet()));
            String sent = message.body() + message.properties().getHeaders();
            assertNoPersonalData(sent);
            assertFalse(sent.contains("OBS-alias") || sent.contains("okul.adresi"), sent);
        }
    }

    @Test
    void aCredentialEventSaysOnlyWhichKindOfCredentialChanged() throws Exception {
        for (EventType type : List.of(EventType.UPDATE_CREDENTIAL, EventType.REMOVE_CREDENTIAL)) {
            for (String credentialType : List.of("password", "otp", "webauthn-passwordless", "webauthn")) {
                published.clear();
                RabbitMqEventListenerProvider provider = provider();
                provider.onEvent(credentialEvent(type, credentialType));
                commit();

                assertEquals(1, published.size());
                Published message = published.get(0);
                Map<?, ?> body = JsonSerialization.readValue(message.body(), Map.class);
                assertEquals(List.of("id", "type", "realmId", "clientId", "userId", "time", "credentialType"),
                        List.copyOf(body.keySet()));
                assertEquals(type.name(), body.get("type"));
                assertEquals(credentialType, body.get("credentialType"));
                assertNoCredentialData(message);
            }
        }
    }

    @Test
    void aCredentialTypeOutsideTheListIsOtherAndItsTextIsNotSent() throws Exception {
        for (String credentialType : Arrays.asList("recovery-authn-codes", "Password", "otp 0555 000 00 00", "", null)) {
            published.clear();
            RabbitMqEventListenerProvider provider = provider();
            provider.onEvent(credentialEvent(EventType.UPDATE_CREDENTIAL, credentialType));
            commit();

            Published message = published.get(0);
            assertEquals("other", JsonSerialization.readValue(message.body(), Map.class).get("credentialType"));
            assertNoCredentialData(message);
            assertFalse(message.body().contains("recovery") || message.body().contains("0555"), message.body());
        }

        published.clear();
        RabbitMqEventListenerProvider provider = provider();
        Event withoutDetails = userEvent(EventType.REMOVE_CREDENTIAL);
        withoutDetails.setDetails(null);
        provider.onEvent(withoutDetails);
        commit();
        assertEquals("other", JsonSerialization.readValue(published.get(0).body(), Map.class).get("credentialType"));
    }

    /** Keycloak sends UPDATE_CREDENTIAL with UPDATE_PASSWORD or UPDATE_TOTP, REMOVE_CREDENTIAL with REMOVE_TOTP. */
    @Test
    void oneCredentialChangeIsOneEventAndARefusedOneIsNone() {
        RabbitMqEventListenerProvider provider = provider();
        provider.onEvent(credentialEvent(EventType.UPDATE_PASSWORD, "password"));
        provider.onEvent(credentialEvent(EventType.UPDATE_CREDENTIAL, "password"));
        provider.onEvent(credentialEvent(EventType.UPDATE_CREDENTIAL, "otp"));
        provider.onEvent(credentialEvent(EventType.UPDATE_TOTP, "otp"));
        provider.onEvent(credentialEvent(EventType.REMOVE_TOTP, "otp"));
        provider.onEvent(credentialEvent(EventType.REMOVE_CREDENTIAL, "otp"));
        for (EventType refused : List.of(EventType.UPDATE_CREDENTIAL_ERROR, EventType.REMOVE_CREDENTIAL_ERROR,
                EventType.UPDATE_CREDENTIAL, EventType.REMOVE_CREDENTIAL)) {
            Event event = credentialEvent(refused, "password");
            event.setError("password_rejected");
            provider.onEvent(event);
        }

        commit();

        assertEquals(List.of(
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.UPDATE_CREDENTIAL",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.UPDATE_CREDENTIAL",
                "KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.REMOVE_CREDENTIAL"), routingKeys());
    }

    /** What Keycloak and the account SPI put on a credential event, the personal parts included. */
    private static Event credentialEvent(EventType type, String credentialType) {
        Event event = userEvent(type);
        Map<String, String> details = new HashMap<>(event.getDetails());
        details.put("credential_type", credentialType);
        details.put("credential_id", "credential-uuid");
        details.put("selected_credential_id", "credential-uuid");
        details.put("credential_user_label", "Telefonum");
        details.put("public_key_credential_id", "passkey-id");
        details.put("public_key_credential_label", "Telefonum");
        details.put("public_key_credential_aaguid", "aaguid-value");
        event.setDetails(details);
        return event;
    }

    private static void assertNoCredentialData(Published message) {
        String sent = message.body() + message.properties().getHeaders();
        assertNoPersonalData(sent);
        for (String value : List.of("credential-uuid", "Telefonum", "passkey-id", "aaguid-value")) {
            assertFalse(sent.contains(value), value);
        }
    }

    @Test
    void userEventsOutsideTheCatalogAndErrorsOpenNoChannel() {
        RabbitMqEventListenerProvider provider = provider();
        provider.onEvent(userEvent(EventType.LOGIN));
        provider.onEvent(userEvent(EventType.LOGIN_ERROR));
        provider.onEvent(userEvent(EventType.CODE_TO_TOKEN));
        Event registerError = userEvent(EventType.REGISTER_ERROR);
        registerError.setError("invalid_registration");
        provider.onEvent(registerError);
        Event failedRegister = userEvent(EventType.REGISTER);
        failedRegister.setError("email_in_use");
        provider.onEvent(failedRegister);

        commit();

        assertEquals(List.of(), published);
    }

    @Test
    void theTypeListNarrowsTheCatalog() {
        RabbitMqEventListenerProvider provider = provider(Map.of("event_types", "REGISTER"));
        provider.onEvent(userEvent(EventType.REGISTER));
        provider.onEvent(userEvent(EventType.UPDATE_EMAIL));

        commit();

        assertEquals(List.of("KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.REGISTER"), routingKeys());
    }

    @Test
    void anEmptyTypeListPublishesNoUserEvent() {
        RabbitMqEventListenerProvider provider = provider(Map.of("event_types", ""));
        provider.onEvent(userEvent(EventType.REGISTER));
        provider.onEvent(userAdminEvent(OperationType.CREATE), true);

        commit();

        assertEquals(List.of("KK.EVENT.ADMIN.e-skylab.SUCCESS.USER.CREATE"), routingKeys());
    }

    @Test
    void anAdminEventCarriesNeitherTheRepresentationNorItsAuthor() throws Exception {
        RabbitMqEventListenerProvider provider = provider();
        AdminEvent event = userAdminEvent(OperationType.CREATE);

        provider.onEvent(event, true);
        commit();

        assertEquals(1, published.size());
        Published message = published.get(0);
        assertEquals("KK.EVENT.ADMIN.e-skylab.SUCCESS.USER.CREATE", message.routingKey());
        Map<?, ?> body = JsonSerialization.readValue(message.body(), Map.class);
        assertEquals(List.of("id", "realmId", "resourceType", "operationType", "resourcePath", "time"),
                List.copyOf(body.keySet()));
        assertEquals(event.getId(), body.get("id"));
        assertEquals("realm-uuid", body.get("realmId"));
        assertEquals("USER", body.get("resourceType"));
        assertEquals("CREATE", body.get("operationType"));
        assertEquals("users/user-uuid", body.get("resourcePath"));
        assertNoPersonalData(message.body());
        assertFalse(message.body().contains("admin-uuid"), "the author of the change");
        assertEquals(event.getId(), message.properties().getMessageId());
        // Keycloak hands the same event to its store and every listener: it is not changed here.
        assertNotNull(event.getRepresentation());
    }

    @Test
    void anAdminEventIsWrittenAsItWasWhenItCame() throws Exception {
        RabbitMqEventListenerProvider provider = provider();
        AdminEvent event = userAdminEvent(OperationType.CREATE);
        String id = event.getId();

        provider.onEvent(event, true);
        // A builder that sends a second event with the same object must not change the first one.
        event.setId(UUID.randomUUID().toString());
        event.setOperationType(OperationType.DELETE);
        commit();

        Map<?, ?> body = JsonSerialization.readValue(published.get(0).body(), Map.class);
        assertEquals(id, body.get("id"));
        assertEquals("CREATE", body.get("operationType"));
    }

    @Test
    void adminEventsOutsideTheCatalogAndErrorsOpenNoChannel() {
        RabbitMqEventListenerProvider provider = provider();
        provider.onEvent(userAdminEvent(OperationType.ACTION), true);
        AdminEvent realm = userAdminEvent(OperationType.UPDATE);
        realm.setResourceTypeAsString("REALM");
        realm.setResourcePath("realms/e-skylab");
        provider.onEvent(realm, true);
        AdminEvent roles = userAdminEvent(OperationType.CREATE);
        roles.setResourceTypeAsString("REALM_ROLE_MAPPING");
        roles.setResourcePath("users/user-uuid/role-mappings/realm");
        provider.onEvent(roles, true);
        AdminEvent failed = userAdminEvent(OperationType.DELETE);
        failed.setError("unknown_error");
        provider.onEvent(failed, true);

        commit();

        assertEquals(List.of(), published);
    }

    @Test
    void aGroupDeleteCarriesTheGroupPathOnly() throws Exception {
        RabbitMqEventListenerProvider provider = provider();
        AdminEvent event = groupAdminEvent(OperationType.DELETE);

        provider.onEvent(event, true);
        commit();

        assertEquals(List.of("KK.EVENT.ADMIN.e-skylab.SUCCESS.GROUP.DELETE"), routingKeys());
        Published message = published.get(0);
        Map<?, ?> body = JsonSerialization.readValue(message.body(), Map.class);
        assertEquals(List.of("id", "realmId", "resourceType", "operationType", "resourcePath", "time"),
                List.copyOf(body.keySet()));
        assertEquals("GROUP", body.get("resourceType"));
        assertEquals("DELETE", body.get("operationType"));
        assertEquals("groups/group-uuid", body.get("resourcePath"));
        assertEquals(event.getId(), message.properties().getMessageId());
        assertNoPersonalData(message.body());
        assertFalse(message.body().contains("Ekip"), "the group's name");
        assertFalse(message.body().contains("admin-uuid"), "the author of the change");
    }

    @Test
    void onlyTheDeleteOfAGroupIsPublished() {
        RabbitMqEventListenerProvider provider = provider();
        provider.onEvent(groupAdminEvent(OperationType.CREATE), true);
        provider.onEvent(groupAdminEvent(OperationType.UPDATE), true);
        provider.onEvent(groupAdminEvent(OperationType.ACTION), true);
        AdminEvent failed = groupAdminEvent(OperationType.DELETE);
        failed.setError("unknown_error");
        provider.onEvent(failed, true);
        provider.onEvent(groupAdminEvent(OperationType.DELETE), true);

        commit();

        assertEquals(List.of("KK.EVENT.ADMIN.e-skylab.SUCCESS.GROUP.DELETE"), routingKeys());
    }

    @Test
    void aGroupMembershipCarriesTheUserAndTheGroupIdsOnly() throws Exception {
        RabbitMqEventListenerProvider provider = provider();
        AdminEvent event = membershipAdminEvent(OperationType.CREATE);

        provider.onEvent(event, true);
        commit();

        assertEquals(List.of("KK.EVENT.ADMIN.e-skylab.SUCCESS.GROUP_MEMBERSHIP.CREATE"), routingKeys());
        Published message = published.get(0);
        Map<?, ?> body = JsonSerialization.readValue(message.body(), Map.class);
        assertEquals(List.of("id", "realmId", "resourceType", "operationType", "resourcePath", "time"),
                List.copyOf(body.keySet()));
        assertEquals("GROUP_MEMBERSHIP", body.get("resourceType"));
        assertEquals("CREATE", body.get("operationType"));
        assertEquals("users/user-uuid/groups/group-uuid", body.get("resourcePath"));
        assertEquals(event.getId(), message.properties().getMessageId());
        Map<String, Object> headers = message.properties().getHeaders();
        assertEquals("com.yildizskylab.keycloak.admin.group_membership.create", headers.get("cloudEvents_type"));
        assertEquals("users/user-uuid/groups/group-uuid", headers.get("cloudEvents_subject"));
        assertEquals("tag:yildizskylab.com,2026:schema:keycloak.admin-event:1", headers.get("cloudEvents_dataschema"));
        for (String text : List.of(message.body(), headers.toString())) {
            assertNoPersonalData(text);
            assertFalse(text.contains("Ekip"), "the group's name or path");
            assertFalse(text.contains("admin-uuid"), "the author of the change");
        }
    }

    @Test
    void joiningAndLeavingAGroupArePublishedNothingElseOfAMembership() {
        RabbitMqEventListenerProvider provider = provider();
        provider.onEvent(membershipAdminEvent(OperationType.UPDATE), true);
        provider.onEvent(membershipAdminEvent(OperationType.ACTION), true);
        AdminEvent failed = membershipAdminEvent(OperationType.CREATE);
        failed.setError("unknown_error");
        provider.onEvent(failed, true);
        provider.onEvent(membershipAdminEvent(OperationType.CREATE), true);
        provider.onEvent(membershipAdminEvent(OperationType.DELETE), true);

        commit();

        assertEquals(List.of(
                "KK.EVENT.ADMIN.e-skylab.SUCCESS.GROUP_MEMBERSHIP.CREATE",
                "KK.EVENT.ADMIN.e-skylab.SUCCESS.GROUP_MEMBERSHIP.DELETE"), routingKeys());
        assertEquals("com.yildizskylab.keycloak.admin.group_membership.delete",
                published.get(1).properties().getHeaders().get("cloudEvents_type"));
    }

    @Test
    void aResourceListWithoutGroupMembershipPublishesNoMembership() {
        RabbitMqEventListenerProvider provider = provider(Map.of("admin_resources", "USER,GROUP"));
        provider.onEvent(membershipAdminEvent(OperationType.CREATE), true);
        provider.onEvent(membershipAdminEvent(OperationType.DELETE), true);
        provider.onEvent(groupAdminEvent(OperationType.DELETE), true);

        commit();

        assertEquals(List.of("KK.EVENT.ADMIN.e-skylab.SUCCESS.GROUP.DELETE"), routingKeys());
    }

    @Test
    void aUserOnlyResourceListPublishesNoGroupDelete() {
        RabbitMqEventListenerProvider provider = provider(Map.of("admin_resources", "USER"));
        provider.onEvent(groupAdminEvent(OperationType.DELETE), true);
        provider.onEvent(userAdminEvent(OperationType.DELETE), true);

        commit();

        assertEquals(List.of("KK.EVENT.ADMIN.e-skylab.SUCCESS.USER.DELETE"), routingKeys());
    }

    @Test
    void theUserOperationsAreNotTheGroupOnes() {
        RabbitMqEventListenerProvider provider = provider(Map.of("admin_resources", "GROUP"));
        provider.onEvent(userAdminEvent(OperationType.DELETE), true);
        provider.onEvent(userAdminEvent(OperationType.UPDATE), true);
        provider.onEvent(groupAdminEvent(OperationType.DELETE), true);

        commit();

        assertEquals(List.of("KK.EVENT.ADMIN.e-skylab.SUCCESS.GROUP.DELETE"), routingKeys());
    }

    @Test
    void anEmptyAdminResourceListPublishesNoAdminEvent() {
        RabbitMqEventListenerProvider provider = provider(Map.of("admin_resources", ""));
        provider.onEvent(userAdminEvent(OperationType.DELETE), true);
        provider.onEvent(groupAdminEvent(OperationType.DELETE), true);
        provider.onEvent(membershipAdminEvent(OperationType.CREATE), true);
        provider.onEvent(userEvent(EventType.DELETE_ACCOUNT));

        commit();

        assertEquals(List.of("KK.EVENT.CLIENT.e-skylab.SUCCESS.accountcenter.DELETE_ACCOUNT"), routingKeys());
    }

    @Test
    void anEventWithoutAnIdGetsOneForItsBodyAndItsMessageId() throws Exception {
        RabbitMqEventListenerProvider provider = provider();
        Event event = userEvent(EventType.UPDATE_PROFILE);
        event.setId(null);

        provider.onEvent(event);
        commit();

        Published message = published.get(0);
        String id = (String) JsonSerialization.readValue(message.body(), Map.class).get("id");
        assertEquals(id, UUID.fromString(id).toString());
        assertEquals(id, message.properties().getMessageId());
    }

    @Test
    void theRelayIsNotWokenWhenTheTransactionRollsBack() {
        RabbitMqEventListenerProvider provider = provider();
        provider.onEvent(userEvent(EventType.REGISTER));
        provider.onEvent(userAdminEvent(OperationType.CREATE), true);

        KeycloakTransaction transaction = afterCompletion.get();
        transaction.begin();
        transaction.rollback();

        // The rows went with the database transaction; the relay has nothing to look for.
        assertEquals(0, wakes.get());
    }

    @Test
    void eventsOutsideTheCatalogEnlistNothing() {
        RabbitMqEventListenerProvider provider = provider();
        provider.onEvent(userEvent(EventType.LOGIN));
        provider.onEvent(userAdminEvent(OperationType.ACTION), true);

        assertEquals(null, afterCompletion.get());
        assertEquals(List.of(), published);
    }

    private static void assertNoPersonalData(String body) {
        assertFalse(body.contains(ADDRESS), "the e-mail address");
        assertFalse(body.contains("ayse.yilmaz"), "the username");
        assertFalse(body.contains(IP), "the IP address");
        assertFalse(body.contains("session-uuid"), "the session");
        assertFalse(body.contains("details"), "the details");
        assertFalse(body.contains("representation"), "the representation");
        assertFalse(body.contains("authDetails"), "the author");
        assertFalse(body.contains("@class"), "a Java type");
        assertTrue(body.length() < 64 * 1024);
    }

    private List<String> routingKeys() {
        return published.stream().map(Published::routingKey).toList();
    }

    private RabbitMqEventListenerProvider provider() {
        return provider(Map.of());
    }

    private RabbitMqEventListenerProvider provider(Map<String, String> settings) {
        KeycloakTransactionManager transactions = proxy(KeycloakTransactionManager.class, (method, args) -> switch (method) {
            case "enlistAfterCompletion" -> {
                afterCompletion.set((KeycloakTransaction) args[0]);
                yield null;
            }
            case "isActive" -> active.get();
            default -> null;
        });
        KeycloakContext context = proxy(KeycloakContext.class, (method, args) -> null);
        KeycloakSession session = proxy(KeycloakSession.class, (method, args) -> switch (method) {
            case "getTransactionManager" -> transactions;
            case "getContext" -> context;
            default -> null;
        });
        Map<String, String> config = new java.util.HashMap<>(settings);
        config.putIfAbsent("exchange", "keycloak.events");
        // What the relay publishes: the message as the outbox table gives it back.
        return new RabbitMqEventListenerProvider((writing, message) -> {
            OutboxMessage stored = new OutboxMessage(message.eventId(), message.routingKey(), message.time(),
                    OutboxMessage.headers(message.headersJson()), message.body());
            published.add(new Published(stored.routingKey(), stored.properties(),
                    new String(stored.bodyBytes(), StandardCharsets.UTF_8)));
        }, wakes::incrementAndGet, session, RabbitMqConfig.from(config::get));
    }

    /** The Keycloak transaction commits; a listener that wrote nothing enlisted nothing. */
    private void commit() {
        KeycloakTransaction transaction = afterCompletion.get();
        if (transaction == null) {
            return;
        }
        transaction.begin();
        transaction.commit();
    }

    /** A user event as Keycloak's EventBuilder sends it: with the IP, the session and details. */
    private static Event userEvent(EventType type) {
        Event event = new Event();
        event.setId(UUID.randomUUID().toString());
        event.setType(type);
        event.setRealmId("realm-uuid");
        event.setRealmName("e-skylab");
        event.setClientId("account.center");
        event.setUserId("user-uuid");
        event.setSessionId("session-uuid");
        event.setIpAddress(IP);
        event.setTime(1_789_833_600_000L);
        event.setDetails(Map.of(
                "username", "ayse.yilmaz",
                "email", ADDRESS,
                "previous_email", "old." + ADDRESS,
                "register_method", "email_code"));
        return event;
    }

    /** A user admin event as AdminEventBuilder sends it with admin event details on. */
    private static AdminEvent userAdminEvent(OperationType operation) {
        AdminEvent event = new AdminEvent();
        event.setId(UUID.randomUUID().toString());
        event.setRealmId("realm-uuid");
        event.setRealmName("e-skylab");
        event.setOperationType(operation);
        event.setResourceTypeAsString("USER");
        event.setResourcePath("users/user-uuid");
        event.setTime(1_789_833_600_000L);
        event.setRepresentation("{\"username\":\"ayse.yilmaz\",\"email\":\"" + ADDRESS + "\"}");
        event.setDetails(Map.of("email", ADDRESS));
        AuthDetails author = new AuthDetails();
        author.setRealmId("master-uuid");
        author.setClientId("admin-cli");
        author.setUserId("admin-uuid");
        author.setIpAddress(IP);
        event.setAuthDetails(author);
        return event;
    }

    /** A group admin event as AdminEventBuilder sends it with admin event details on. */
    private static AdminEvent groupAdminEvent(OperationType operation) {
        AdminEvent event = userAdminEvent(operation);
        event.setResourceTypeAsString("GROUP");
        event.setResourcePath("groups/group-uuid");
        event.setRepresentation("{\"id\":\"group-uuid\",\"name\":\"Ekip\",\"path\":\"/Ekipler/Ekip\"}");
        event.setDetails(null);
        return event;
    }

    /**
     * A membership admin event as UserResource's joinGroup and removeMembership (Keycloak 26.7.4)
     * send it: the representation is the whole group, with its name and path, and the details are
     * the user's username and e-mail address.
     */
    private static AdminEvent membershipAdminEvent(OperationType operation) {
        AdminEvent event = groupAdminEvent(operation);
        event.setResourceTypeAsString("GROUP_MEMBERSHIP");
        event.setResourcePath("users/user-uuid/groups/group-uuid");
        event.setDetails(Map.of("username", "ayse.yilmaz", "email", ADDRESS));
        return event;
    }

    @FunctionalInterface
    private interface Answer {
        Object answer(String method, Object[] args);
    }

    private static <T> T proxy(Class<T> type, Answer answer) {
        return type.cast(Proxy.newProxyInstance(
                RabbitMqEventListenerProviderTest.class.getClassLoader(),
                new Class<?>[] {type},
                (target, method, args) -> {
                    if (method.getDeclaringClass() == Object.class) {
                        return switch (method.getName()) {
                            case "hashCode" -> System.identityHashCode(target);
                            case "equals" -> target == args[0];
                            default -> type.getSimpleName();
                        };
                    }
                    Object result = answer.answer(method.getName(), args);
                    if (result == null && method.getReturnType() == boolean.class) {
                        return false;
                    }
                    return result;
                }));
    }
}
