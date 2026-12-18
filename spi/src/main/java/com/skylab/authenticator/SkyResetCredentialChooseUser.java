package com.skylab.authenticator;

import com.skylab.account.ClubPrimaryChange;
import com.skylab.account.LoginIdentifiers;
import org.keycloak.Config;
import org.keycloak.authentication.AuthenticationFlowContext;
import org.keycloak.authentication.FlowStatus;
import org.keycloak.authentication.authenticators.browser.AbstractUsernameFormAuthenticator;
import org.keycloak.authentication.authenticators.resetcred.ResetCredentialChooseUser;
import org.keycloak.events.Details;
import org.keycloak.events.Errors;
import org.keycloak.models.UserModel;
import org.keycloak.models.utils.FormMessage;
import org.keycloak.services.managers.AuthenticationManager;
import org.keycloak.services.messages.Messages;

/**
 * {@code sky-reset-credentials-choose-user}: the first step of the reset-password ("Şifremi
 * unuttum") flow, Keycloak's {@code reset-credentials-choose-user} with the lookup of the SKY LAB
 * password form (K4b). The field takes what sign-in takes: the username, the Primary e-mail, the
 * School e-mail of a Verified YTÜ account or a proven Personal e-mail, by the same rules
 * ({@link LoginIdentifiers}). Before it, Keycloak's step knew only the username and the Primary
 * e-mail, so a person who typed the other address saw "e-mail sent" and got nothing.
 *
 * <ul>
 *   <li>Input Keycloak's own lookup resolves (the username or the Primary e-mail), input that
 *       names nobody, an empty field, and every path that does not read the form (a person
 *       already known from first-broker login, an action token or an SSO cookie): Keycloak's
 *       step, untouched.</li>
 *   <li>A proven School or Personal e-mail of exactly one person: that person is chosen exactly as
 *       Keycloak chooses a person it found, a disabled one answered exactly as Keycloak answers a
 *       disabled username.</li>
 *   <li>Input that names two different people by any route: exactly Keycloak's answer to an
 *       unknown username ({@code user_not_found}, nobody chosen), even where Keycloak's own
 *       lookup alone would pick one of them.</li>
 *   <li>Input that names another person than the one the flow has already chosen (first-broker
 *       login, an action token or an SSO cookie chose them, and Keycloak 26.8.3 keeps them): "e-mail
 *       sent", as for input naming nobody. Keycloak's own step answers this with an error page,
 *       which would tell that the typed address belongs to someone.</li>
 * </ul>
 *
 * <p>The flow always continues, so the page says "e-mail sent" whatever was typed and no answer
 * tells whether an address belongs to anyone. The attempted username stays what was typed: no
 * page echoes another identifier of the person.
 *
 * <p>Where the mail goes is not decided here: the next step, Keycloak's
 * {@code reset-credential-email}, mails the chosen person's Primary e-mail, never the address
 * typed. Its action token is bound to that address (Keycloak refuses the link once the Primary
 * e-mail changes) and following the link marks it verified, which is only true of the address the
 * link went to. The Primary e-mail is the one of School and Personal e-mail the person chose to
 * receive mail at (CONTEXT, Primary e-mail).
 *
 * <p>A person whose Primary e-mail is still on the club's domain ({@link ClubPrimaryChange#due}) is
 * mailed nothing on any path (the form, an SSO cookie, an action token): that address is the club's
 * shared mailbox, where a reset link would let every reader of it in. The flow ends as Keycloak's reset
 * step ends for a person it cannot mail, so the page still says "e-mail sent". They sign in another way (YTÜ,
 * passkey, a Login code, which goes to their School or proven Personal e-mail) and the sky-club-primary
 * step moves the Primary e-mail first.
 *
 * <p>Unlike the password form, a person found by address alone does not have to be found again by
 * their username: this step sets the person on the flow itself and never hands a username to
 * Keycloak's lookup. Keycloak's step has no brute-force check, and none is added.
 *
 * <p>The YTÜ identity provider alias follows the password form: provider config
 * {@code --spi-authenticator-sky-reset-credentials-choose-user-ytu-idp-alias}, then
 * {@code SKY_ACCOUNT_YTU_IDP_ALIAS}, then {@code OBS}. {@code config/reconcile-account-center.sh}
 * puts this step in place of Keycloak's in the realm's reset credentials flow and can put
 * Keycloak's back ({@code KEYCLOAK_RESET_CHOOSE_USER}).
 */
public class SkyResetCredentialChooseUser extends ResetCredentialChooseUser {

    public static final String PROVIDER_ID = "sky-reset-credentials-choose-user";
    static final String YTU_IDP_ALIAS_CONFIG = "ytu-idp-alias";
    /** The event reason when a person is cleared because their Primary e-mail is the club's mailbox. */
    static final String CLUB_DOMAIN_PRIMARY = "club_domain_primary";

    private volatile String ytuIdpAlias = LoginIdentifiers.ytuIdpAlias(null);

    @Override
    public void authenticate(AuthenticationFlowContext context) {
        super.authenticate(context);
        withholdFromTheClubMailbox(context);
    }

