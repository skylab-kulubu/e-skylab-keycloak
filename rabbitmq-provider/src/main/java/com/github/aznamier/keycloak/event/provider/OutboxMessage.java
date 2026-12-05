package com.github.aznamier.keycloak.event.provider;

import com.rabbitmq.client.AMQP;
import org.keycloak.util.JsonSerialization;

import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.Date;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * One event as the outbox keeps it and the relay publishes it: what the listener builds in the
 * Keycloak transaction ({@link RabbitMqEventListenerProvider}) and what the relay reads back from
 * the outbox table ({@link OutboxSql}). Only identifiers: the headers are the CloudEvents attributes
 * ({@link CloudEvents}), the body the identifiers-only JSON ({@link EventMessages}).
 *
 * @param eventId    Keycloak's id of the event: the message-id, cloudEvents_id and the body's id;
 *                   a consumer drops a repeat of it
 * @param routingKey Keycloak's routing key ({@code KK.EVENT.…})
 * @param time       the event's time in milliseconds, the AMQP timestamp; 0 when it has none
 * @param headers    the {@code cloudEvents_*} headers, in their order
 * @param body       the body, JSON
 */
record OutboxMessage(String eventId, String routingKey, long time, Map<String, Object> headers, String body) {

    static final String APP_ID = "Keycloak";
    static final String CONTENT_TYPE = "application/json";

    OutboxMessage {
        headers = Collections.unmodifiableMap(new LinkedHashMap<>(headers));
    }

    /**
     * A CloudEvent in the AMQP binding's binary mode: the CloudEvents attributes are the headers,
     * the content-type is the data's (datacontenttype). message-id is the event's id as well.
     */
    AMQP.BasicProperties properties() {
        return new AMQP.BasicProperties.Builder()
                .appId(APP_ID)
                .messageId(eventId)
                .timestamp(time > 0 ? new Date(time) : null)
                .contentType(CONTENT_TYPE)
                .deliveryMode(2)
                .headers(new LinkedHashMap<>(headers))
                .build();
    }

    byte[] bodyBytes() {
        return body.getBytes(StandardCharsets.UTF_8);
    }

    /** The headers as the outbox table keeps them: a JSON object of strings. */
    String headersJson() {
        try {
            return JsonSerialization.writeValueAsString(headers);
        } catch (IOException failure) {
            throw new UncheckedIOException(failure);
        }
    }

    /** The headers from {@link #headersJson}, in their order. */
    @SuppressWarnings("unchecked")
    static Map<String, Object> headers(String json) {
        try {
            return JsonSerialization.readValue(json, LinkedHashMap.class);
        } catch (IOException failure) {
            throw new UncheckedIOException(failure);
        }
    }
}
