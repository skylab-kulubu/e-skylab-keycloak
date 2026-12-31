package com.skylab.passkey;

import com.skylab.account.YtuLinkGuard;
import java.util.Set;
import java.util.function.LongSupplier;
import org.keycloak.Config;
import org.keycloak.authentication.InitiatedActionSupport;
import org.keycloak.authentication.RequiredActionContext;
import org.keycloak.authentication.RequiredActionFactory;
import org.keycloak.authentication.RequiredActionProvider;
import org.keycloak.common.util.Time;
import org.keycloak.events.Errors;
import org.keycloak.forms.login.LoginFormsProvider;
import org.keycloak.models.Constants;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.sessions.AuthenticationSessionModel;

/** Session-only credential choices, scheduled after an optional native link has finished. */
public final class SignUpCredentialsRequiredAction implements RequiredActionProvider, RequiredActionFactory {
    public static final String PROVIDER_ID = "sky-sign-up-credentials";
    static final String TEMPLATE = "sky-after-sign-up-credentials.ftl";
    static final String CHOICE = "sky-sign-up-credential-choice";
    /** Why the YTÜ account was not linked just before this page: a message key, kept until the page is answered. */
    private static final String NOT_LINKED_NOTE = "sky-after-sign-up.not-linked";
    private static final Set<String> TERMINAL_STATUSES = Set.of("success", "cancelled", "error");
    private final LongSupplier clock;

    public SignUpCredentialsRequiredAction() { this(Time::currentTime); }
    SignUpCredentialsRequiredAction(LongSupplier clock) { this.clock = clock; }

    /** The refused link ({@link SkyIdpLinkAction}) does not end the sign-up; this action's page says it. */
    static void tellWhyNotLinked(AuthenticationSessionModel auth, String refusal) {
        auth.setAuthNote(NOT_LINKED_NOTE, YtuLinkGuard.BUSY.equals(refusal) ? "afterSignUpSchoolDeferred" : refusal);
    }

    @Override
    public void evaluateTriggers(RequiredActionContext context) {
        var auth = context.getAuthenticationSession();
        if (auth == null) return;
        var state = validState(context);
        if (state == null) {
            auth.removeRequiredAction(PROVIDER_ID);
            return;
        }
        if (state.stage() == AfterSignUpState.Stage.LINK_PENDING
                && auth.getClientNote(Constants.KC_ACTION) == null
                && AfterSignUpState.YTU_ALIAS.equals(auth.getClientNote(Constants.KC_ACTION_PARAMETER))) {
            String status = auth.getClientNote(Constants.KC_ACTION_STATUS);
            if (status != null && TERMINAL_STATUSES.contains(status)) {
                state = AfterSignUpState.move(context.getSession(), auth, state, AfterSignUpState.Stage.CREDENTIALS, clock);
                if (state == null) return;
                auth.removeClientNote(Constants.KC_ACTION_STATUS);
                auth.removeClientNote(Constants.KC_ACTION_PARAMETER);
            }
        }
        if (state.stage() == AfterSignUpState.Stage.CREDENTIALS) AfterSignUpState.scheduleCredentials(auth);
    }

    @Override
    public void requiredActionChallenge(RequiredActionContext context) {
        var state = validState(context);
        if (state == null || state.stage() != AfterSignUpState.Stage.CREDENTIALS
                || context.getAuthenticationSession().getClientNote(Constants.KC_ACTION) != null
                || !AfterSignUpState.supportedRelyingParty(context.getRealm(), context.getAuthenticationSession(), context.getUser())) {
            context.ignore();
            return;
        }
        LoginFormsProvider form = context.form();
        String notLinked = context.getAuthenticationSession().getAuthNote(NOT_LINKED_NOTE);
        if (notLinked != null) form.setError(notLinked);
        context.challenge(form.createForm(TEMPLATE));
    }

    @Override
    public void processAction(RequiredActionContext context) {
        var auth = context.getAuthenticationSession();
        var state = validState(context);
        if (state == null || state.stage() != AfterSignUpState.Stage.CREDENTIALS
                || context.getAuthenticationSession().getClientNote(Constants.KC_ACTION) != null
                || !AfterSignUpState.supportedRelyingParty(context.getRealm(), auth, context.getUser())) {
            refuse(context);
            return;
        }
        auth.removeAuthNote(NOT_LINKED_NOTE);
        String choice = SkyAfterLoginAuthenticator.choice(context.getHttpRequest().getDecodedFormParameters(), CHOICE);
        String nextAction;
        if ("passkey".equals(choice)) nextAction = "webauthn-register-passwordless";
        else if ("password".equals(choice)) nextAction = "UPDATE_PASSWORD";
        else if ("skip".equals(choice)) nextAction = null;
        else {
            context.challenge(context.form().setError("afterSignUpChooseAgain").createForm(TEMPLATE));
            return;
        }
        if (nextAction != null && !AfterSignUpState.actionEnabled(context.getRealm(), nextAction)) {
            context.failure(Errors.INVALID_REQUEST);
            return;
        }
        if (AfterSignUpState.move(context.getSession(), auth, state, AfterSignUpState.Stage.DONE, clock) == null) {
            refuse(context);
            return;
        }
        if (nextAction != null) auth.addRequiredAction(nextAction);
        context.success();
    }

    /** context.failure ends the whole sign-in, so a request that only came second goes to the current step. */
    private void refuse(RequiredActionContext context) {
        var auth = context.getAuthenticationSession();
        if (validState(context) != null && AfterSignUpState.overtaken(context.getSession(), context.getRealm(), auth,
                context.getUser(), AfterSignUpState.Stage.CREDENTIALS, clock)) {
            context.challenge(AfterSignUpState.currentStep(context.getSession(), context.getRealm(), auth, context.getUriInfo()));
        } else {
            context.failure(Errors.INVALID_REQUEST);
        }
    }

    private AfterSignUpState.State validState(RequiredActionContext context) {
        return AfterSignUpState.enabled(context.getRealm())
                && AfterSignUpState.supportedRelyingParty(context.getRealm(), context.getAuthenticationSession(), context.getUser())
                ? AfterSignUpState.read(context.getRealm(), context.getAuthenticationSession(), context.getUser(), clock.getAsLong()) : null;
    }

    @Override public InitiatedActionSupport initiatedActionSupport() { return InitiatedActionSupport.NOT_SUPPORTED; }
    @Override public RequiredActionProvider create(KeycloakSession session) { return this; }
    @Override public String getId() { return PROVIDER_ID; }
    @Override public String getDisplayText() { return "SKY LAB sign-up credential choices"; }
    @Override public void init(Config.Scope config) { }
    @Override public void postInit(KeycloakSessionFactory factory) { }
    @Override public void close() { }
}
