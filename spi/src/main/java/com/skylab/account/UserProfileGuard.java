package com.skylab.account;

import org.jboss.logging.Logger;
import org.keycloak.models.KeycloakSession;
import org.keycloak.representations.userprofile.config.UPAttribute;
import org.keycloak.representations.userprofile.config.UPConfig;
import org.keycloak.userprofile.UserProfileProvider;

/**
 * Fails closed when the realm's User Profile lets people edit unmanaged attributes: with
 * {@code unmanagedAttributePolicy=ENABLED} the person could rewrite {@code usernameChangedAt},
 * {@code schoolEmail}, {@code personalEmail} or {@code personalEmailVerifiedAt} through
 * Account REST and defeat the rules this extension enforces. Reads stay available; mutations
 * answer 503 until reconcile fixes the realm.
 *
 * <p>The same for the Club e-mail ({@link ClubEmail}): nobody but the sky-club-email endpoint may
 * write {@code clubEmail}, so a User Profile that lets the person edit it (a drift of its
 * {@code permissions.edit = []}) pauses mutations too, with its own code, until reconcile closes
 * it again. Keycloak's Account REST itself is not this extension's to stop; the pause and the
 * warning make the drift loud.
 */
final class UserProfileGuard {

    private static final Logger LOG = Logger.getLogger(UserProfileGuard.class);
    /** The User Profile's pseudo-role of the person themselves. */
    private static final String USER_ROLE = "user";

    private UserProfileGuard() {
    }

    static void requireManagedAttributes(KeycloakSession session) {
        UserProfileProvider profiles = session.getProvider(UserProfileProvider.class);
        UPConfig config = profiles == null ? null : profiles.getConfiguration();
        if (config == null) {
            LOG.warn("sky-account refused a mutation: the User Profile configuration is unavailable");
            throw Problems.unmanagedAttributesEnabled().exception();
        }
        if (config.getUnmanagedAttributePolicy() == UPConfig.UnmanagedAttributePolicy.ENABLED) {
            LOG.warn("sky-account refused a mutation: unmanagedAttributePolicy=ENABLED lets people edit "
                    + "usernameChangedAt, schoolEmail, personalEmail and personalEmailVerifiedAt "
                    + "through Account REST");
            throw Problems.unmanagedAttributesEnabled().exception();
        }
        UPAttribute club = config.getAttributes() == null ? null : config.getAttribute(ClubEmail.ATTRIBUTE);
        if (club != null && club.getPermissions() != null && club.getPermissions().getEdit() != null
                && club.getPermissions().getEdit().contains(USER_ROLE)) {
            LOG.warn("sky-account refused a mutation: the User Profile lets people edit clubEmail;"
                    + " run the reconciler (permissions.edit = [])");
            throw Problems.protectedAttributeEditable().exception();
        }
    }
}
