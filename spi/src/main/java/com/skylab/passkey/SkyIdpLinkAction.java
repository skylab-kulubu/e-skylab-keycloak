package com.skylab.passkey;

import com.skylab.account.YtuLinkGuard;
import org.keycloak.authentication.RequiredActionContext;
import org.keycloak.broker.provider.IdpLinkAction;
import org.keycloak.forms.login.LoginFormsProvider;
import org.keycloak.models.Constants;
import org.keycloak.models.UserModel;
import org.keycloak.models.utils.FormMessage;
import org.keycloak.sessions.AuthenticationSessionModel;
import org.keycloak.util.JsonSerialization;

import java.io.IOException;

/**
 * Keycloak's {@code idp_link} action ("YTÜ hesabını bağla") with three additions; everything else is
 * Keycloak's own. Same provider ID: Keycloak keeps a custom factory over an internal one with the
 * same ID, so the realm's required action needs no change.
 *
 * <ul>
 *   <li>The confirmation page is told which account is about to be linked ({@value #ACCOUNT_NAME},
 *       {@value #ACCOUNT_ADDRESS}): the browser can be signed in here as another account of the same
 *       person than the one the application shows, and a link cannot be undone there.</li>
 *   <li>A link refused because the School e-mail is proven on another account ({@link YtuLinkGuard})
 *       goes back to the application that asked for it, with
 *       {@code kc_action_status=}{@value #SCHOOL_EMAIL_IN_USE}, so the application can say what to do
 *       next. An application that does not know the value treats it as a failed link. A link that could
 *       not be checked in time goes back as Keycloak's plain {@value #ERROR}: the person can try again.</li>
 *   <li>The sign-up's own YTÜ step has no application page to return to yet. Its account is open and
 *       stays open: the sign-up goes on to its last page, which shows why the YTÜ account was not
 *       linked.</li>
 * </ul>
 */
public final class SkyIdpLinkAction extends IdpLinkAction {

    static final String ACCOUNT_NAME = "skyLinkAccountName";
    static final String ACCOUNT_ADDRESS = "skyLinkAccountAddress";
    /** The {@code kc_action_status} of the refusal; Account Center reads it. */
    static final String SCHOOL_EMAIL_IN_USE = "school_email_in_use";
    /** Keycloak's own {@code kc_action_status} of a failed action. */
    static final String ERROR = "error";

    @Override
    public void requiredActionChallenge(RequiredActionContext context) {
        // The request's one form provider: Keycloak's page, created next, carries these too.
        LoginFormsProvider form = context.form();
        UserModel user = context.getUser();
        String name = (text(user.getFirstName()) + " " + text(user.getLastName())).trim();
        if (!name.isEmpty()) {
            form.setAttribute(ACCOUNT_NAME, name);
        }
        String email = text(user.getEmail());
        form.setAttribute(ACCOUNT_ADDRESS, email.isEmpty() ? user.getUsername() : email);
        super.requiredActionChallenge(context);
    }

    @Override
    public void processAction(RequiredActionContext context) {
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        String refusal = refusal(auth);
        if (refusal == null) {
            super.processAction(context);
            return;
        }
        auth.removeAuthNote(KC_ACTION_LINKING_IDENTITY_PROVIDER);
        auth.removeAuthNote(IDP_LINK_STATUS);
        auth.removeAuthNote(IDP_LINK_ERROR);
        // As AuthenticationManager.setKcActionStatus ends an application's action, with our own value.
        // The action is over by then, so the "cancelled" Keycloak would write next no longer applies.
        boolean signUp = AfterSignUpState.present(auth);
        auth.setClientNote(Constants.KC_ACTION_STATUS,
                !signUp && YtuLinkGuard.SCHOOL_EMAIL_IN_USE.equals(refusal) ? SCHOOL_EMAIL_IN_USE : ERROR);
        auth.removeClientNote(Constants.KC_ACTION);
        auth.removeClientNote(Constants.KC_ACTION_EXECUTING);
        if (signUp) {
            SignUpCredentialsRequiredAction.tellWhyNotLinked(auth, refusal);
        }
        context.cancel();
    }

    /** {@link YtuLinkGuard}'s refusal the link has come back from Microsoft with, or null. */
    private static String refusal(AuthenticationSessionModel auth) {
        String error = auth.getAuthNote(IDP_LINK_ERROR);
        if (error == null || !Boolean.parseBoolean(auth.getAuthNote(KC_ACTION_LINKING_IDENTITY_PROVIDER))
                || !RequiredActionContext.KcActionStatus.ERROR.name().equals(auth.getAuthNote(IDP_LINK_STATUS))) {
            return null;
        }
        try {
            String message = JsonSerialization.readValue(error, FormMessage.class).getMessage();
            return YtuLinkGuard.SCHOOL_EMAIL_IN_USE.equals(message) || YtuLinkGuard.BUSY.equals(message) ? message : null;
        } catch (IOException unreadable) {
            return null; // Keycloak's own code reads it again and reports it.
        }
    }

    private static String text(String value) {
        return value == null ? "" : value.trim();
    }
}
