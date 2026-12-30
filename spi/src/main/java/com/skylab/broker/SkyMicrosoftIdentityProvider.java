package com.skylab.broker;

import com.skylab.account.BrokerLinkCommitGuard;
import com.skylab.account.YtuLinkGuard;
import jakarta.ws.rs.core.Response;
import jakarta.ws.rs.core.UriBuilder;
import org.keycloak.OAuth2Constants;
import org.keycloak.authentication.AuthenticatorUtil;
import org.keycloak.broker.provider.AuthenticationRequest;
import org.keycloak.broker.provider.BrokeredIdentityContext;
import org.keycloak.broker.provider.UserAuthenticationIdentityProvider;
import org.keycloak.events.Errors;
import org.keycloak.events.EventBuilder;
import org.keycloak.models.IdentityProviderModel;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.sessions.AuthenticationSessionModel;
import org.keycloak.social.microsoft.MicrosoftIdentityProvider;
import org.keycloak.social.microsoft.MicrosoftIdentityProviderConfig;

/**
 * Keycloak's Microsoft identity provider that passes a re-authentication on to Microsoft.
 *
 * <p>When Keycloak asks a signed-in person to authenticate again (the client's {@code max_age}
 * has run out, a {@code kc_action} needs a fresh login, or the client sent {@code prompt=login}),
 * {@code CookieAuthenticator} sets the {@code FORCED_REAUTHENTICATION} auth note and the login
 * page is shown. Keycloak's own provider forwards a {@code prompt} only when the client sent one,
 * so after {@code max_age} the redirect to Microsoft carries none and a live Microsoft session
 * signs the person in without credentials. This provider then adds {@code prompt=login}, the way
 * Microsoft Entra passes a fresh-login request on to a federated identity provider.
 *
 * <p>An ordinary login (no Keycloak session) and a valid SSO session are unchanged. A
 * {@code prompt} configured on the identity provider, or sent by the client (also an empty one, and
 * {@code none}), is left exactly as Keycloak forwards it.
 *
 * <p>When Microsoft sends a signed-in person back to link their YTÜ account, the link is refused
 * before Keycloak writes it if the School e-mail is proven on another account, or if that could not be
 * checked in time ({@link YtuLinkGuard}).
 */
public class SkyMicrosoftIdentityProvider extends MicrosoftIdentityProvider {

    static final String PROMPT_LOGIN = "login";

    private final boolean forwardReauthentication;

    public SkyMicrosoftIdentityProvider(KeycloakSession session, MicrosoftIdentityProviderConfig config,
                                        boolean forwardReauthentication) {
        super(session, config);
        this.forwardReauthentication = forwardReauthentication;
    }

    @Override
    protected UriBuilder createAuthorizationUrl(AuthenticationRequest request) {
        UriBuilder uriBuilder = super.createAuthorizationUrl(request);
        AuthenticationSessionModel authSession = request.getAuthenticationSession();
        if (forwardReauthentication
                && !keycloakSendsPrompt(getConfig().getPrompt(), authSession.getClientNote(OAuth2Constants.PROMPT))
                && AuthenticatorUtil.isForcedReauthentication(authSession)) {
            uriBuilder.queryParam(OAuth2Constants.PROMPT, PROMPT_LOGIN);
        }
        return uriBuilder;
    }

    @Override
    public Object callback(RealmModel realm, AuthenticationCallback callback, EventBuilder event) {
        return super.callback(realm, new LinkCheckingCallback(session, realm, callback), event);
    }

    @Override
    public void updateBrokeredUser(KeycloakSession session, RealmModel realm, UserModel user,
                                   BrokeredIdentityContext context) {
        BrokerLinkCommitGuard.check(session, realm, user, context);
        super.updateBrokeredUser(session, realm, user, context);
    }

    /**
     * Whether {@code AbstractOAuth2IdentityProvider.createAuthorizationUrl} already put a
     * {@code prompt} on the request, with its own rule word for word: the identity provider's
     * {@code prompt} unless it is null or empty, otherwise the client's {@code prompt} note unless
     * it is null. An empty or blank value counts as sent, so no second {@code prompt} follows it.
     */
    static boolean keycloakSendsPrompt(String configuredPrompt, String clientPrompt) {
        String prompt = configuredPrompt;
        if (prompt == null || prompt.isEmpty()) {
            prompt = clientPrompt;
        }
        return prompt != null;
    }

    /** Keycloak's own callback; a link {@link YtuLinkGuard} refuses ends like Keycloak's own refusals. */
    static final class LinkCheckingCallback implements AuthenticationCallback {
        private final KeycloakSession session;
        private final RealmModel realm;
        private final AuthenticationCallback keycloak;

        LinkCheckingCallback(KeycloakSession session, RealmModel realm, AuthenticationCallback keycloak) {
            this.session = session;
            this.realm = realm;
            this.keycloak = keycloak;
        }

        @Override
        public Response authenticated(BrokeredIdentityContext context) {
            String refusal = YtuLinkGuard.refusal(session, realm, context);
            if (refusal != null) {
                return keycloak.error(context.getIdpConfig(), YtuLinkGuard.BUSY.equals(refusal)
                        ? Errors.IDENTITY_PROVIDER_ERROR : Errors.FEDERATED_IDENTITY_EXISTS, refusal);
            }
            return keycloak.authenticated(context);
        }

        @Override
        public AuthenticationSessionModel getAndVerifyAuthenticationSession(String encodedCode) {
            return keycloak.getAndVerifyAuthenticationSession(encodedCode);
        }

        @Override
        public Response cancelled(IdentityProviderModel config) {
            return keycloak.cancelled(config);
        }

        @Override
        public Response retryLogin(UserAuthenticationIdentityProvider<?> provider, AuthenticationSessionModel authSession) {
            return keycloak.retryLogin(provider, authSession);
        }

        @Override
        public Response error(IdentityProviderModel config, String eventError, String message) {
            return keycloak.error(config, eventError, message);
        }

        @Override
        public Response error(IdentityProviderModel config, String message) {
            return keycloak.error(config, message);
        }
    }
}
