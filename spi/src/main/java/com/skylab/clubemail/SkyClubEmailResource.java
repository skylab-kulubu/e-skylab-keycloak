package com.skylab.clubemail;

import com.fasterxml.jackson.databind.node.ArrayNode;
import com.skylab.account.RateLimiter;
import jakarta.ws.rs.DELETE;
import jakarta.ws.rs.GET;
import jakarta.ws.rs.NotAuthorizedException;
import jakarta.ws.rs.PUT;
import jakarta.ws.rs.Path;
import jakarta.ws.rs.PathParam;
import jakarta.ws.rs.Produces;
import jakarta.ws.rs.QueryParam;
import jakarta.ws.rs.core.HttpHeaders;
import jakarta.ws.rs.core.MediaType;
import jakarta.ws.rs.core.Response;
import org.jboss.logging.Logger;
import org.keycloak.models.ClientModel;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.RealmModel;
import org.keycloak.services.managers.AppAuthManager;
import org.keycloak.services.managers.AuthenticationManager;
import org.keycloak.util.JsonSerialization;

import java.io.InputStream;
import java.util.Locale;
import java.util.function.Supplier;
import java.util.regex.Pattern;

/**
 * {@code /realms/{realm}/sky-club-email/v1}: SkyMail keeps the Club e-mail of an account equal to
 * the active Club address it gave (e-skylab ADR-0100's addendum of 2026-12-03). An Application
 * permission (ADR 0101): only the configured client's service account with its client role
 * {@value ClubEmailGuard#ROLE} ({@link ClubEmailGuard}); every other verified caller gets the same
 * 403, and every request without a verifiable token gets 401, whatever its Content-Type and body:
 * a {@code PUT} body is read only after the caller is authorized, and at most 1 KiB of it.
 * <ul>
 *   <li>{@code PUT v1/users/{sub}} {@code {"address": "<club e-mail>"}}: 204 when written or already
 *   equal, over a different earlier value; {@code ?check=true} runs the same checks and writes
 *   nothing. 404 {@code user_not_found} (nobody, or a service account), 422 {@code invalid_address},
 *   409 {@code address_taken} (another account holds it in one of the five ownership slots), 409
 *   {@code address_is_primary} / {@code address_is_personal} (the person's own Primary or Personal
 *   e-mail), 503 {@code ownership_unavailable} (the ownership lock could not be taken; Retry-After).</li>
 *   <li>{@code DELETE v1/users/{sub}?address=…}: 204 when removed, already absent, or nobody; 409
 *   {@code club_email_changed} when the account holds another value, which stays.</li>
 *   <li>{@code GET v1/users?after=&max=}: {@code [{"sub", "address"}]}, the holders of the next
 *   {@code max} accounts after {@code after} by {@code sub} (keyset); an empty page is the end.</li>
 * </ul>
 *
 * <p>It does not go through sky-account's User Profile guard ({@code UserProfileGuard}): a realm
 * whose User Profile lets people edit {@code clubEmail} still takes SkyMail's writes, which restore
 * and release the values; the pause there is for the person-facing mutations. Logs name the
 * {@code sub} and the result, never an address.
 */
public final class SkyClubEmailResource {

    /** Per caller client: far above SkyMail's worker and its nightly reconciliation. */
    static final RateLimiter.Limit LIMIT = new RateLimiter.Limit("sky-club-email", 600, 60);

    private static final Logger LOG = Logger.getLogger(SkyClubEmailResource.class);
    /** A {@code sub} as it may appear in a log line. */
    private static final Pattern LOGGABLE_SUB = Pattern.compile("^[A-Za-z0-9-]{1,64}$");

    private final KeycloakSession session;
    private final RealmModel realm;
    private final String clientId;

    SkyClubEmailResource(KeycloakSession session, String clientId) {
        this.session = session;
        this.realm = session.getContext().getRealm();
        this.clientId = clientId;
    }

    @PUT
    @Path("v1/users/{sub}")
    public Response put(@PathParam("sub") String sub, @QueryParam("check") String check, InputStream body) {
        return execute("put", sub, () -> {
            authorize();
            boolean dryRun = ClubEmailRequest.check(check);
            String address = ClubEmailRequest.putAddress(ClubEmailRequest.readBody(body));
            ClubEmailAccounts.Written written = accounts().put(sub, address, dryRun);
            LOG.infof("sky-club-email: put %s %s", loggable(sub), written.name().toLowerCase(Locale.ROOT));
            return noContent();
        });
    }

