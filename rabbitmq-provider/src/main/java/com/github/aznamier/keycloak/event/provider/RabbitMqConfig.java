package com.github.aznamier.keycloak.event.provider;

import org.jboss.logging.Logger;
import org.keycloak.Config.Scope;
import org.keycloak.events.Event;
import org.keycloak.events.EventType;
import org.keycloak.events.admin.AdminEvent;
import org.keycloak.events.admin.OperationType;
import org.keycloak.models.KeycloakSession;
import org.keycloak.util.JsonSerialization;

import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.function.UnaryOperator;
import java.util.regex.Pattern;

final class RabbitMqConfig {

    static final String ROUTING_KEY_PREFIX = "KK.EVENT";

    /**
     * The user events of the event catalog (ADR-0071): what core wakes its user sync for, and the
     * credential events, from which core tells the person that a password, an authenticator app
     * or a passkey of theirs changed. Keycloak sends each credential change twice, as
     * UPDATE_CREDENTIAL or REMOVE_CREDENTIAL and as its deprecated twin (UPDATE_PASSWORD,
     * UPDATE_TOTP, REMOVE_TOTP); the twin is not here, so one change is one event. The last two say
     * that a sign-in account of an identity provider was linked to an account that already existed
     * (a first sign-in that opens a new account is REGISTER alone) or removed by its owner; core
     * tells the person. No other type ever leaves Keycloak; KK_TO_RMQ_EVENT_TYPES can only narrow it.
     */
    static final Set<EventType> CATALOG_EVENT_TYPES = Collections.unmodifiableSet(new LinkedHashSet<>(List.of(
            EventType.REGISTER, EventType.UPDATE_EMAIL, EventType.UPDATE_PROFILE, EventType.DELETE_ACCOUNT,
            EventType.UPDATE_CREDENTIAL, EventType.REMOVE_CREDENTIAL,
            EventType.FEDERATED_IDENTITY_LINK, EventType.REMOVE_FEDERATED_IDENTITY)));

    /**
     * The admin events of the catalog: each resource type with its own operations. USER: every write
     * (ACTION, an action e-mail or a credential reset, is not one). GROUP: only DELETE, core's wake-up
     * for its group preferences (RabbitMQ events ticket 05); a GROUP CREATE or UPDATE (core writes
     * group attributes, roles and names itself) has no binding and would only fill unrouted.
     * GROUP_MEMBERSHIP: CREATE (a user joined a group) and DELETE (left it), the only two Keycloak
     * makes; the wake-up for a membership change (audit S3), its path users/<id>/groups/<id> the
     * only data. The group's representation (its name and path) stays in Keycloak.
     */
    static final Map<String, Set<OperationType>> CATALOG_ADMIN_OPERATIONS = adminCatalog();

    /** The catalog's admin resource types, which KK_TO_RMQ_ADMIN_RESOURCES narrows. */
    static final Set<String> CATALOG_ADMIN_RESOURCES = CATALOG_ADMIN_OPERATIONS.keySet();

    private static Map<String, Set<OperationType>> adminCatalog() {
        Map<String, Set<OperationType>> catalog = new LinkedHashMap<>();
        catalog.put("USER", Collections.unmodifiableSet(new LinkedHashSet<>(List.of(
                OperationType.CREATE, OperationType.UPDATE, OperationType.DELETE))));
        catalog.put("GROUP", Set.of(OperationType.DELETE));
        catalog.put("GROUP_MEMBERSHIP", Collections.unmodifiableSet(new LinkedHashSet<>(List.of(
                OperationType.CREATE, OperationType.DELETE))));
        return Collections.unmodifiableMap(catalog);
    }

    /** AMQP's ports (IANA). */
    static final int PLAIN_PORT = 5672;
    static final int TLS_PORT = 5671;

    private static final Logger LOG = Logger.getLogger(RabbitMqConfig.class);
    private static final Pattern SPECIAL_CHARACTERS = Pattern.compile("[^*#a-zA-Z0-9 _.-]");
    private static final Pattern SPACE = Pattern.compile(" ");
    private static final Pattern DOT = Pattern.compile("\\.");

    private String host;
    private int port;
    private String username;
    private String password;
    private String virtualHost;
    private boolean useTls;
    private String caCertFile;
    private String trustStore;
    private String trustStorePassword;
    private String keyStore;
    private String keyStorePassword;
    private String exchange;
    private Set<EventType> eventTypes;
    private Set<String> adminResources;

