package com.skylab.account;

import com.skylab.broker.SkyMicrosoftIdentityProvider;
import jakarta.ws.rs.core.MultivaluedHashMap;
import jakarta.ws.rs.core.MultivaluedMap;
import org.keycloak.authentication.AuthenticationFlowContext;
import org.keycloak.authentication.AuthenticationFlowError;
import org.keycloak.authentication.AuthenticationFlowException;
import org.keycloak.authentication.FlowStatus;
import org.keycloak.authentication.Authenticator;
import org.keycloak.authentication.AuthenticatorUtil;
import org.keycloak.authentication.AuthenticationProcessor;
import org.keycloak.authentication.authenticators.broker.AbstractIdpAuthenticator;
import org.keycloak.authentication.authenticators.broker.IdpCreateUserIfUniqueAuthenticator;
import org.keycloak.authentication.authenticators.broker.IdpUsernamePasswordForm;
import org.keycloak.authentication.authenticators.broker.util.ExistingUserInfo;
import org.keycloak.authentication.authenticators.broker.util.SerializedBrokeredIdentityContext;
import org.keycloak.authentication.authenticators.browser.OTPFormAuthenticator;
import org.keycloak.authentication.authenticators.browser.AbstractUsernameFormAuthenticator;
import org.keycloak.authentication.authenticators.util.AuthenticatorUtils;
import org.keycloak.broker.provider.BrokeredIdentityContext;
import org.keycloak.broker.provider.IdpLinkAction;
import org.keycloak.common.util.Time;
import org.keycloak.events.Details;
import org.keycloak.forms.login.LoginFormsProvider;
import org.keycloak.models.FederatedIdentityModel;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.ModelDuplicateException;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.models.utils.KeycloakModelUtils;
import org.keycloak.services.managers.AuthenticationManager;
import org.keycloak.services.resources.IdentityBrokerService;
import org.keycloak.sessions.AuthenticationSessionModel;

import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Proxy;
import java.util.Optional;

/** First Microsoft login: choosing an existing account never links it without all its factors. */
public final class SkyExistingAccountPrompt implements Authenticator {
    public static final String PROVIDER_ID = "sky-existing-account-prompt";
    static final String TEMPLATE = "sky-existing-account.ftl";
    static final String ACTION = "sky-existing-account-action";
    static final String ESCAPE_ATTRIBUTE = "skyExistingAccountEscape";
    /** The page's error when the ten minutes since the account was chosen are over. */
    static final String EXPIRED = "link_expired";
    /** The page's error when the School e-mail is proven on another account than the chosen one. */
    static final String SCHOOL_EMAIL_IN_USE = "school_email_in_use";
    private final EmailCodeSettings settings;
    private final LoginCodeMail mail;
    private final EmailCodeAuthenticator budgets;
    private final LoginCodeFailureCounter failures;

    SkyExistingAccountPrompt(EmailCodeSettings settings, LoginCodeMail mail) {
        this(settings, mail, new PersistentLoginCodeFailures());
    }

    SkyExistingAccountPrompt(EmailCodeSettings settings, LoginCodeMail mail, LoginCodeFailureCounter failures) {
        this.settings = settings;
        this.mail = mail;
        this.failures = failures;
        budgets = new EmailCodeAuthenticator(settings, mail, null);
    }

    @Override
    public void authenticate(AuthenticationFlowContext context) {
        SerializedBrokeredIdentityContext broker = broker(context);
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        String stage = auth.getAuthNote(BrokerLinkState.STAGE);
        // An error carried over a restart of the flow (BrokerLinkState.restart) is shown once.
        String error = auth.getAuthNote(BrokerLinkState.ERROR);
        if (error != null) auth.removeAuthNote(BrokerLinkState.ERROR);
        if ("new-account".equals(stage)) {
            auth.removeAuthNote(BrokerLinkState.STAGE);
            openNewAccount(context);
            return;
        }
        if (stage == null && skip(context, broker)) {
            context.success();
            return;
        }
        if (!supported(context, broker)) {
            page(context, "unavailable", null);
            return;
        }
        if (stage == null) {
            auth.setAuthNote(BrokerLinkState.STAGE, "question");
            page(context, "question", null);
        } else if ("password".equals(stage)) {
            password(context).authenticate(nativeContext(context, () -> firstFactor(context, "password_or_passkey")));
        } else if ("otp".equals(stage)) {
            otp(context, false);
        } else {
            page(context, stage, error);
        }
    }

