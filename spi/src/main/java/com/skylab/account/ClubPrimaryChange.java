package com.skylab.account;

import com.skylab.account.EmailResource.PrimaryChoice;
import com.skylab.account.PendingEmailChanges.Waiting;
import com.skylab.account.SignInPersonalEmail.Next;
import com.skylab.account.SignInPersonalEmail.Stage;
import jakarta.ws.rs.core.MultivaluedMap;
import jakarta.ws.rs.core.Response;
import org.keycloak.Config;
import org.keycloak.authentication.InitiatedActionSupport;
import org.keycloak.authentication.RequiredActionContext;
import org.keycloak.authentication.RequiredActionFactory;
import org.keycloak.authentication.RequiredActionProvider;
import org.keycloak.events.Details;
import org.keycloak.events.EventBuilder;
import org.keycloak.forms.login.LoginFormsProvider;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.sessions.AuthenticationSessionModel;

/**
 * {@code sky-club-primary}: "Birincil e-postanı değiştir". A person whose Primary e-mail is on the
 * club's domain ({@link ClubEmail#isClubDomain}: {@code yildizskylab.com} and its subdomains) gets
 * account mail (reset links, codes, security notices) in the club's shared mailbox, which the whole
 * board reads. No address there becomes a Primary e-mail any more (ADR-0100's addendum of
 * 2026-12-03, decision 7); an account that had one before the rule keeps its value and meets this
 * page at its next sign-in, before every other page, and cannot go on until the Primary e-mail is off
 * the club's domain (Microsoft's "update your security info" interrupt).
 *
 * <p>The page offers the person's own addresses that Account center would let them choose
 * ({@link EmailResource#choosePrimary} gives {@code APPLY}): the School e-mail of a Verified YTÜ
 * account and a proven Personal e-mail, neither on the club's domain. Choosing one writes it as the
 * Primary e-mail through Account center's write ({@link PrimaryEmail#write}: the final ownership check
 * under the transaction lock, {@code emailVerified=true}, an {@code UPDATE_EMAIL} event). Without one,
 * or instead of one, the person adds a new Personal e-mail with a six-digit code on the same page
 * (the first-login offer's rules and budgets, {@link SignInPersonalEmail}); the proven address becomes
 * the Primary e-mail at once. There is no "skip": any other answer shows the page again. The page
 * never shows the club address.
 *
 * <p>Nobody schedules it and nothing is written to the user: {@link #evaluateTriggers}, which Keycloak
 * runs for every enabled required action on every login (a password, passkey, Login code or YTÜ
 * login, an SSO login of another application), puts it on the sign-in session while the Primary
 * e-mail is on the club's domain. Keycloak runs a sign-in's required actions in priority order, the
 * user's and the session's together ({@code AuthenticationManager.getApplicableRequiredActionsSorted}
 * in 26.7.4), so with the lowest priority of the realm it comes first; the reconciler
 * ({@code KEYCLOAK_CLUB_PRIMARY_CHANGE=on}) gives it that. As with Keycloak's own required actions, a
 * passive login ({@code prompt=none}) then ends in {@code interaction_required} and a direct grant in
 * "Account is not fully set up"; an application-initiated action ({@code kc_action}) runs after it.
 * Once the Primary e-mail is off the club's domain the trigger no longer fires, so the page never
 * comes again. A service account never gets it. It cannot be requested with {@code kc_action}.
 * Turning the realm's required action off ({@code KEYCLOAK_CLUB_PRIMARY_CHANGE=off}) is the rollback.
 */
public final class ClubPrimaryChange implements RequiredActionProvider, RequiredActionFactory {

    public static final String PROVIDER_ID = "sky-club-primary";
    static final String TEMPLATE = "sky-club-primary.ftl";
    /** {@code --spi-required-action-sky-club-primary-ytu-idp-alias}, then {@code SKY_ACCOUNT_YTU_IDP_ALIAS}, then OBS. */
    static final String YTU_IDP_ALIAS_CONFIG = "ytu-idp-alias";

    /** The handle of this session's code in {@link PendingEmailChanges#forLoginSessions}. */
    static final String HANDLE_NOTE = "sky-club-primary.handle";
    /** Present once the "shown" event was written for this session. */
    static final String SHOWN_NOTE = "sky-club-primary.shown";
    /** The event detail: shown, code_sent, school, personal, added (and the code's errors). */
    static final String EVENT_DETAIL = "sky_club_primary";

    static final String ACTION_PARAM = "sky-club-primary-action";
    static final String ADDRESS_PARAM = "address";
    static final String CODE_PARAM = "code";
    static final String SCHOOL = "school";
    static final String PERSONAL = "personal";
    static final String SEND = "send";
    static final String VERIFY = "verify";
    static final String CHANGE = "change";
    /** The event detail value when a new Personal e-mail was proven and became the Primary e-mail. */
    static final String ADDED = "added";