    /** The provider's settings: the SPI scope first, then the KK_TO_RMQ_* environment variables. */
    static RabbitMqConfig from(Scope scope) {
        return from(name -> {
            String configured = scope == null ? null : scope.get(name);
            return configured != null ? configured : System.getenv("KK_TO_RMQ_" + name.toUpperCase(Locale.ENGLISH));
        });
    }

    /**
     * The same from a lookup that answers null for a setting that is not set. A value that cannot be
     * used throws: Keycloak does not start with it (the factory's init).
     */
    static RabbitMqConfig from(UnaryOperator<String> lookup) {
        RabbitMqConfig config = new RabbitMqConfig();
        config.host = value(lookup, "url", "localhost");
        config.useTls = bool(value(blankIsUnset(lookup), "use_tls", "false"), "use_tls");
        // AMQP's ports (IANA): 5671 with TLS, 5672 without. A blank value is not set.
        config.port = parsePort(value(blankIsUnset(lookup), "port", Integer.toString(config.useTls ? TLS_PORT : PLAIN_PORT)));
        if (config.useTls && config.port == PLAIN_PORT) {
            throw new IllegalArgumentException("keycloak-to-rabbitmq: port (KK_TO_RMQ_PORT) " + PLAIN_PORT
                    + " is plain AMQP's; with use_tls=true leave it unset (" + TLS_PORT + ") or set the broker's TLS port");
        }
        config.username = value(lookup, "username", "guest");
        config.password = value(lookup, "password", "guest");
        config.virtualHost = value(lookup, "vhost", "/");
        config.caCertFile = value(lookup, "ca_cert_file", "");
        config.trustStore = value(lookup, "trust_store", "");
        config.trustStorePassword = value(lookup, "trust_store_pass", "");
        config.keyStore = value(lookup, "key_store", "");
        config.keyStorePassword = value(lookup, "key_store_pass", "");
        config.exchange = value(lookup, "exchange", "amq.topic");
        config.eventTypes = eventTypes(lookup.apply("event_types"));
        config.adminResources = adminResources(lookup.apply("admin_resources"));
        LOG.infof("keycloak-to-rabbitmq publishes user events %s and admin events %s",
                config.eventTypes, config.adminOperations());
        return config;
    }

    /**
     * KK_TO_RMQ_EVENT_TYPES: not set, the catalog; set, the comma-separated catalog types it names
     * (empty: none). A name outside the catalog is refused with an error line and never published.
     */
    static Set<EventType> eventTypes(String configured) {
        if (configured == null) {
            return CATALOG_EVENT_TYPES;
        }
        Set<EventType> types = new LinkedHashSet<>();
        for (String name : names(configured)) {
            EventType type = CATALOG_EVENT_TYPES.stream()
                    .filter(candidate -> candidate.name().equals(name))
                    .findFirst()
                    .orElse(null);
            if (type == null) {
                LOG.errorf("keycloak-to-rabbitmq ignores event type %s: it is not in the event catalog %s",
                        name, CATALOG_EVENT_TYPES);
            } else {
                types.add(type);
            }
        }
        return Collections.unmodifiableSet(types);
    }

    /** KK_TO_RMQ_ADMIN_RESOURCES, as {@link #eventTypes} for the catalog's admin resource types. */
    static Set<String> adminResources(String configured) {
        if (configured == null) {
            return CATALOG_ADMIN_RESOURCES;
        }
        Set<String> resources = new LinkedHashSet<>();
        for (String name : names(configured)) {
            if (CATALOG_ADMIN_RESOURCES.contains(name)) {
                resources.add(name);
            } else {
                LOG.errorf("keycloak-to-rabbitmq ignores admin resource type %s: it is not in the event catalog %s",
                        name, CATALOG_ADMIN_RESOURCES);
            }
        }
        return Collections.unmodifiableSet(resources);
    }

    private static Set<String> names(String configured) {
        Set<String> names = new LinkedHashSet<>();
        for (String part : configured.split(",")) {
            String name = part.trim().toUpperCase(Locale.ROOT);
            if (!name.isEmpty()) {
                names.add(name);
            }
        }
        return names;
    }

    /** A successful user event of a selected type. An error has its own type (REGISTER_ERROR). */
    boolean publishes(Event event) {
        return event.getType() != null && event.getError() == null && eventTypes.contains(event.getType());
    }

    /** A successful admin event of a selected resource type with one of that type's catalog operations. */
    boolean publishes(AdminEvent event) {
        String resource = event.getResourceTypeAsString();
        return event.getError() == null
                && resource != null
                && adminResources.contains(resource)
                && CATALOG_ADMIN_OPERATIONS.get(resource).contains(event.getOperationType());
    }