    @Override
    public void action(AuthenticationFlowContext context) {
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        MultivaluedMap<String, String> form = context.getHttpRequest().getDecodedFormParameters();
        String action = form.getFirst(ACTION);
        if ("new-account".equals(action)) {
            // This is the only route that can abandon an unsuccessful link and create an account.
            if (context.getUser() != null) {
                // A factor already selected an existing person: only a new start drops them.
                BrokerLinkState.restart(context, "new-account", null, null);
                return;
            }
            BrokerLinkState.clear(context);
            openNewAccount(context);
            return;
        }
        SerializedBrokeredIdentityContext broker = broker(context);
        if (!supported(context, broker)) {
            page(context, "unavailable", null);
            return;
        }
        if ("existing".equals(action) || "change".equals(action)) {
            // Only suggest the school address Microsoft has just proved. Do not expose the
            // candidate's username, profile or primary, and do not treat the suggestion as proof.
            String suggestion = "existing".equals(action) && schoolCandidate(context) != null
                    ? BrokerLinkState.normal(broker.getFirstAttribute("schoolEmail")) : null;
            if (context.getUser() != null) {
                // A factor already selected a person: only a new start drops them.
                BrokerLinkState.restart(context, "identifier", suggestion, null);
                return;
            }
            BrokerLinkState.clear(context);
            auth.setAuthNote(BrokerLinkState.STAGE, "identifier");
            if (suggestion != null) auth.setAuthNote(BrokerLinkState.IDENTIFIER, suggestion);
            page(context, "identifier", null);
            return;
        }
        String stage = auth.getAuthNote(BrokerLinkState.STAGE);
        if ("send".equals(action) || "password".equals(action)) {
            select(context, form.getFirst("username"), "password".equals(action));
        } else if ("resend".equals(action) && "code".equals(stage)) {
            if (secondsUntilResend(context) > 0) page(context, "code", "resend_too_soon");
            else select(context, auth.getAuthNote(BrokerLinkState.IDENTIFIER), false);
        } else if ("verify".equals(action) && "code".equals(stage)) {
            verifyCode(context, form.getFirst("code"));
        } else if ("password".equals(stage)) {
            password(context).action(nativeContext(context, () -> firstFactor(context, "password_or_passkey")));
        } else if ("otp".equals(stage)) {
            otp(context, true);
        } else {
            authenticate(context);
        }
    }

    /**
     * Keycloak opens the account next, in this request, looking only at usernames and e-mails. The
     * person can have linked this YTÜ account to another account while the page waited for an answer
     * ({@link YtuLinkGuard#refusalToOpen}): then no second account is opened for the same address.
     */
    private void openNewAccount(AuthenticationFlowContext context) {
        SerializedBrokeredIdentityContext broker = broker(context);
        String refusal = broker == null ? null
                : YtuLinkGuard.refusalToOpen(context.getSession(), context.getRealm(), broker);
        if (refusal == null) {
            context.success();
            return;
        }
        // Reloading the page gives the same answer again, as its text says.
        if (YtuLinkGuard.BUSY.equals(refusal)) {
            context.getAuthenticationSession().setAuthNote(BrokerLinkState.STAGE, "new-account");
        }
        context.challenge(context.form().setError(refusal).createErrorPage(YtuLinkGuard.status(refusal)));
    }

