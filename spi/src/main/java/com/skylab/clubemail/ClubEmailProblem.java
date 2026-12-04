package com.skylab.clubemail;

import com.fasterxml.jackson.databind.node.ObjectNode;
import jakarta.ws.rs.core.HttpHeaders;
import jakarta.ws.rs.core.Response;
import org.keycloak.util.JsonSerialization;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * An RFC 7807 problem of the sky-club-email endpoints: a stable English {@code code} SkyMail
 * branches on and a Turkish {@code detail} for its operators. It never carries an address, a token
 * or a request body.
 */
record ClubEmailProblem(int status, String code, String title, String detail, Map<String, String> headers) {

    static final String MEDIA_TYPE = "application/problem+json";
    static final String TYPE_PREFIX = "tag:yildizskylab.com,2026:sky-club-email:";
    /** The ownership lock waits at most 5 seconds; a retry after as long finds it free or fails the same way. */
    static final int OWNERSHIP_RETRY_AFTER_SECONDS = 5;

    ClubEmailProblem {
        headers = Map.copyOf(headers);
    }

    ClubEmailProblem(int status, String code, String title, String detail) {
        this(status, code, title, detail, Map.of());
    }

    ClubEmailProblem withHeader(String name, String value) {
        Map<String, String> next = new LinkedHashMap<>(headers);
        next.put(name, value);
        return new ClubEmailProblem(status, code, title, detail, next);
    }

    Raised exception() {
        return new Raised(this);
    }

    /** The {@code application/problem+json} document. */
    String body() {
        ObjectNode body = JsonSerialization.mapper.createObjectNode();
        body.put("type", TYPE_PREFIX + code);
        body.put("title", title);
        body.put("status", status);
        body.put("detail", detail);
        body.put("code", code);
        return body.toString();
    }

    Response toResponse() {
        Response.ResponseBuilder builder = Response.status(status)
                .type(MEDIA_TYPE)
                .header(HttpHeaders.CACHE_CONTROL, "no-store")
                .entity(body());
        headers.forEach(builder::header);
        return builder.build();
    }

    /** No bearer token, or one Keycloak cannot verify (expired, revoked, a disabled client). */
    static ClubEmailProblem invalidToken(String realmName) {
        return new ClubEmailProblem(401, "invalid_token", "Unauthorized",
                "Bu istek için geçerli bir servis hesabı token'ı gerekiyor.")
                .withHeader("WWW-Authenticate", "Bearer realm=\"" + realmName + "\", error=\"invalid_token\"");
    }

    /** Every verified caller who is not admitted gets exactly this body. */
    static ClubEmailProblem forbidden() {
        return new ClubEmailProblem(403, "forbidden", "Forbidden",
                "Bu uç yalnız SkyMail'in servis hesabına, club-email:write uygulama izniyle açıktır.");
    }

    static ClubEmailProblem invalidRequest() {
        return new ClubEmailProblem(400, "invalid_request", "Invalid request", "İstek geçersiz.");
    }

    static ClubEmailProblem userNotFound() {
        return new ClubEmailProblem(404, "user_not_found", "User not found", "Bu hesap bulunamadı.");
    }

    static ClubEmailProblem invalidAddress() {
        return new ClubEmailProblem(422, "invalid_address", "Invalid club address",
                "Adres kulübün alan adında, küçük harfli ASCII bir e-posta adresi olmalıdır.");
    }

    static ClubEmailProblem addressTaken() {
        return new ClubEmailProblem(409, "address_taken", "Address taken",
                "Bu adres başka bir hesapta (kullanıcı adı, birincil, okul, kişisel ya da kulüp e-postası).");
    }

    static ClubEmailProblem addressIsPrimary() {
        return new ClubEmailProblem(409, "address_is_primary", "Address is the primary e-mail",
                "Bu adres kişinin birincil e-postası; kulüp e-postası olarak yazılamaz.");
    }

    static ClubEmailProblem addressIsPersonal() {
        return new ClubEmailProblem(409, "address_is_personal", "Address is the personal e-mail",
                "Bu adres kişinin kişisel e-postası; kulüp e-postası olarak yazılamaz.");
    }

    static ClubEmailProblem clubEmailChanged() {
        return new ClubEmailProblem(409, "club_email_changed", "Club e-mail changed",
                "Hesaptaki kulüp e-postası başka bir değer; silinmedi.");
    }

    static ClubEmailProblem rateLimited(int retryAfterSeconds) {
        return new ClubEmailProblem(429, "rate_limited", "Too many requests",
                "Çok fazla istek yapıldı. Lütfen daha sonra tekrar dene.")
                .withHeader("Retry-After", String.valueOf(retryAfterSeconds));
    }

    /** The e-mail ownership lock or check could not run (a lock wait timed out, the database failed). */
    static ClubEmailProblem ownershipUnavailable() {
        return new ClubEmailProblem(503, "ownership_unavailable", "Ownership check unavailable",
                "E-posta sahipliği şu an denetlenemiyor; hiçbir şey yazılmadı. Biraz sonra yeniden dene.")
                .withHeader("Retry-After", String.valueOf(OWNERSHIP_RETRY_AFTER_SECONDS));
    }

    static ClubEmailProblem internalError() {
        return new ClubEmailProblem(500, "internal_error", "Internal error",
                "Beklenmeyen bir hata oluştu. Lütfen daha sonra tekrar dene.");
    }

    /**
     * Carries a problem out of a guard or a validation step; the endpoint turns it into its
     * response, so Keycloak's error mapper never sees it.
     */
    static final class Raised extends RuntimeException {

        private final transient ClubEmailProblem problem;

        Raised(ClubEmailProblem problem) {
            super(problem.code(), null, false, false);
            this.problem = problem;
        }

        ClubEmailProblem problem() {
            return problem;
        }
    }
}