    @DELETE
    @Path("v1/users/{sub}")
    public Response remove(@PathParam("sub") String sub, @QueryParam("address") String address) {
        return execute("delete", sub, () -> {
            authorize();
            String named = ClubEmailRequest.removalAddress(address);
            ClubEmailAccounts.Removed removed = accounts().remove(sub, named);
            LOG.infof("sky-club-email: delete %s %s", loggable(sub), removed.name().toLowerCase(Locale.ROOT));
            return noContent();
        });
    }

    @GET
    @Path("v1/users")
    @Produces({MediaType.APPLICATION_JSON, ClubEmailProblem.MEDIA_TYPE})
    public Response list(@QueryParam("after") String after, @QueryParam("max") String max) {
        return execute("list", null, () -> {
            authorize();
            String start = ClubEmailRequest.after(after);
            int size = ClubEmailRequest.max(max);
            ArrayNode holders = JsonSerialization.mapper.createArrayNode();
            for (ClubEmailAccounts.Holder holder : accounts().list(start, size)) {
                holders.addObject().put("sub", holder.sub()).put("address", holder.address());
            }
            return Response.ok(holders.toString(), MediaType.APPLICATION_JSON_TYPE)
                    .header(HttpHeaders.CACHE_CONTROL, "no-store")
                    .build();
        });
    }

    private ClubEmailAccounts accounts() {
        return new ClubEmailAccounts(session, realm);
    }

    /**
     * Keycloak's own bearer verification, then the Application permission and the caller client's
     * request budget. An unverifiable token is 401; every verified caller not admitted gets one 403.
     */
    private void authorize() {
        String authorization = session.getContext().getRequestHeaders().getHeaderString(HttpHeaders.AUTHORIZATION);
        if (authorization == null || authorization.isBlank()) {
            throw ClubEmailProblem.invalidToken(realm.getName()).exception();
        }
        final AuthenticationManager.AuthResult result;
        try {
            result = new AppAuthManager.BearerTokenAuthenticator(session).authenticate();
        } catch (NotAuthorizedException exception) {
            throw ClubEmailProblem.invalidToken(realm.getName()).exception();
        }
        if (result == null) {
            throw ClubEmailProblem.invalidToken(realm.getName()).exception();
        }
        ClientModel client = realm.getClientByClientId(clientId);
        String rejection = ClubEmailGuard.rejectionReason(result.token(), result.user(), client);
        if (rejection != null) {
            LOG.debugf("sky-club-email refused a bearer token: %s", rejection);
            throw ClubEmailProblem.forbidden().exception();
        }
        int retryAfter = new RateLimiter(session.singleUseObjects()).claim(LIMIT, "client:" + client.getId());
        if (retryAfter > 0) {
            throw ClubEmailProblem.rateLimited(retryAfter).exception();
        }
    }

    private static Response noContent() {
        return Response.noContent()
                .header(HttpHeaders.CACHE_CONTROL, "no-store")
                .build();
    }

    private static String loggable(String sub) {
        return sub != null && LOGGABLE_SUB.matcher(sub).matches() ? sub : "-";
    }

    /**
     * Runs an endpoint: a problem becomes its response (a refusal of a write is logged with the
     * {@code sub}); anything else is a 500 with rollback.
     */
    private Response execute(String action, String sub, Supplier<Response> endpoint) {
        try {
            return endpoint.get();
        } catch (ClubEmailProblem.Raised raised) {
            ClubEmailProblem problem = raised.problem();
            if (problem.status() >= 500) {
                session.getTransactionManager().setRollbackOnly();
            }
            if (sub != null && problem.status() != 401 && problem.status() != 403 && problem.status() != 429) {
                LOG.infof("sky-club-email: %s %s refused %s", action, loggable(sub), problem.code());
            }
            return problem.toResponse();
        } catch (RuntimeException exception) {
            LOG.error("sky-club-email request failed", exception);
            session.getTransactionManager().setRollbackOnly();
            return ClubEmailProblem.internalError().toResponse();
        }
    }
}