    private boolean skip(AuthenticationFlowContext context, SerializedBrokeredIdentityContext broker) {
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        if (broker == null || context.getUser() != null
                || !settings.ytuIdpAlias().equals(broker.getIdentityProviderId())
                || auth.getAuthNote(IdentityBrokerService.LINKING_IDENTITY_PROVIDER) != null
                || Boolean.parseBoolean(auth.getAuthNote(IdpLinkAction.KC_ACTION_LINKING_IDENTITY_PROVIDER))
                || auth.getAuthNote(AbstractIdpAuthenticator.EXISTING_USER_INFO) != null) return true;
        try {
            BrokeredIdentityContext live = broker.deserialize(context.getSession(), auth);
            return new NativeDuplicate().exists(context, broker, live);
        } catch (ModelDuplicateException ambiguous) {
            return false; // The prompt fails closed on the duplicate-email realm below.
        }
    }

    private boolean supported(AuthenticationFlowContext context, SerializedBrokeredIdentityContext broker) {
        if (broker == null || context.getRealm().isDuplicateEmailsAllowed()
                || !settings.ytuIdpAlias().equals(broker.getIdentityProviderId())
                || broker.getId() == null || broker.getId().isBlank()) return false;
        String school = BrokerLinkState.normal(broker.getFirstAttribute("schoolEmail"));
        if (school.length() > 255 || !org.keycloak.utils.EmailValidationUtil.isValidEmail(school)
                || school.indexOf('@') != school.lastIndexOf('@') || school.indexOf('"') >= 0
                || !(school.endsWith("@std.yildiz.edu.tr") || school.endsWith("@yildiz.edu.tr"))) return false;
        BrokeredIdentityContext live = broker.deserialize(context.getSession(), context.getAuthenticationSession());
        // The native callback must use our transaction guard. An ordinary oidc provider is not safe here.
        return live.getIdpConfig().isEnabled() && live.getIdp() instanceof SkyMicrosoftIdentityProvider
                && !BrokerLinkState.text(live.getFirstName()).isBlank()
                && !BrokerLinkState.text(live.getLastName()).isBlank();
    }

    private void select(AuthenticationFlowContext context, String raw, boolean password) {
        String identifier = raw == null ? "" : raw.strip();
        if (identifier.isBlank() || identifier.length() > 255) {
            page(context, "identifier", "invalid_identifier");
            return;
        }
        if (!EmailCodeAuthenticator.claimRequestBudgets(context)) {
            page(context, "identifier", "rate_limited");
            return;
        }
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        if (context.getUser() != null) {
            // A person proven earlier stays selected until a new start (Keycloak 26.8.3): a new
            // identifier begins there, never on top of them.
            BrokerLinkState.restart(context, "identifier", identifier, "try_again");
            return;
        }
        BrokerLinkProofs proofs = new BrokerLinkProofs(context.getSession().singleUseObjects());
        proofs.discardCode(auth.getAuthNote(BrokerLinkState.CODE));
        proofs.discardProof(auth.getAuthNote(BrokerLinkState.PROOF));
        auth.removeAuthNote(AuthenticationProcessor.AUTHN_CREDENTIALS);
        auth.removeAuthNote(AbstractUsernameFormAuthenticator.USER_SET_BEFORE_USERNAME_PASSWORD_AUTH);
        auth.removeAuthNote(org.keycloak.services.managers.AuthenticationManager.PASSWORD_VALIDATED);
        auth.removeAuthNote(AbstractIdpAuthenticator.EXISTING_USER_INFO);
        auth.removeAuthNote(BrokerLinkState.REQUIRED);
        auth.removeAuthNote(BrokerLinkState.PROOF);
        auth.removeAuthNote(BrokerLinkState.OTP);
        UserModel target = resolve(context, identifier);
        String primary = target == null ? "" : BrokerLinkState.normal(target.getEmail());
        auth.setAuthNote(BrokerLinkState.IDENTIFIER, identifier);
        auth.setAuthNote(BrokerLinkState.TARGET, target == null ? "" : target.getId());
        auth.setAuthNote(BrokerLinkState.PRIMARY, primary);
        auth.setAuthNote(BrokerLinkState.DEADLINE, Integer.toString(Time.currentTime() + LoginCodes.TTL_SECONDS));
        if (password) {
            auth.setAuthNote(BrokerLinkState.STAGE, "password");
            password(context).authenticate(nativeContext(context, () -> firstFactor(context, "password_or_passkey")));
            return;
        }
        String addressKey = primary.isBlank() ? BrokerLinkState.normal(identifier) : primary;
        boolean within = EmailCodeAuthenticator.claimAddressBudgets(context, addressKey);
        String ceiling = target == null ? null : EmailCodeAuthenticator.accountCeilingKey(context, target.getId());
        boolean mailable = within && target != null && !primary.isBlank()
                && !budgets.pastCeiling(context, ceiling);
        LoginCodeFailureCounter.Guard persistent = mailable
                ? failures.lock(context.getSession(), context.getRealm(), target.getId()) : null;
        if (mailable && (persistent == null || persistent.blocked())) mailable = false;
        BrokerLinkProofs.Binding binding = BrokerLinkState.binding(context, broker(context), mailable ? target : null);
        String handle = BrokerLinkState.handle();
        String code = proofs.issueCode(handle, binding);
        auth.setAuthNote(BrokerLinkState.CODE, handle);
        auth.setAuthNote(BrokerLinkState.SENT, Integer.toString(Time.currentTime()));
        auth.setAuthNote(BrokerLinkState.STAGE, "code");
        // A suppressed or unknown target holds a dummy code and is indistinguishable on the page.
        if (!mailable) auth.setAuthNote(BrokerLinkState.TARGET, "");
        if (mailable) {
            mail.sendCode(context, target, primary, code, "link");
            budgets.countTowardTheDailyBudget(context);
        }
        page(context, "code", null);
    }