    @Override
    public void action(AuthenticationFlowContext context) {
        chooseByAnyIdentifier(context);
        withholdFromTheClubMailbox(context);
    }

    private void chooseByAnyIdentifier(AuthenticationFlowContext context) {
        String typed = context.getHttpRequest().getDecodedFormParameters().getFirst(AuthenticationManager.FORM_USERNAME);
        if (typed == null || typed.isBlank()) {
            super.action(context);
            return;
        }
        String identifier = typed.trim();
        LoginIdentifiers.Match match = LoginIdentifiers.resolve(
                context.getSession(), context.getRealm(), ytuIdpAlias, identifier);
        UserModel chosen = context.getUser();
        if (chosen != null && match instanceof LoginIdentifiers.Person person
                && !person.user().getId().equals(chosen.getId())) {
            anotherThanTheChosenPerson(context, identifier);
        } else if (match instanceof LoginIdentifiers.Ambiguous) {
            chooseNobody(context, identifier);
        } else if (match instanceof LoginIdentifiers.Person person && !person.byKeycloakLookup()) {
            choose(context, identifier, person.user());
        } else {
            super.action(context);
        }
    }

    /**
     * Mails nothing to a chosen person whose Primary e-mail is on the club's domain and still says
     * "e-mail sent": the flow ends on the login page with that message, as Keycloak's own reset step
     * ends for a person it cannot mail. A chosen person cannot be cleared within the flow (Keycloak
     * 26.8.3). One event, like a disabled person's: the reason only.
     */
    private static void withholdFromTheClubMailbox(AuthenticationFlowContext context) {
        UserModel user = context.getUser();
        if (user == null || context.getStatus() == FlowStatus.FORK || !ClubPrimaryChange.due(user)) {
            return; // FORK: the step already ended the flow with "e-mail sent" and its own event.
        }
        context.getEvent().clone()
                .user(user)
                .detail(Details.REASON, CLUB_DOMAIN_PRIMARY)
                .error(Errors.INVALID_EMAIL);
        context.forkWithSuccessMessage(new FormMessage(Messages.EMAIL_SENT));
    }

    /** What Keycloak's step does for a username it cannot find. */
    private static void chooseNobody(AuthenticationFlowContext context, String identifier) {
        context.getAuthenticationSession().setAuthNote(AbstractUsernameFormAuthenticator.ATTEMPTED_USERNAME, identifier);
        context.getEvent().clone()
                .detail(Details.USERNAME, identifier)
                .error(Errors.USER_NOT_FOUND);
        nobodyChosen(context);
    }

    /**
     * Input naming another person than the one already chosen: the chosen person cannot be replaced
     * (Keycloak 26.8.3), and an error page would tell that the input belongs to someone. The flow
     * ends with "e-mail sent", as for input naming nobody. The event carries Keycloak's error code for
     * a different person, {@code different_user_authenticated}; Keycloak's own step, which ends on its
     * error page here, records {@code invalid_user_credentials}.
     */
    private static void anotherThanTheChosenPerson(AuthenticationFlowContext context, String identifier) {
        context.getAuthenticationSession().setAuthNote(AbstractUsernameFormAuthenticator.ATTEMPTED_USERNAME, identifier);
        context.getEvent().clone()
                .detail(Details.USERNAME, identifier)
                .error(Errors.DIFFERENT_USER_AUTHENTICATED);
        context.forkWithSuccessMessage(new FormMessage(Messages.EMAIL_SENT));
    }

    /** What Keycloak's step does for a person it found. */
    private static void choose(AuthenticationFlowContext context, String identifier, UserModel user) {
        context.getAuthenticationSession().setAuthNote(AbstractUsernameFormAuthenticator.ATTEMPTED_USERNAME, identifier);
        if (!user.isEnabled()) {
            context.getEvent().clone()
                    .detail(Details.USERNAME, identifier)
                    .user(user)
                    .error(Errors.USER_DISABLED);
            nobodyChosen(context);
            return;
        }
        context.getAuthenticationSession().setAuthNote(RESET_CREDENTIAL_USER_CHOSEN, "true");
        context.setUser(user);
        context.success();
    }

    /**
     * Keycloak's step when it chooses nobody: the flow continues and the next step says "e-mail
     * sent". A person chosen before cannot be cleared (Keycloak 26.8.3), so then the flow ends on
     * the login page with the same message, exactly as in Keycloak's step.
     */
    private static void nobodyChosen(AuthenticationFlowContext context) {
        if (context.getUser() != null) {
            context.forkWithSuccessMessage(new FormMessage(Messages.EMAIL_SENT));
            return;
        }
        context.success();
    }

    @Override
    public void init(Config.Scope config) {
        ytuIdpAlias = LoginIdentifiers.ytuIdpAlias(config == null ? null : config.get(YTU_IDP_ALIAS_CONFIG));
    }

    @Override
    public String getId() {
        return PROVIDER_ID;
    }

    @Override
    public String getDisplayType() {
        return "SKY LAB Choose User";
    }

    @Override
    public String getHelpText() {
        return "Chooses the user to reset credentials for by username, primary e-mail, or a proven school or personal e-mail.";
    }
}
