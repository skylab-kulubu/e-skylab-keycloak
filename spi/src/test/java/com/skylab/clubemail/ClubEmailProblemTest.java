package com.skylab.clubemail;

import com.fasterxml.jackson.databind.JsonNode;
import org.junit.jupiter.api.Test;
import org.keycloak.util.JsonSerialization;

import java.util.List;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

class ClubEmailProblemTest {

    @Test
    void aProblemIsAnRfc7807DocumentWithAStableCode() throws Exception {
        ClubEmailProblem problem = ClubEmailProblem.addressTaken();
        JsonNode body = JsonSerialization.mapper.readTree(problem.body());

        assertEquals("tag:yildizskylab.com,2026:sky-club-email:address_taken", body.get("type").textValue());
        assertEquals("address_taken", body.get("code").textValue());
        assertEquals(409, body.get("status").intValue());
        assertEquals(5, body.size(), "nothing else leaks into the document");
        assertEquals("application/problem+json", ClubEmailProblem.MEDIA_TYPE);
    }

    @Test
    void theContractCodesAndStatusesAreStable() {
        Map<ClubEmailProblem, Integer> expected = Map.of(
                ClubEmailProblem.forbidden(), 403,
                ClubEmailProblem.invalidRequest(), 400,
                ClubEmailProblem.userNotFound(), 404,
                ClubEmailProblem.invalidAddress(), 422,
                ClubEmailProblem.addressTaken(), 409,
                ClubEmailProblem.addressIsPrimary(), 409,
                ClubEmailProblem.addressIsPersonal(), 409,
                ClubEmailProblem.clubEmailChanged(), 409,
                ClubEmailProblem.ownershipUnavailable(), 503);
        expected.forEach((problem, status) -> assertEquals(status, problem.status(), problem.code()));
        assertEquals(List.of("forbidden", "invalid_request", "user_not_found", "invalid_address", "address_taken",
                        "address_is_primary", "address_is_personal", "club_email_changed", "internal_error"),
                List.of(ClubEmailProblem.forbidden().code(), ClubEmailProblem.invalidRequest().code(),
                        ClubEmailProblem.userNotFound().code(), ClubEmailProblem.invalidAddress().code(),
                        ClubEmailProblem.addressTaken().code(), ClubEmailProblem.addressIsPrimary().code(),
                        ClubEmailProblem.addressIsPersonal().code(), ClubEmailProblem.clubEmailChanged().code(),
                        ClubEmailProblem.internalError().code()));

        ClubEmailProblem unauthorized = ClubEmailProblem.invalidToken("e-skylab");
        assertEquals(401, unauthorized.status());
        assertEquals("invalid_token", unauthorized.code());
        assertEquals("Bearer realm=\"e-skylab\", error=\"invalid_token\"", unauthorized.headers().get("WWW-Authenticate"));

        ClubEmailProblem busy = ClubEmailProblem.ownershipUnavailable();
        assertEquals("ownership_unavailable", busy.code());
        assertEquals("5", busy.headers().get("Retry-After"));
        assertEquals(500, ClubEmailProblem.internalError().status());

        ClubEmailProblem limited = ClubEmailProblem.rateLimited(42);
        assertEquals(429, limited.status());
        assertEquals("rate_limited", limited.code());
        assertEquals("42", limited.headers().get("Retry-After"));
    }

    @Test
    void everyEntryHasATitleAndATurkishDetailWithoutAnAddress() {
        for (ClubEmailProblem problem : List.of(
                ClubEmailProblem.invalidToken("r"), ClubEmailProblem.forbidden(), ClubEmailProblem.invalidRequest(),
                ClubEmailProblem.userNotFound(), ClubEmailProblem.invalidAddress(), ClubEmailProblem.addressTaken(),
                ClubEmailProblem.addressIsPrimary(), ClubEmailProblem.addressIsPersonal(),
                ClubEmailProblem.clubEmailChanged(), ClubEmailProblem.rateLimited(1),
                ClubEmailProblem.ownershipUnavailable(), ClubEmailProblem.internalError())) {
            assertTrue(problem.code().matches("^[a-z_]+$"), problem.code());
            assertFalse(problem.title().isBlank(), problem.code());
            assertFalse(problem.detail().isBlank(), problem.code());
            assertFalse(problem.body().contains("@"), problem.code());
        }
    }
}