    private UserModel resolve(AuthenticationFlowContext context, String identifier) {
        LoginIdentifiers.Match match = LoginIdentifiers.resolve(context.getSession(), context.getRealm(),
                settings.ytuIdpAlias(), identifier);
        UserModel target = match instanceof LoginIdentifiers.Person person ? person.user() : null;
        return eligible(context, target) ? target : null;
    }

    static boolean eligible(AuthenticationFlowContext context, UserModel target) {
        if (target == null || !target.isEnabled() || target.getServiceAccountClientLink() != null
                || context.getRealm().isDuplicateEmailsAllowed()
                || AuthenticatorUtils.getDisabledByBruteForceEventError(context, target) != null) return false;
        SerializedBrokeredIdentityContext broker = broker(context);
        if (broker == null) return false;
        FederatedIdentityModel current = context.getSession().users().getFederatedIdentity(context.getRealm(), target,
                broker.getIdentityProviderId());
        if (current != null) return false; // No override/replacement of another Microsoft identity.
        UserModel owner = context.getSession().users().getUserByFederatedIdentity(context.getRealm(),
                new FederatedIdentityModel(broker.getIdentityProviderId(), broker.getId(), broker.getUsername()));
        return owner == null;
    }

    private UserModel target(AuthenticationFlowContext context) {
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        String id = auth.getAuthNote(BrokerLinkState.TARGET);
        if (id == null || id.isBlank()) return null;
        UserModel target = resolve(context, auth.getAuthNote(BrokerLinkState.IDENTIFIER));
        return target != null && id.equals(target.getId())
                && BrokerLinkState.normal(target.getEmail()).equals(auth.getAuthNote(BrokerLinkState.PRIMARY))
                ? target : null;
    }

