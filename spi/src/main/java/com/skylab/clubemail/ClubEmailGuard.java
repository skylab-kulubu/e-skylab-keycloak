package com.skylab.clubemail;

import org.keycloak.models.ClientModel;
import org.keycloak.models.RoleModel;
import org.keycloak.models.UserModel;
import org.keycloak.representations.AccessToken;

import java.util.Objects;
import java.util.Set;

/**
 * Who may call sky-club-email, after Keycloak's own bearer verification (signature, expiry,
 * revocation, an enabled client and user): an Application permission (e-skylab ADR 0101, CONTEXT
 * "Application permission"). The token must be a client-credentials token of the configured client
 * (default {@code skymail-service}): {@code azp} names it, {@code client_id} equals {@code azp}, and
 * the token's user is that client's own service account. Its {@code resource_access} must carry the
 * client role {@value #ROLE} of that client, and the service account must still hold it, so taking
 * the role away ends access at once rather than at the token's expiry. A person's token is refused
 * whatever it carries.
 */
final class ClubEmailGuard {

    /** The Application permission: a client role of the configured client, held by its own service account. */
    static final String ROLE = "club-email:write";
    /** The claim Keycloak's service_account scope writes from the client-credentials session. */
    static final String CLIENT_ID_CLAIM = "client_id";

    private ClubEmailGuard() {
    }

    /**
     * @param client the configured client, {@code null} when the realm has none (everyone is refused)
     * @return {@code null} when the caller is admitted, otherwise a short reason for debug logs
     */
    static String rejectionReason(AccessToken token, UserModel user, ClientModel client) {
        if (token == null || user == null) {
            return "no verified token";
        }
        if (client == null) {
            return "the configured client does not exist in the realm";
        }
        if (!client.getClientId().equals(token.getIssuedFor())) {
            return "azp is not the configured client";
        }
        Object clientIdClaim = token.getOtherClaims().get(CLIENT_ID_CLAIM);
        if (!client.getClientId().equals(clientIdClaim)) {
            return "not a client-credentials token (client_id is not azp)";
        }
        if (user.getServiceAccountClientLink() == null) {
            return "a person's token";
        }
        if (!Objects.equals(user.getServiceAccountClientLink(), client.getId())) {
            return "the service account of another client";
        }
        RoleModel role = client.getRole(ROLE);
        if (role == null) {
            return "the role " + ROLE + " does not exist";
        }
        AccessToken.Access access = token.getResourceAccess(client.getClientId());
        Set<String> roles = access == null ? null : access.getRoles();
        if (roles == null || !roles.contains(ROLE)) {
            return "the token lacks " + ROLE;
        }
        if (!user.hasRole(role)) {
            return "the service account no longer holds " + ROLE;
        }
        return null;
    }
}
