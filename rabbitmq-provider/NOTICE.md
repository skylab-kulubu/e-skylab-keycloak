# Upstream provenance

This module is derived from
[`aznamier/keycloak-event-listener-rabbitmq`](https://github.com/aznamier/keycloak-event-listener-rabbitmq)
at commit `2f9fdbaa7bed27aecdd4d305c57f33e2d357a61c` (Apache-2.0).

SKY LAB changes pin Keycloak 26.8.3 and Java 21, update the RabbitMQ Java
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

3.6.0 (ADR-0071, deviation 4 closed) replaces the in-memory queue with a
transactional outbox. The listener writes each catalog event to the
`SKY_EVENT_OUTBOX` table with one INSERT on the JDBC connection of the
Keycloak transaction that made the event (a `JpaEntityProvider` applies the
table's Liquibase changelog; there is no entity class); a write that fails
rolls the transaction back. A relay thread takes the due rows
(`FOR UPDATE SKIP LOCKED`), publishes them on a confirm channel with
`mandatory` set and, in the same database transaction, deletes the rows the
broker confirmed and puts the others off (1 s doubling to 5 minutes). A row
is never given up: it stays until the broker confirms it. Keycloak's metrics
gain the `skylab_outbox_*` families (`outbox="sky_event_outbox"`; no
`skylab_outbox_given_up_total`), `keycloak_to_rabbitmq_publish_failures_total{reason}`
and `keycloak_to_rabbitmq_outbox_write_failures_total`;
`keycloak_to_rabbitmq_events_dropped_total` and
`keycloak_to_rabbitmq_queued_events` are gone.

3.6.1 fails the request when the outbox write fails. Keycloak's event builders
catch what a listener throws and a rollback-only transaction is rolled back
silently at the end of the request, so 3.6.0 could answer 2xx for a change it
had rolled back. The writer now enlists a prepare transaction whose commit
throws (once per session): Keycloak rolls every main transaction back and the
request ends in a server error. The relay thread no longer ends on an `Error`
(counted in `keycloak_to_rabbitmq_relay_errors_total`;
`keycloak_to_rabbitmq_relay_running` is 1 while it runs), and a channel whose
`confirm.select` fails is closed. The event contract (`asyncapi.json`) is
unchanged.

3.7.0 adds Keycloak's `UPDATE_CREDENTIAL` and `REMOVE_CREDENTIAL` to the
catalog, so that core can tell a person that a password, an authenticator app
or a passkey of theirs changed. Their body has one more field,
`credentialType` (`password`, `otp`, `webauthn-passwordless`, `webauthn`, any
other `other`); the credential's id, its label and the device are not sent.
The deprecated twins (`UPDATE_PASSWORD`, `UPDATE_TOTP`, `REMOVE_TOTP`) and
refused tries are not published.

3.8.0 adds Keycloak's `FEDERATED_IDENTITY_LINK` and `REMOVE_FEDERATED_IDENTITY`
to the catalog, so that core can tell a person that a sign-in account of an
identity provider was linked to their account or removed from it. Their body is
the usual identifiers; the provider and the account's username are not sent.
