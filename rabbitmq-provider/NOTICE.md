# Upstream provenance

This module is derived from
[`aznamier/keycloak-event-listener-rabbitmq`](https://github.com/aznamier/keycloak-event-listener-rabbitmq)
at commit `2f9fdbaa7bed27aecdd4d305c57f33e2d357a61c` (Apache-2.0).

SKY LAB changes pin Keycloak 26.7.4 and Java 21, update the RabbitMQ Java
client, avoid sharing a `Channel` between Keycloak sessions, make shutdown
null-safe and add compatibility tests.

3.2.0 (RabbitMQ R07, ADR-0071 decision 8) publishes only the event catalog
(`KK_TO_RMQ_EVENT_TYPES`, `KK_TO_RMQ_ADMIN_RESOURCES`), successful events only,
with a body of identifiers: no IP address, session, details, admin
representation or admin author, no Java type header. The AMQP `message-id` is
Keycloak's event id. See `docs/keycloak-events-to-rabbitmq.md`.

3.3.0 publishes from one background thread through a bounded queue (1000
events) on one connection and channel, so a Keycloak request never waits for
the broker. A full queue, a blocked broker (connection.blocked) or a missing
connection drops the event with a WARN line and a count. Short connection,
handshake and channel RPC timeouts, no automatic recovery (the publisher
reconnects itself, not sooner than every 5 s), and a 2 s drain when Keycloak
stops.

3.4.0 (ADR-0071, 2026-12-04 addendum) publishes every message as a CloudEvent
1.0 in the binary content mode of the CloudEvents AMQP binding: the body is
unchanged (the event's data), the AMQP content-type is its `datacontenttype`
and the attributes are `cloudEvents_*` headers (`specversion`, `id`, `source`
= the realm's issuer, a reverse-DNS `type` under `com.yildizskylab.keycloak.`,
`time`, `subject`, `dataschema`). The contract is `asyncapi.json`. The AMQP
content-encoding (a content coding such as gzip, not a charset) is no longer
set.

3.4.0 also counts every dropped event by reason on Keycloak's metrics
(Micrometer, management interface `/metrics`):
`keycloak_to_rabbitmq_events_dropped_total{reason}`,
`keycloak_to_rabbitmq_events_published_total`,
`keycloak_to_rabbitmq_queued_events` and `keycloak_to_rabbitmq_blocked`.

3.5.0 (ADR-0071 TLS addendum) trusts the broker by a PEM file of one or more
CA certificates (`KK_TO_RMQ_CA_CERT_FILE`, an in-memory trust store without a
password; the JKS `KK_TO_RMQ_TRUST_STORE` is used only when it is not set),
always verifies the server name (`KK_TO_RMQ_URL` against the certificate's
subject alternative names), offers TLS 1.3 and 1.2 only and defaults the port
to 5671 when TLS is on. Settings that cannot be used (TLS files that cannot be
read, `use_tls` other than true or false, TLS on plain AMQP's port 5672) stop
Keycloak at start-up; a broker that cannot be reached does not. The publisher
connects at start-up in the background and logs the outcome (INFO, or WARN
with the failure's short cause chain), and Keycloak's metrics gain
`keycloak_to_rabbitmq_connected` and
`keycloak_to_rabbitmq_connect_failures_total`. The event contract
(`asyncapi.json`) is unchanged.