    private void verifyCode(AuthenticationFlowContext context, String typed) {
        String code = LoginCodes.codeFromInput(typed);
        if (code == null) { page(context, "code", "malformed_code"); return; }
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        BrokerLinkProofs proofs = new BrokerLinkProofs(context.getSession().singleUseObjects());
        UserModel target = target(context);
        String ceiling = target == null ? null : EmailCodeAuthenticator.accountCeilingKey(context, target.getId());
        boolean pastCeiling = target != null && budgets.pastCeiling(context, ceiling);
        LoginCodeFailureCounter.Guard persistent = target == null ? null
                : failures.lock(context.getSession(), context.getRealm(), target.getId());
        boolean persistentBlocked = target != null && (persistent == null || persistent.blocked());
        boolean suppressed = pastCeiling || persistentBlocked;
        SingleUseCodes.Result result = suppressed ? proofs.spendTry(auth.getAuthNote(BrokerLinkState.CODE))
                : proofs.confirmCode(auth.getAuthNote(BrokerLinkState.CODE), code,
                BrokerLinkState.binding(context, broker(context), target));
        if (result.status() == SingleUseCodes.Status.CONFIRMED && target != null) {
            context.setUser(target);
            firstFactor(context, "email_code");
        } else {
            if (result.status() == SingleUseCodes.Status.WRONG_CODE && target != null) {
                if (!suppressed && persistent != null && persistent.wrongCode()) {
                    mail.consecutiveAlarm(context, LoginCodeFailureCounter.LIMIT);
                }
                if (context.getRealm().isBruteForceProtected()) context.getProtector().failedLogin(context.getRealm(),
                        target, context.getConnection(), context.getUriInfo(), null);
                if (!suppressed) budgets.countTowardTheCeiling(context, target, ceiling);
            }
            page(context, "code", result.status() == SingleUseCodes.Status.WRONG_CODE ? "wrong_code" : "code_expired");
        }
    }

    private void firstFactor(AuthenticationFlowContext context, String method) {
        UserModel selected = target(context);
        if (selected == null || context.getUser() == null || !selected.getId().equals(context.getUser().getId())) {
            if (context.getUser() != null) {
                startAgain(context, "try_again");
                return;
            }
            page(context, "identifier", "try_again");
            return;
        }
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        auth.setAuthNote(BrokerLinkState.METHOD, method);
        String otp = BrokerLinkState.otpSnapshot(selected);
        auth.setAuthNote(BrokerLinkState.OTP, otp);
        if (!otp.isEmpty()) {
            auth.setAuthNote(BrokerLinkState.STAGE, "otp");
            otp(context, false);
        } else complete(context);
    }

    private void otp(AuthenticationFlowContext context, boolean action) {
        // Before the code is looked at: the answer after the ten minutes does not depend on it.
        UserModel selected = stillLinkable(context);
        if (selected == null) return;
        context.setUser(selected);
        AuthenticationFlowContext delegated = nativeContext(context, () -> complete(context));
        OTPFormAuthenticator otp = new OTPFormAuthenticator();
        if (action) otp.action(delegated); else otp.authenticate(delegated);
    }

    private void complete(AuthenticationFlowContext context) {
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        UserModel selected = stillLinkable(context);
        if (selected == null) return;
        String refusal = YtuLinkGuard.refusalToChoose(context.getSession(), context.getRealm(), selected, broker(context));
        if (YtuLinkGuard.SCHOOL_EMAIL_IN_USE.equals(refusal)) {
            // A third account has proven the address Microsoft has just confirmed: that is the one to choose.
            BrokerLinkState.restart(context, "identifier",
                    BrokerLinkState.normal(broker(context).getFirstAttribute("schoolEmail")), SCHOOL_EMAIL_IN_USE);
            return;
        }
        if (refusal != null) {
            startAgain(context, "try_again");
            return;
        }
        if ("email_code".equals(auth.getAuthNote(BrokerLinkState.METHOD))) {
            LoginCodeFailureCounter.Guard persistent = failures.lock(context.getSession(), context.getRealm(), selected.getId());
            if (persistent == null || persistent.blocked()) {
                startAgain(context, "try_again");
                return;
            }
        }
        String handle = BrokerLinkState.handle();
        new BrokerLinkProofs(context.getSession().singleUseObjects()).issueProof(handle,
                BrokerLinkState.binding(context, broker(context), selected), auth.getAuthNote(BrokerLinkState.OTP),
                auth.getAuthNote(BrokerLinkState.METHOD), deadline(auth));
        auth.setAuthNote(BrokerLinkState.PROOF, handle);
        auth.setAuthNote(BrokerLinkState.REQUIRED, "true");
        auth.setAuthNote(BrokerLinkState.STAGE, "proven");
        setCandidate(auth, selected);
        // None of the following writes changes the account. Keycloak's callback performs the link.
        SerializedBrokeredIdentityContext broker = broker(context);
        auth.setAuthNote(BrokerLinkState.ORIGINAL_EMAIL, BrokerLinkState.text(broker.getEmail()));
        broker.setEmail(null);
        broker.saveToAuthenticationSession(auth, AbstractIdpAuthenticator.BROKERED_CONTEXT_NOTE);
        auth.removeAuthNote(PersonalEmailOffer.SCHEDULED_NOTE);
        auth.removeRequiredAction(PersonalEmailOffer.PROVIDER_ID);
        context.setUser(selected);
        context.success();
    }

