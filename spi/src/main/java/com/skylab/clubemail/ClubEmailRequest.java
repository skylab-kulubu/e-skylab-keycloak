package com.skylab.clubemail;

import com.fasterxml.jackson.databind.JsonNode;
import com.skylab.account.ClubEmail;
import org.keycloak.util.JsonSerialization;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.Iterator;
import java.util.regex.Pattern;

/**
 * The parameters of the sky-club-email endpoints, parsed strictly. Parsing never echoes a body or
 * an address: a malformed request is {@code invalid_request}, an address that is not a Club e-mail
 * ({@link ClubEmail#address}) is {@code invalid_address}.
 */
final class ClubEmailRequest {

    static final int MAX_BODY_BYTES = 1024;
    /** The longest address a removal names (RFC 5321's path limit); its value is compared, not validated. */
    static final int MAX_ADDRESS_LENGTH = 320;
    static final int DEFAULT_PAGE_SIZE = 100;
    static final int MAX_PAGE_SIZE = 500;
    /** The longest {@code sub} a list may start after (Keycloak's user id column). */
    static final int MAX_AFTER_LENGTH = 255;
    private static final String ADDRESS_FIELD = "address";
    private static final Pattern CONTROL = Pattern.compile("\\p{Cntrl}");
    private static final Pattern NUMBER = Pattern.compile("^[0-9]{1,7}$");

    private ClubEmailRequest() {
    }

    /**
     * A {@code PUT} body, read only after the caller is authorized and at most
     * {@value #MAX_BODY_BYTES} bytes of it (UTF-8): a longer one is {@code invalid_request} and the
     * rest is never read. The Content-Type is not looked at; the body must parse as the JSON object.
     */
    static String readBody(InputStream body) {
        if (body == null) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        final byte[] bytes;
        try {
            bytes = body.readNBytes(MAX_BODY_BYTES + 1);
        } catch (IOException exception) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        if (bytes.length > MAX_BODY_BYTES) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        return new String(bytes, StandardCharsets.UTF_8);
    }

    /** The Club e-mail of a {@code PUT} body, exactly {@code {"address": "<club e-mail>"}}, in its stored form. */
    static String putAddress(String body) {
        if (body == null || body.isBlank() || body.length() > MAX_BODY_BYTES) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        final JsonNode root;
        try {
            root = JsonSerialization.mapper.readTree(body);
        } catch (IOException | RuntimeException exception) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        if (root == null || !root.isObject()) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        for (Iterator<String> names = root.fieldNames(); names.hasNext(); ) {
            if (!ADDRESS_FIELD.equals(names.next())) {
                throw ClubEmailProblem.invalidRequest().exception();
            }
        }
        JsonNode node = root.get(ADDRESS_FIELD);
        if (node == null || !node.isTextual()) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        String address = ClubEmail.address(node.textValue());
        if (address == null) {
            throw ClubEmailProblem.invalidAddress().exception();
        }
        return address;
    }

    /** {@code ?check=true} makes a {@code PUT} a dry run; absent or {@code false} writes. */
    static boolean check(String value) {
        if (value == null || "false".equals(value)) {
            return false;
        }
        if ("true".equals(value)) {
            return true;
        }
        throw ClubEmailProblem.invalidRequest().exception();
    }

    /** The address a removal names: required, compared with the stored value ignoring case. */
    static String removalAddress(String value) {
        if (value == null || value.isBlank() || value.length() > MAX_ADDRESS_LENGTH || CONTROL.matcher(value).find()) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        return value.trim();
    }

    /** The {@code sub} a list page starts after (exclusive); absent, the first page. */
    static String after(String value) {
        if (value == null) {
            return "";
        }
        if (value.length() > MAX_AFTER_LENGTH || CONTROL.matcher(value).find()) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        return value;
    }

    static int max(String value) {
        return number(value, DEFAULT_PAGE_SIZE, 1, MAX_PAGE_SIZE);
    }

    private static int number(String value, int fallback, int min, int max) {
        if (value == null) {
            return fallback;
        }
        if (!NUMBER.matcher(value).matches()) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        int number = Integer.parseInt(value);
        if (number < min || number > max) {
            throw ClubEmailProblem.invalidRequest().exception();
        }
        return number;
    }
}
