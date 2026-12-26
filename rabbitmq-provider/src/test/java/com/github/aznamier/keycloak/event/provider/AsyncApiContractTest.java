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
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicReference;
import java.util.regex.Pattern;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * The producer's side of the contract in {@code asyncapi.json} (ADR-0071, 2026-12-04 addendum):
 * every example message of the document is what this provider publishes for the same Keycloak event
 * (its headers, its body, a routing key of the example's channel), and the examples cover the whole
 * event catalog. CI checks the examples against the document's schemas and the CloudEvents rule
 * (tests/asyncapi), so what the provider publishes is valid against the schemas too.
 */
class AsyncApiContractTest {

    private static final Path DOCUMENT = Path.of("asyncapi.json");
    private static final String ADDRESS = "ayse.yilmaz@example.invalid";
    private static final String IP = "192.0.2.10";
    private static final String CREDENTIAL_ID = "credential-uuid";
    private static final String DEVICE = "Ayşe'nin telefonu";
    private static final String IDENTITY_PROVIDER = "identity-provider-alias";

    private record Published(String routingKey, AMQP.BasicProperties properties, String body) {
    }

    private record Example(String channel, String address, String name, Map<String, Object> headers,
            Map<String, Object> payload) {
    }

    @Test
    void everyExampleIsWhatTheProviderPublishes() throws Exception {
        List<Example> examples = examples();
        assertFalse(examples.isEmpty());
        for (Example example : examples) {
            List<Published> published = new ArrayList<>();
            AtomicReference<KeycloakTransaction> afterCompletion = new AtomicReference<>();
            RabbitMqEventListenerProvider provider = provider(published, afterCompletion);
            if (example.payload().containsKey("type")) {
                provider.onEvent(userEvent(example));
            } else {
                provider.onEvent(adminEvent(example), true);
            }
            KeycloakTransaction transaction = afterCompletion.get();
            assertNotNull(transaction);
            transaction.begin();
            transaction.commit();

            String label = example.channel() + " " + example.name();
            assertEquals(1, published.size(), label);
            Published message = published.get(0);
            assertTrue(addressPattern(example.address()).matcher(message.routingKey()).matches(),
                    label + ": routing key " + message.routingKey() + " is not of " + example.address());
            assertEquals(example.headers(), message.properties().getHeaders(), label + ": headers");
            assertEquals(example.payload(), JsonSerialization.readValue(message.body(), Map.class), label + ": body");
            assertEquals("application/json", message.properties().getContentType(), label);
            assertEquals(null, message.properties().getContentEncoding(), label);
            assertEquals(example.headers().get("cloudEvents_id"), message.properties().getMessageId(), label);
            assertEquals(2, message.properties().getDeliveryMode(), label);
            String sent = message.body() + message.properties().getHeaders();
            for (String personal : List.of(ADDRESS, IP, "ayse.yilmaz", CREDENTIAL_ID, DEVICE, IDENTITY_PROVIDER,
                    "recovery-authn-codes")) {
                assertFalse(sent.contains(personal), label + ": " + personal);
            }
        }
    }

    @Test
    void theExamplesCoverTheWholeCatalog() throws Exception {
        Set<String> covered = new LinkedHashSet<>();
        for (Example example : examples()) {
            covered.add((String) example.headers().get("cloudEvents_type"));
        }
        Set<String> catalog = new LinkedHashSet<>();
        RabbitMqConfig.CATALOG_EVENT_TYPES.forEach(type -> catalog.add(CloudEvents.TYPE_PREFIX + type.name().toLowerCase(Locale.ROOT)));
        RabbitMqConfig.CATALOG_ADMIN_OPERATIONS.forEach((resource, operations) -> operations.forEach(operation -> catalog.add(
                CloudEvents.TYPE_PREFIX + "admin." + resource.toLowerCase(Locale.ROOT) + "." + operation.name().toLowerCase(Locale.ROOT))));
        assertEquals(catalog, covered);
    }

    @SuppressWarnings("unchecked")
    private static List<Example> examples() throws Exception {
        Map<String, Object> document = JsonSerialization.readValue(Files.readAllBytes(DOCUMENT), Map.class);
        List<Example> examples = new ArrayList<>();
        Map<String, Object> channels = (Map<String, Object>) document.get("channels");
        channels.forEach((channelName, channelValue) -> {
            Map<String, Object> channel = (Map<String, Object>) channelValue;
            Map<String, Object> messages = (Map<String, Object>) channel.get("messages");
            messages.values().forEach(messageValue -> {
                Map<String, Object> message = (Map<String, Object>) messageValue;
                for (Object exampleValue : (List<Object>) message.get("examples")) {
                    Map<String, Object> example = (Map<String, Object>) exampleValue;
                    examples.add(new Example(channelName, (String) channel.get("address"), (String) example.get("name"),
                            (Map<String, Object>) example.get("headers"), (Map<String, Object>) example.get("payload")));
                }
            });
        });
        return examples;
    }

    /** KK.EVENT.CLIENT.{realm}.SUCCESS.{clientId}.{eventType}: each parameter one topic word. */
    private static Pattern addressPattern(String address) {
        StringBuilder regex = new StringBuilder();
        for (String part : address.split("(?=\\{)|(?<=})")) {
            regex.append(part.startsWith("{") ? "[^.]+" : Pattern.quote(part));
        }
        return Pattern.compile(regex.toString());
    }

    private static String realm(Example example) {
        String source = (String) example.headers().get("cloudEvents_source");
        return source.substring(source.lastIndexOf('/') + 1);
    }

    /** The example's user event as Keycloak's EventBuilder sends it: with the IP, the session and details. */
    private static Event userEvent(Example example) {
        Map<String, Object> data = example.payload();
        Event event = new Event();
        event.setId((String) data.get("id"));
        event.setType(EventType.valueOf((String) data.get("type")));
        event.setRealmId((String) data.get("realmId"));
        event.setRealmName(realm(example));
        event.setClientId((String) data.get("clientId"));
        event.setUserId((String) data.get("userId"));
        event.setTime(((Number) data.get("time")).longValue());
        event.setSessionId("session-uuid");
        event.setIpAddress(IP);
        Map<String, String> details = new HashMap<>(Map.of("username", "ayse.yilmaz", "email", ADDRESS));
        if (data.get("credentialType") instanceof String credentialType) {
            // "other" stands for any type outside the list: here Keycloak's recovery codes.
            details.put("credential_type", "other".equals(credentialType) ? "recovery-authn-codes" : credentialType);
            details.put("credential_id", CREDENTIAL_ID);
            details.put("selected_credential_id", CREDENTIAL_ID);
            details.put("credential_user_label", DEVICE);
            details.put("public_key_credential_label", DEVICE);
        }
        if (event.getType().name().contains("FEDERATED_IDENTITY")) {
            details.put("identity_provider", IDENTITY_PROVIDER);
            details.put("identity_provider_username", ADDRESS);
        }
        event.setDetails(details);
        return event;
    }

    /**
     * The example's admin event as AdminEventBuilder sends it with admin event details on: the
     * representation, the author and (a user's and a membership's) username and e-mail address.
     */
    private static AdminEvent adminEvent(Example example) {
        Map<String, Object> data = example.payload();
        AdminEvent event = new AdminEvent();
        event.setId((String) data.get("id"));
        event.setRealmId((String) data.get("realmId"));
        event.setRealmName(realm(example));
        event.setResourceTypeAsString((String) data.get("resourceType"));
        event.setOperationType(OperationType.valueOf((String) data.get("operationType")));
        event.setResourcePath((String) data.get("resourcePath"));
        event.setTime(((Number) data.get("time")).longValue());
        event.setRepresentation("{\"username\":\"ayse.yilmaz\",\"email\":\"" + ADDRESS + "\"}");
        event.setDetails(Map.of("username", "ayse.yilmaz", "email", ADDRESS));
        AuthDetails author = new AuthDetails();
        author.setRealmId("master-uuid");
        author.setClientId("admin-cli");
        author.setUserId("admin-uuid");
        author.setIpAddress(IP);
        event.setAuthDetails(author);
        return event;
    }

    private static RabbitMqEventListenerProvider provider(List<Published> published,
            AtomicReference<KeycloakTransaction> afterCompletion) {
        KeycloakTransactionManager transactions = proxy(KeycloakTransactionManager.class, (method, args) -> switch (method) {
            case "enlistAfterCompletion" -> {
                afterCompletion.set((KeycloakTransaction) args[0]);
                yield null;
            }
            case "isActive" -> true;
            default -> null;
        });
        KeycloakContext context = proxy(KeycloakContext.class, (method, args) -> null);
        KeycloakSession session = proxy(KeycloakSession.class, (method, args) -> switch (method) {
            case "getTransactionManager" -> transactions;
            case "getContext" -> context;
            default -> null;
        });
        Map<String, String> config = new HashMap<>();
        config.put("exchange", "keycloak.events");
        // What the relay publishes: the message as the outbox table gives it back (OutboxSql keeps the
        // headers as JSON text and the body as it is).
        return new RabbitMqEventListenerProvider((writing, message) -> {
            OutboxMessage stored = new OutboxMessage(message.eventId(), message.routingKey(), message.time(),
                    OutboxMessage.headers(message.headersJson()), message.body());
            published.add(new Published(stored.routingKey(), stored.properties(),
                    new String(stored.bodyBytes(), StandardCharsets.UTF_8)));
        }, () -> { }, session, RabbitMqConfig.from(config::get));
    }

    @FunctionalInterface
    private interface Answer {
        Object answer(String method, Object[] args);
    }

    private static <T> T proxy(Class<T> type, Answer answer) {
        return type.cast(Proxy.newProxyInstance(
                AsyncApiContractTest.class.getClassLoader(),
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
