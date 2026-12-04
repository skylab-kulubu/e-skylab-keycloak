package com.github.aznamier.keycloak.event.provider;

import org.keycloak.events.Event;
import org.keycloak.events.admin.AdminEvent;

import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;

/**
 * The CloudEvents 1.0 attributes of a message, in the binary content mode of the CloudEvents AMQP
 * binding (ADR-0071, 2026-12-04 addendum): the body stays the event's data ({@link EventMessages}),
 * {@code datacontenttype} is the AMQP content-type ({@code application/json}) and every other
 * attribute is an application header named {@code cloudEvents_<attribute>}, a string in its
 * canonical form. RabbitMQ 4 hands AMQP 0-9-1 headers to an AMQP 1.0 consumer as
 * application-properties, which is where the binding puts them.
 *
 * <ul>
 *   <li>{@code source}: the realm's issuer, {@code https://e.yildizskylab.com/realms/<realm>} (the
 *       {@code iss} of the realm's tokens; one Keycloak serves both realms).</li>
 *   <li>{@code type}: reverse-DNS, {@code com.yildizskylab.keycloak.<event type>} for a user event,
 *       {@code com.yildizskylab.keycloak.admin.<resource>.<operation>} for an admin event, lower
 *       case.</li>
 *   <li>{@code subject}: {@code users/<id>} for a user event, the resource path for an admin
 *       event.</li>
 *   <li>{@code dataschema}: the schema of the body, versioned by its last number.</li>
 * </ul>
 *
 * The contract, with an example of every message, is {@code asyncapi.json} in this module.
 */
final class CloudEvents {

    static final String PREFIX = "cloudEvents_";
    static final String SPEC_VERSION = "1.0";
    static final String ISSUER_BASE = "https://e.yildizskylab.com/realms/";
    static final String TYPE_PREFIX = "com.yildizskylab.keycloak.";
    static final String USER_EVENT_SCHEMA = "tag:yildizskylab.com,2026:schema:keycloak.user-event:1";
    static final String ADMIN_EVENT_SCHEMA = "tag:yildizskylab.com,2026:schema:keycloak.admin-event:1";

    private CloudEvents() {
    }

    static Map<String, Object> user(Event event, String id, String realmName) {
        String type = event.getType() == null ? null : event.getType().name().toLowerCase(Locale.ROOT);
        String subject = event.getUserId() == null ? null : "users/" + event.getUserId();
        return headers(id, realmName, type, event.getTime(), subject, USER_EVENT_SCHEMA);
    }

    static Map<String, Object> admin(AdminEvent event, String id, String realmName) {
        String resource = event.getResourceTypeAsString();
        String operation = event.getOperationType() == null ? null : event.getOperationType().name();
        String type = resource == null || operation == null ? null
                : "admin." + resource.toLowerCase(Locale.ROOT) + "." + operation.toLowerCase(Locale.ROOT);
        return headers(id, realmName, type, event.getTime(), event.getResourcePath(), ADMIN_EVENT_SCHEMA);
    }

    private static Map<String, Object> headers(String id, String realmName, String type, long time, String subject,
            String schema) {
        Map<String, Object> headers = new LinkedHashMap<>();
        headers.put(PREFIX + "specversion", SPEC_VERSION);
        headers.put(PREFIX + "id", id);
        headers.put(PREFIX + "source", source(realmName));
        headers.put(PREFIX + "type", TYPE_PREFIX + type);
        if (time > 0) {
            headers.put(PREFIX + "time", Instant.ofEpochMilli(time).toString());
        }
        if (subject != null && !subject.isBlank()) {
            headers.put(PREFIX + "subject", subject);
        }
        headers.put(PREFIX + "dataschema", schema);
        return headers;
    }

    /** The realm's issuer; a realm name is percent-encoded as one path segment (RFC 3986). */
    static String source(String realmName) {
        String name = realmName == null || realmName.isBlank() ? "UNKNOWN" : realmName;
        StringBuilder path = new StringBuilder(ISSUER_BASE);
        for (byte b : name.getBytes(StandardCharsets.UTF_8)) {
            int c = b & 0xff;
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
                    || c == '-' || c == '.' || c == '_' || c == '~') {
                path.append((char) c);
            } else {
                path.append('%').append(String.format(Locale.ROOT, "%02X", c));
            }
        }
        return path.toString();
    }
}