    /**
     * The target while its link can still be finished, or null after starting again at the
     * identifier: the ten minutes since the account was chosen are over, or the target or its second
     * factor changed meanwhile. An error page here would come back on every reload, with no way on
     * but a new account.
     */
    private UserModel stillLinkable(AuthenticationFlowContext context) {
        AuthenticationSessionModel auth = context.getAuthenticationSession();
        if (deadline(auth) <= Time.currentTime()) {
            startAgain(context, EXPIRED);
            return null;
        }
        UserModel selected = target(context);
        if (selected == null || !BrokerLinkState.otpSnapshot(selected).equals(auth.getAuthNote(BrokerLinkState.OTP))) {
            startAgain(context, "try_again");
            return null;
        }
        return selected;
    }

    /** When the chosen account has to be proven; a missing or broken note counts as over. */
    private static int deadline(AuthenticationSessionModel auth) {
        try { return Integer.parseInt(auth.getAuthNote(BrokerLinkState.DEADLINE)); }
        catch (NumberFormatException invalid) { return 0; }
    }

    private static void startAgain(AuthenticationFlowContext context, String error) {
        BrokerLinkState.restart(context, "identifier",
                context.getAuthenticationSession().getAuthNote(BrokerLinkState.IDENTIFIER), error);
    }

    /**
     * Names the proven person to Keycloak's own steps. Never written before every factor is proven:
     * Keycloak's forgotten-password page selects the person this note names.
     */
    private static void setCandidate(AuthenticationSessionModel auth, UserModel selected) {
        auth.setAuthNote(AbstractIdpAuthenticator.EXISTING_USER_INFO,
                new ExistingUserInfo(selected.getId(), UserModel.USERNAME, selected.getUsername()).serialize());
    }

    static SerializedBrokeredIdentityContext broker(AuthenticationFlowContext context) {
        return SerializedBrokeredIdentityContext.readFromAuthenticationSession(context.getAuthenticationSession(),
                AbstractIdpAuthenticator.BROKERED_CONTEXT_NOTE);
    }

    private int secondsUntilResend(AuthenticationFlowContext context) {
        try { return Math.max(0, Integer.parseInt(context.getAuthenticationSession().getAuthNote(BrokerLinkState.SENT))
                + 60 - Time.currentTime()); }
        catch (RuntimeException malformed) { return 0; }
    }

    private void page(AuthenticationFlowContext context, String stage, String error) {
        LoginFormsProvider form = context.form().setAttribute("skyExistingAccountStage", stage)
                .setAttribute("skyExistingAccountIdentifier",
                        BrokerLinkState.text(context.getAuthenticationSession().getAuthNote(BrokerLinkState.IDENTIFIER)))
                .setAttribute("skyExistingAccountResendAfter", Integer.toString(secondsUntilResend(context)));
        if (error != null) form.setAttribute("skyExistingAccountError", error);
        if ("question".equals(stage)) {
            form.setAttribute("skyExistingAccountSchoolCandidate", schoolCandidate(context) != null);
        }
        context.challenge(form.createForm(TEMPLATE));
    }

