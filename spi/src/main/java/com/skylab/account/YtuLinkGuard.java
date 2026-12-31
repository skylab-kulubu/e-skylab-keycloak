package com.skylab.account;

import com.skylab.mapper.MicrosoftMapper;
import jakarta.ws.rs.core.Response;
import org.keycloak.authentication.authenticators.broker.util.SerializedBrokeredIdentityContext;
import org.keycloak.broker.provider.AbstractIdentityProvider;
import org.keycloak.broker.provider.BrokeredIdentityContext;
import org.keycloak.broker.provider.IdentityProviderMapper;
import org.keycloak.models.IdentityProviderMapperModel;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.services.ErrorPageException;
import org.keycloak.services.resources.IdentityBrokerService;
import org.keycloak.sessions.AuthenticationSessionModel;

/**
 * Keeps one School e-mail from being proven on two accounts when a signed-in person links their YTÜ
 * account ("YTÜ hesabını bağla", {@code kc_action=idp_link}) or signs in with YTÜ for the first time. An
 * address two accounts have proven names nobody at sign-in ({@link LoginIdentifiers}), so such a link
 * would lock the older account out of its own address.
 *
 * <p>The question is asked before Keycloak writes the link and answered under the locks of the address
 * and of the Microsoft account ({@link EmailAddressOwnership#provenByAnother}), which stay held until
 * the link commits: of two simultaneous links of one address the second is refused. A first YTÜ login
 * is two requests, one that opens or chooses the account and one that links it, so its question is asked
 * in both. When the locks stay taken, nothing is linked and the person is told to try again. Only the
 * person who has just signed in at YTÜ as the owner of that address gets this far, so the refusal tells
 * them about their own address and cannot be used to try addresses out.
 *
 * <p>Not covered: an unverified Primary e-mail does not refuse the link, and the sign-in code or
 * Keycloak's verification mail can still verify it on that account later, without these locks. Only
 * the owner of the mailbox can do that; the address then names nobody, as before.
 *
 * <p>Untouched: every ordinary YTÜ login, and an account that already has a YTÜ link. Accounts that
 * shared an address before this check keep working as they did.
 */
public final class YtuLinkGuard {

    /** The message key of the refusal; Keycloak's link action carries it as the error of the link. */
    public static final String SCHOOL_EMAIL_IN_USE = "ytuLinkSchoolEmailInUse";
    /** The message key when another request held the address or the Microsoft account for too long. */
    public static final String BUSY = "ytuLinkBusy";
    /** The same in a first login's second request: Keycloak has spent its code, so a reload cannot repeat it. */
    static final String FINISH_BUSY = "ytuFirstLoginBusy";

    private YtuLinkGuard() {
    }

    /**
     * Why the link this YTÜ callback is about to make must not be made, as a message key; null when it
     * may. Fails (and marks the transaction for rollback) when it cannot be checked: no unchecked link.
     */
    public static String refusal(KeycloakSession session, RealmModel realm, BrokeredIdentityContext broker) {
        AuthenticationSessionModel auth = broker.getAuthenticationSession();
        if (auth == null || auth.getAuthNote(IdentityBrokerService.LINKING_IDENTITY_PROVIDER) == null) {
            return null;
        }
        UserModel user = auth.getAuthenticatedUser();
        String alias = broker.getIdpConfig().getAlias();
        if (user == null || session.users().getFederatedIdentity(realm, user, alias) != null) {
            return null;
        }
        String address = schoolEmail(session, realm, broker, alias);
        // No request to Microsoft while the locks are held: the department is read now, stored later.
        MicrosoftMapper.readAhead(session, broker);
        return refusal(EmailAddressOwnership.provenByAnother(session, realm, user, alias, broker.getId(), address,
                OwnershipKeys.WAIT_MILLISECONDS));
    }

    /**
     * Why a first YTÜ login that was free to open an account no longer is: the person can answer the "do
     * you have an account" page minutes later and have linked the same YTÜ account elsewhere meanwhile.
     */
    static String refusalToOpen(KeycloakSession session, RealmModel realm, SerializedBrokeredIdentityContext broker) {
        return refusal(EmailAddressOwnership.provenByAnother(session, realm, null, broker.getIdentityProviderId(),
                broker.getId(), foundFree(broker.getFirstAttribute(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE), broker.getEmail()),
                OwnershipKeys.WAIT_MILLISECONDS));
    }

    /**
     * Why the account a first YTÜ login chose ("Evet, giriş yap ve bağla") must not get the link: a third
     * account has proven the School e-mail. Never waits: the sign-in code already holds the chosen
     * account's row.
     */
    static String refusalToChoose(KeycloakSession session, RealmModel realm, UserModel chosen,
                                  SerializedBrokeredIdentityContext broker) {
        return refusal(EmailAddressOwnership.provenByAnother(session, realm, chosen, broker.getIdentityProviderId(),
                broker.getId(), broker.getFirstAttribute(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE), OwnershipKeys.NO_WAIT));
    }

    /**
     * The same question again in the first login's second request, where Keycloak has just inserted the
     * link and the locks of the first request are gone. A refusal is an error page of its own, and rolls
     * the link back.
     *
     * <p>That insert already holds a lock on the account's row, which another tab of the same person can
     * be waiting for while it holds the address. The wait is a retried try-lock with an end, so the two
     * cannot block each other for good.
     *
     * <p>The School e-mail is asked when the person chose the account on the prompt ({@code chosen}) or
     * this login opened it with a free address. An account Keycloak itself found by that address is only
     * asked for the Microsoft account.
     */
    static void checkFinishedFirstLogin(KeycloakSession session, RealmModel realm, UserModel user,
                                        BrokeredIdentityContext broker, boolean chosen) {
        AuthenticationSessionModel auth = broker.getAuthenticationSession();
        boolean opened = Boolean.parseBoolean(auth.getAuthNote(AbstractIdentityProvider.BROKER_REGISTERED_NEW_USER));
        String school = broker.getUserAttribute(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE);
        String asked = chosen ? school : opened ? foundFree(school, broker.getEmail()) : null;
        // As in refusal(). Keycloak has already imported the department of an account this login opened.
        if (!opened) MicrosoftMapper.readAhead(session, broker);
        String refusal = refusal(EmailAddressOwnership.provenByAnother(session, realm, user, broker.getIdpConfig().getAlias(),
                broker.getId(), asked, OwnershipKeys.WAIT_MILLISECONDS));
        if (refusal != null) {
            session.getTransactionManager().setRollbackOnly();
            throw new ErrorPageException(session, auth, status(refusal), BUSY.equals(refusal) ? FINISH_BUSY : refusal);
        }
    }

    /** The HTTP status of the page that shows {@code refusal}. */
    public static Response.Status status(String refusal) {
        return BUSY.equals(refusal) ? Response.Status.SERVICE_UNAVAILABLE : Response.Status.CONFLICT;
    }

    private static String refusal(EmailAddressOwnership.Answer answer) {
        return switch (answer) {
            case FREE -> null;
            case TAKEN -> SCHOOL_EMAIL_IN_USE;
            case BUSY -> BUSY;
        };
    }

    /**
     * The School e-mail of a new account when the first step made it the Primary e-mail, that is, when it
     * found the address free; null otherwise: that step then left the choice to the person.
     */
    private static String foundFree(String schoolEmail, String primary) {
        String school = BrokerLinkState.normal(schoolEmail);
        return school.equals(BrokerLinkState.normal(primary)) ? school : null;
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
