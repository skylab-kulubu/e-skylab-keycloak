package com.skylab.account;

import com.skylab.mapper.MicrosoftMapper;
import org.keycloak.authentication.authenticators.broker.util.SerializedBrokeredIdentityContext;
import org.keycloak.broker.provider.BrokeredIdentityContext;
import org.keycloak.broker.provider.IdentityProviderMapper;
import org.keycloak.models.IdentityProviderMapperModel;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.services.resources.IdentityBrokerService;
import org.keycloak.sessions.AuthenticationSessionModel;

/**
 * Keeps one School e-mail from being proven on two accounts when a signed-in person links their YTÜ
 * account ("YTÜ hesabını bağla", {@code kc_action=idp_link}). An address two accounts have proven
 * names nobody at sign-in ({@link LoginIdentifiers}), so such a link would lock the older account out
 * of its own address.
 *
 * <p>The question is asked before Keycloak writes anything and answered under the ownership lock
 * ({@link EmailAddressOwnership}), which stays held until the link commits: of two simultaneous
 * links of one address the second is refused. Only the person who has just signed in at YTÜ as the
 * owner of that address gets this far, so the refusal tells them about their own address and cannot
 * be used to try addresses out.
 *
 * <p>Not covered: an unverified Primary e-mail does not refuse the link, and the sign-in code or
 * Keycloak's verification mail can still verify it on that account later, without this lock. Only
 * the owner of the mailbox can do that; the address then names nobody, as before.
 *
 * <p>Untouched: every ordinary YTÜ login, the first login (its own steps decide), and an account that
 * already has a YTÜ link. Accounts that shared an address before this check keep working as they did.
 */
public final class YtuLinkGuard {

    /** The message key of the refusal; Keycloak's link action carries it as the error of the link. */
    public static final String SCHOOL_EMAIL_IN_USE = "ytuLinkSchoolEmailInUse";

    private YtuLinkGuard() {
    }

    /**
     * Whether the link this YTÜ callback is about to make must be refused. Fails (and marks the
     * transaction for rollback) when the ownership lock cannot be taken: no unchecked link.
     */
    public static boolean refuses(KeycloakSession session, RealmModel realm, BrokeredIdentityContext broker) {
        AuthenticationSessionModel auth = broker.getAuthenticationSession();
        if (auth == null || auth.getAuthNote(IdentityBrokerService.LINKING_IDENTITY_PROVIDER) == null) {
            return false;
        }
        UserModel user = auth.getAuthenticatedUser();
        String alias = broker.getIdpConfig().getAlias();
        if (user == null || session.users().getFederatedIdentity(realm, user, alias) != null) {
            return false;
        }
        String address = schoolEmail(session, realm, broker, alias);
        // No request to Microsoft while the lock is held: the department is read now, stored later.
        MicrosoftMapper.readAhead(session, broker);
        return EmailAddressOwnership.isProvenByAnotherAfterLock(session, realm, user, alias, broker.getId(), address);
    }

    /**
     * Whether a first YTÜ login that was free to open an account no longer is: the person can answer
     * the "do you have an account" page minutes later and have linked the same YTÜ account elsewhere
     * meanwhile. The address is asked only when the first step made it the new account's Primary
     * e-mail, that is, when it found it free.
     */
    static boolean takenMeanwhile(KeycloakSession session, RealmModel realm, SerializedBrokeredIdentityContext broker) {
        String school = BrokerLinkState.normal(broker.getFirstAttribute(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE));
        String wasFree = school.equals(BrokerLinkState.normal(broker.getEmail())) ? school : null;
        return EmailAddressOwnership.isProvenByAnotherAfterLock(session, realm, null,
                broker.getIdentityProviderId(), broker.getId(), wasFree);
    }

    /**
     * The School e-mail this link would store: what the provider's own attribute importers make of the
     * Microsoft profile. Keycloak runs them again right after; they only copy a value.
     */
    private static String schoolEmail(KeycloakSession session, RealmModel realm, BrokeredIdentityContext broker, String alias) {
        KeycloakSessionFactory factories = session.getKeycloakSessionFactory();
        session.identityProviders().getMappersByAliasStream(alias)
                .filter(YtuLinkGuard::importsTheSchoolEmail)
                .toList()
                .forEach(mapper -> ((IdentityProviderMapper) factories.getProviderFactory(
                        IdentityProviderMapper.class, mapper.getIdentityProviderMapper()))
                        .preprocessFederatedIdentity(session, realm, mapper, broker));
        return broker.getUserAttribute(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE);
    }

    private static boolean importsTheSchoolEmail(IdentityProviderMapperModel mapper) {
        return mapper.getConfig() != null && mapper.getConfig().containsValue(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE);
    }
}