    private UserModel schoolCandidate(AuthenticationFlowContext context) {
        String school = BrokerLinkState.normal(broker(context).getFirstAttribute("schoolEmail"));
        UserModel candidate = resolve(context, school);
        return candidate != null && school.equals(BrokerLinkState.normal(candidate.getFirstAttribute("personalEmail")))
                ? candidate : null;
    }

    private IdpUsernamePasswordForm password(AuthenticationFlowContext context) {
        return new IdpUsernamePasswordForm(context.getSession()) {
            @Override
            protected boolean validateForm(AuthenticationFlowContext current, MultivaluedMap<String, String> data) {
                // Before the target is looked up: the answer does not depend on the typed address.
                if (startedAgainBecauseSomebodyIsSelected(current)) return false;
                AuthenticationSessionModel auth = current.getAuthenticationSession();
                UserModel selected = passwordTarget(current);
                if (selected == null) {
                    // Nobody to check: the native form's unknown-user answer (dummy hash, generic error).
                    auth.setAuthNote(USER_SET_BEFORE_USERNAME_PASSWORD_AUTH, "true");
                    return super.validateForm(current, data);
                }
                // The native form's lookup understands the username and e-mail, not a proven
                // personalEmail alias, and Keycloak (26.8.3) selects a person only once their
                // password is right, never clearing them again. So the native form checks the
                // already resolved target by its username: a wrong password selects nobody, and
                // brute force, dummy hashing and the errors stay Keycloak's. The page and the
                // attempted username keep only the person's own input.
                auth.removeAuthNote(USER_SET_BEFORE_USERNAME_PASSWORD_AUTH);
                String identifier = BrokerLinkState.text(auth.getAuthNote(BrokerLinkState.IDENTIFIER));
                String rememberMe = auth.getAuthNote(Details.REMEMBER_ME);
                MultivaluedMap<String, String> pinned = new MultivaluedHashMap<>(data);
                pinned.putSingle(AuthenticationManager.FORM_USERNAME, selected.getUsername());
                pinned.remove("rememberMe");
                boolean valid;
                try {
                    valid = super.validateForm(current, pinned);
                } finally {
                    auth.setAuthNote(ATTEMPTED_USERNAME, identifier);
                    // This page has no remember-me choice; the one made before it stays.
                    if (rememberMe == null) auth.removeAuthNote(Details.REMEMBER_ME);
                    else auth.setAuthNote(Details.REMEMBER_ME, rememberMe);
                }
                if (!valid && current.getStatus() == FlowStatus.FAILURE_CHALLENGE
                        && current.getError() == AuthenticationFlowError.INVALID_CREDENTIALS
                        && KeycloakModelUtils.findUserByNameOrEmail(current.getSession(), current.getRealm(),
                        identifier) == null) {
                    // Keycloak counts a wrong password against the person its attempted username
                    // names. The person's own input names nobody there, so count it here, once.
                    failedLogin(current, selected);
                }
                return valid;
            }

            @Override
            public void authenticate(AuthenticationFlowContext current) {
                if (!startedAgainBecauseSomebodyIsSelected(current)) super.authenticate(current);
            }

            /**
             * Until a credential proves the target, nobody is selected: passkey discovery stays
             * unidentified and cannot expose the target's credential names or canonical username. With
             * somebody selected without a credential the flow starts again at the identifier.
             */
            private boolean startedAgainBecauseSomebodyIsSelected(AuthenticationFlowContext current) {
                if (current.getUser() == null) return false;
                startAgain(current, "try_again");
                return true;
            }

            @Override
            protected LoginFormsProvider setupForm(AuthenticationFlowContext current, MultivaluedMap<String, String> data,
                                                   Optional<UserModel> existing) {
                // A form is only ever shown with nobody selected (a person is selected only when a
                // credential proves them), so the form provider cannot expose target credentials.
                if (current.getUser() != null) {
                    throw new AuthenticationFlowException(AuthenticationFlowError.USER_CONFLICT);
                }
                // The stock form fills the canonical username, and the native lookup wrote it to the
                // attempted username. Only the person's own input is echoed, before the page renders.
                String identifier = BrokerLinkState.text(current.getAuthenticationSession()
                        .getAuthNote(BrokerLinkState.IDENTIFIER));
                current.getAuthenticationSession().setAuthNote(ATTEMPTED_USERNAME, identifier);
                LoginFormsProvider form = super.setupForm(current, data, Optional.empty());
                data.putSingle("username", identifier);
                return form.setFormData(data);
            }
        };
    }