    static final String STAGE_ATTRIBUTE = "skyClubPrimaryStage";
    static final String SCHOOL_ATTRIBUTE = "skyClubPrimarySchool";
    static final String PERSONAL_ATTRIBUTE = "skyClubPrimaryPersonal";
    static final String ADDRESS_ATTRIBUTE = "skyClubPrimaryAddress";
    static final String ERROR_ATTRIBUTE = "skyClubPrimaryError";
    static final String ATTEMPTS_LEFT_ATTRIBUTE = "skyClubPrimaryAttemptsLeft";
    static final String CODE_MINUTES_ATTRIBUTE = "skyClubPrimaryCodeMinutes";

    /** The page's stages: the choices with the address field, and the code. */
    static final String CHOOSE_STAGE = "choose";
    static final String CODE_STAGE = "code";
    /** The page's own error besides the code's ({@link SignInPersonalEmail.Problem}): the choice is gone. */
    static final String CHOICE_UNAVAILABLE = "choice_unavailable";
    /** Another account took a chosen address meanwhile (the code's word for it). */
    static final String EMAIL_TAKEN = SignInPersonalEmail.Problem.TAKEN.value;

    private static final SignInPersonalEmail CODE =
            new SignInPersonalEmail(HANDLE_NOTE, PROVIDER_ID, EVENT_DETAIL, "The club-domain Primary e-mail step");

    private volatile String ytuIdpAlias = LoginIdentifiers.ytuIdpAlias(null);

    /** The addresses the page offers: each is null when the person has none Account center would apply. */
    record Choices(String school, String personal) {

        static Choices of(KeycloakSession session, RealmModel realm, UserModel user, String ytuIdpAlias) {
            String school = normalised(user.getFirstAttribute(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE));
            boolean verifiedYtu = school != null
                    && session.users().getFederatedIdentity(realm, user, ytuIdpAlias) != null;
            String personal = normalised(user.getFirstAttribute(IdentityResource.PERSONAL_EMAIL_ATTRIBUTE));
            return new Choices(
                    offered(school, verifiedYtu, user),
                    offered(personal, IdentityResource.isPersonalEmailVerified(user), user));
        }

        /** Account center's rule ({@link EmailResource#choosePrimary}): only an address it would write. */
        private static String offered(String address, boolean proven, UserModel user) {
            return EmailResource.choosePrimary(address, proven, user.getEmail(), user.isEmailVerified()) == PrimaryChoice.APPLY
                    ? address : null;
        }
    }

    /**
     * Whether the page is due: the person (not a service account) has a Primary e-mail on the club's
     * domain. The same test keeps account mail that would land in the club's shared mailbox from going
     * there before the step ran (the reset-password step, Login codes, Sudo mode's e-mail code).
     */
    public static boolean due(UserModel user) {
        if (user == null || user.getServiceAccountClientLink() != null) {
            return false;
        }
        String email = user.getEmail();
        return email != null && !email.isBlank() && ClubEmail.isClubDomain(email.trim());
    }

    @Override
    public void evaluateTriggers(RequiredActionContext context) {
        AuthenticationSessionModel authSession = context.getAuthenticationSession();
        if (authSession != null && due(context.getUser())) {
            authSession.addRequiredAction(PROVIDER_ID);
        }
    }

    @Override
    public void requiredActionChallenge(RequiredActionContext context) {
        if (!due(context.getUser())) {
            // The Primary e-mail moved meanwhile (another tab, Account center), or an administrator
            // put the action on a person it does not concern: nothing to ask.
            forget(context);
            context.success();
            return;
        }
        AuthenticationSessionModel authSession = context.getAuthenticationSession();
        if (authSession.getAuthNote(SHOWN_NOTE) == null) {
            authSession.setAuthNote(SHOWN_NOTE, Boolean.TRUE.toString());
            CODE.event(context, "shown").success();
        }
        Waiting waiting = CODE.waiting(context);
        context.challenge(waiting == null
                ? page(context, Stage.ADDRESS, null, null, null)
                : page(context, Stage.CODE, waiting.address(), null, null));
    }

    @Override
    public void processAction(RequiredActionContext context) {
        if (!due(context.getUser())) {
            forget(context);
            context.success();
            return;
        }
        MultivaluedMap<String, String> form = context.getHttpRequest().getDecodedFormParameters();
        String action = form == null ? null : form.getFirst(ACTION_PARAM);
        if (SCHOOL.equals(action) || PERSONAL.equals(action)) {
            choose(context, action);
        } else if (SEND.equals(action)) {
            show(context, CODE.send(context, form.getFirst(ADDRESS_PARAM)));
        } else if (VERIFY.equals(action)) {
            Next next = CODE.verify(context, form.getFirst(CODE_PARAM));
            if (next.isProven()) {
                makePrimary(context, next.proven(), ADDED);
            } else {
                show(context, next);
            }
        } else if (CHANGE.equals(action)) {
            CODE.discard(context);
            context.challenge(page(context, Stage.ADDRESS, null, null, null));
        } else {
            // No skip: whatever else is posted, the page comes again.
            requiredActionChallenge(context);
        }
    }