    /** The selected admin resource types with their operations, for the start-up line. */
    Map<String, Set<OperationType>> adminOperations() {
        Map<String, Set<OperationType>> operations = new LinkedHashMap<>();
        CATALOG_ADMIN_OPERATIONS.forEach((resource, types) -> {
            if (adminResources.contains(resource)) {
                operations.put(resource, types);
            }
        });
        return operations;
    }

    /** The realm's name: the event's, else the session's realm, else the realm's id. */
    static String realmName(AdminEvent event, KeycloakSession session) {
        String realm = event.getRealmName();
        if (realm == null) {
            realm = session.getContext().getRealm() == null
                    ? event.getRealmId()
                    : session.getContext().getRealm().getName();
        }
        return realm;
    }

    /** The realm's name: the event's, else the name of the realm with the event's realm id. */
    static String realmName(Event event, KeycloakSession session) {
        return event.getRealmName() != null
                ? event.getRealmName()
                : session.realms().getRealm(event.getRealmId()).getName();
    }

    static String routingKey(AdminEvent event, KeycloakSession session) {
        return normalize(ROUTING_KEY_PREFIX
                + ".ADMIN."
                + withoutDots(realmName(event, session))
                + "."
                + (event.getError() == null ? "SUCCESS" : "ERROR")
                + "."
                + event.getResourceTypeAsString()
                + "."
                + event.getOperationType());
    }

    static String routingKey(Event event, KeycloakSession session) {
        return normalize(ROUTING_KEY_PREFIX
                + ".CLIENT."
                + withoutDots(realmName(event, session))
                + "."
                + (event.getError() == null ? "SUCCESS" : "ERROR")
                + "."
                + withoutDots(event.getClientId())
                + "."
                + event.getType());
    }

    static String normalize(CharSequence value) {
        return SPACE.matcher(SPECIAL_CHARACTERS.matcher(value).replaceAll(""))
                .replaceAll("_");
    }

    static String withoutDots(String value) {
        return value == null ? "UNKNOWN" : DOT.matcher(value).replaceAll("");
    }

    static String json(Object value) {
        try {
            return JsonSerialization.writeValueAsString(value);
        } catch (Exception exception) {
            LOG.error("Could not serialize Keycloak event", exception);
            return "{\"error\":\"unparseable\"}";
        }
    }

    private static String value(UnaryOperator<String> lookup, String name, String fallback) {
        String configured = lookup.apply(name);
        String result = configured == null ? fallback : configured;
        if (!name.contains("password") && !name.endsWith("_pass")) {
            LOG.infof("keycloak-to-rabbitmq configuration: %s=%s", name, result);
        }
        return result;
    }

    private static UnaryOperator<String> blankIsUnset(UnaryOperator<String> lookup) {
        return name -> {
            String configured = lookup.apply(name);
            return configured == null || configured.isBlank() ? null : configured.trim();
        };
    }

    /** true or false and nothing else (Boolean.parseBoolean would read any typo as false). */
    private static boolean bool(String value, String name) {
        return switch (value) {
            case "true" -> true;
            case "false" -> false;
            default -> throw new IllegalArgumentException("keycloak-to-rabbitmq: " + name + " (KK_TO_RMQ_"
                    + name.toUpperCase(Locale.ENGLISH) + ") must be true or false");
        };
    }

    private static int parsePort(String value) {
        int port = Integer.parseInt(value);
        if (port < 1 || port > 65535) {
            throw new IllegalArgumentException("RabbitMQ port is outside 1-65535");
        }
        return port;
    }

    String host() {
        return host;
    }

    int port() {
        return port;
    }

    String username() {
        return username;
    }

    String password() {
        return password;
    }

    String virtualHost() {
        return virtualHost;
    }

    boolean useTls() {
        return useTls;
    }

    /** KK_TO_RMQ_CA_CERT_FILE: a PEM file of one or more CA certificates; when set, trust_store is not used. */
    String caCertFile() {
        return caCertFile;
    }

    String trustStore() {
        return trustStore;
    }

    String trustStorePassword() {
        return trustStorePassword;
    }

    String keyStore() {
        return keyStore;
    }

    String keyStorePassword() {
        return keyStorePassword;
    }

    String exchange() {
        return exchange;
    }

    Set<EventType> eventTypes() {
        return eventTypes;
    }

    Set<String> adminResources() {
        return adminResources;
    }
}