    /**
     * The target the native password form checks by username, or nobody. Keycloak's lookup of a
     * username that contains '@' tries the e-mail first, so a username equal to another person's
     * Primary e-mail finds that other person: the target is then refused like an unknown input, as the
     * sign-in form refuses it ({@code SkyUsernamePasswordForm#usernameFindsTheSamePerson}).
     */
    private UserModel passwordTarget(AuthenticationFlowContext context) {
        UserModel selected = target(context);
        return selected != null && usernameFindsTheSamePerson(context, selected) ? selected : null;
    }

    private static boolean usernameFindsTheSamePerson(AuthenticationFlowContext context, UserModel user) {
        UserModel found = KeycloakModelUtils.findUserByNameOrEmail(context.getSession(), context.getRealm(),
                user.getUsername());
        return found != null && found.getId().equals(user.getId());
    }

    /** What Keycloak's flow does for the person a wrong password names: its brute-force protector. */
    private static void failedLogin(AuthenticationFlowContext context, UserModel user) {
        RealmModel realm = context.getRealm();
        if (!realm.isBruteForceProtected()) return;
        KeycloakSession session = context.getSession();
        String category = org.keycloak.services.managers.AuthenticationManager.getAuthenticationCategory(
                session, context.getExecution().getAuthenticator());
        context.getProtector().failedLogin(realm, user, context.getConnection(),
                session.getContext().getHttpRequest().getUri(), category == null ? null : java.util.Set.of(category));
    }

    /** Native credential/OTP validation stays native; only completion is held for the next factor. */
    private AuthenticationFlowContext nativeContext(AuthenticationFlowContext delegate, Runnable success) {
        return (AuthenticationFlowContext) Proxy.newProxyInstance(AuthenticationFlowContext.class.getClassLoader(),
                new Class<?>[]{AuthenticationFlowContext.class}, (proxy, method, args) -> {
                    if (method.getName().equals("success")) {
                        UserModel authenticated = delegate.getUser();
                        boolean sameTarget = authenticated != null && authenticated.getId().equals(
                                delegate.getAuthenticationSession().getAuthNote(BrokerLinkState.TARGET));
                        if (sameTarget && args != null && args.length == 1 && args[0] instanceof String category) {
                            AuthenticatorUtil.addAuthCredential(delegate.getAuthenticationSession(), category);
                        }
                        success.run();
                        return null;
                    }
                    if (method.getName().equals("form")) return delegate.form().setAttribute(ESCAPE_ATTRIBUTE, true);
                    try { return method.invoke(delegate, args); }
                    catch (InvocationTargetException wrapped) { throw wrapped.getCause(); }
                });
    }

    private static final class NativeDuplicate extends IdpCreateUserIfUniqueAuthenticator {
        boolean exists(AuthenticationFlowContext context, SerializedBrokeredIdentityContext serialized,
                       BrokeredIdentityContext live) {
            String username = getUsername(context, serialized, live);
            return username != null && checkExistingUser(context, username, serialized, live) != null;
        }
    }

    @Override public boolean requiresUser() { return false; }
    @Override public boolean configuredFor(KeycloakSession session, RealmModel realm, UserModel user) { return true; }
    @Override public void setRequiredActions(KeycloakSession session, RealmModel realm, UserModel user) { }
    @Override public void close() { }
}