    /** One of the offered addresses, checked again now: it becomes the Primary e-mail. */
    private void choose(RequiredActionContext context, String which) {
        Choices choices = Choices.of(context.getSession(), context.getRealm(), context.getUser(), ytuIdpAlias);
        String chosen = SCHOOL.equals(which) ? choices.school() : choices.personal();
        if (chosen == null) {
            context.challenge(page(context, Stage.ADDRESS, null, CHOICE_UNAVAILABLE, null));
            return;
        }
        makePrimary(context, chosen, which);
    }

    private void makePrimary(RequiredActionContext context, String address, String what) {
        EventBuilder event = context.getEvent().clone()
                .detail(Details.CUSTOM_REQUIRED_ACTION, PROVIDER_ID)
                .detail(EVENT_DETAIL, what);
        switch (PrimaryEmail.write(context.getSession(), context.getRealm(), context.getUser(), address, event)) {
            case WRITTEN, UNCHANGED -> {
                forget(context);
                context.getEvent().detail(EVENT_DETAIL, what);
                context.success();
            }
            case TAKEN -> context.challenge(page(context, Stage.ADDRESS, null, EMAIL_TAKEN, null));
            case CLUB_DOMAIN -> context.challenge(page(context, Stage.ADDRESS, null, CHOICE_UNAVAILABLE, null));
        }
    }

    /** Everything the page kept on this sign-in session. */
    private static void forget(RequiredActionContext context) {
        CODE.discard(context);
        context.getAuthenticationSession().removeAuthNote(SHOWN_NOTE);
    }

    /** The page {@link SignInPersonalEmail} says comes next. */
    private void show(RequiredActionContext context, Next next) {
        context.challenge(page(context, next.stage(), next.address(),
                next.problem() == null ? null : next.problem().value, next.attemptsLeft()));
    }

    /**
     * The page: on the choose stage the offered addresses and the address field, on the code stage the
     * code field. An address on the club's domain is never put on it, not even one the person typed.
     */
    private Response page(RequiredActionContext context, Stage stage, String address, String problem,
            Integer attemptsLeft) {
        LoginFormsProvider form = context.form()
                .setAttribute(STAGE_ATTRIBUTE, stage == Stage.CODE ? CODE_STAGE : CHOOSE_STAGE)
                .setAttribute(CODE_MINUTES_ATTRIBUTE, Integer.toString(PendingEmailChanges.TTL_SECONDS / 60));
        if (stage != Stage.CODE) {
            Choices choices = Choices.of(context.getSession(), context.getRealm(), context.getUser(), ytuIdpAlias);
            if (choices.school() != null) {
                form.setAttribute(SCHOOL_ATTRIBUTE, choices.school());
            }
            if (choices.personal() != null) {
                form.setAttribute(PERSONAL_ATTRIBUTE, choices.personal());
            }
        }
        if (address != null && !ClubEmail.isClubDomain(address)) {
            form.setAttribute(ADDRESS_ATTRIBUTE, address);
        }
        if (problem != null) {
            form.setAttribute(ERROR_ATTRIBUTE, problem);
        }
        if (attemptsLeft != null) {
            form.setAttribute(ATTEMPTS_LEFT_ATTRIBUTE, Integer.toString(attemptsLeft));
        }
        return form.createForm(TEMPLATE);
    }

    private static String normalised(String value) {
        return value == null || value.isBlank() ? null : PersonalEmailProof.normalise(value);
    }

    @Override
    public InitiatedActionSupport initiatedActionSupport() {
        return InitiatedActionSupport.NOT_SUPPORTED;
    }

    @Override
    public String getDisplayText() {
        return "SKY LAB Primary e-mail off the club domain";
    }

    @Override
    public RequiredActionProvider create(KeycloakSession session) {
        return this;
    }

    @Override
    public String getId() {
        return PROVIDER_ID;
    }

    @Override
    public void init(Config.Scope config) {
        ytuIdpAlias = LoginIdentifiers.ytuIdpAlias(config == null ? null : config.get(YTU_IDP_ALIAS_CONFIG));
        // The club's domain (SKY_CLUB_EMAIL_DOMAIN): a malformed value stops the server here, not a sign-in.
        ClubEmail.domain();
    }

    @Override
    public void postInit(KeycloakSessionFactory factory) {
        // no-op
    }

    @Override
    public void close() {
        // no-op
    }
}
