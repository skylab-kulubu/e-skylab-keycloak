package com.skylab.account;

import com.skylab.account.PendingEmailChanges.Outcome;
import com.skylab.account.PendingEmailChanges.Waiting;
import org.jboss.logging.Logger;
import org.keycloak.authentication.RequiredActionContext;
import org.keycloak.common.util.Base64Url;
import org.keycloak.common.util.SecretGenerator;
import org.keycloak.common.util.Time;
import org.keycloak.events.Details;
import org.keycloak.events.Errors;
import org.keycloak.events.EventBuilder;
import org.keycloak.events.EventType;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.sessions.AuthenticationSessionModel;

import java.util.List;

/**
 * Proving a Personal e-mail with a six-digit code inside a sign-in, the part the two required actions
 * that do it share: the offer at the end of a first YTÜ login ({@link PersonalEmailOffer}) and the
 * step that moves a Primary e-mail off the club's domain ({@link ClubPrimaryChange}). The address
 * rule, the mail and the proof are Account center's ({@link PersonalEmailVerification}); the code is
 * ADR-0044's (six digits, ten minutes, five wrong tries, single use, only a salted hash stored,
 * {@link PendingEmailChanges#forLoginSessions}), valid only in the sign-in session that asked for it:
 * the store entry is keyed by a random handle kept in an authentication note of that session.
 *
 * <p>Sending is limited per sign-in session, per IP class, overall and per address, in that order
 * ({@link #budgets}); both actions spend the same budgets. The IP itself is never stored: its /24 or
 * /64 class enters a budget key only as an HMAC under a sub-key of the realm's HMAC key, held in
 * memory until the clock hour ends. Like Account center, the page says when another account already
 * uses the address, and only after the budgets were charged.
 *
 * <p>Each action keeps its own handle note, provider id (its events) and event detail; the page is
 * its own: this class only says what the page shows next ({@link Next}).
 */
final class SignInPersonalEmail {

    /** Which part of the page is shown. */
    enum Stage {
        ADDRESS("address"), CODE("code");

        final String value;

        Stage(String value) {
            this.value = value;
        }
    }

    /** The page's error codes; the theme turns each into one sentence. */
    enum Problem {
        INVALID_ADDRESS("invalid_address"),
        OWN_ADDRESS("own_address"),
        SCHOOL_DOMAIN("email_school_domain"),
        CLUB_DOMAIN("email_club_domain"),
        TAKEN("email_taken"),
        RATE_LIMITED("rate_limited"),
        NOT_SENT("email_not_sent"),
        MALFORMED_CODE("malformed_code"),
        WRONG_CODE("wrong_code"),
        CODE_EXPIRED("code_expired"),
        TOO_MANY_TRIES("too_many_tries");

        final String value;

        Problem(String value) {
            this.value = value;
        }
    }

    /**
     * What comes next: the page's stage with the address to show, a problem and the tries left, or,
     * once the right code was typed and the address is still free, the address just proven
     * ({@code proven}; the {@code personalEmail} record is written by then).
     */
    record Next(Stage stage, String address, Problem problem, Integer attemptsLeft, String proven) {

        static Next page(Stage stage, String address, Problem problem, Integer attemptsLeft) {
            return new Next(stage, address, problem, attemptsLeft, null);
        }

        static Next provenAddress(String address) {
            return new Next(null, address, null, null, address);
        }

        boolean isProven() {
            return proven != null;
        }
    }

    /** A sending budget and the key this request spends it under. */
    record Budget(RateLimiter.Limit limit, String key) {
    }

    private static final Logger LOG = Logger.getLogger(SignInPersonalEmail.class);
    private static final int HANDLE_BYTES = 32;

    private final String handleNote;
    private final String providerId;
    private final String eventDetail;
    private final String logName;

    /**
     * @param handleNote  the authentication note holding this session's handle
     * @param providerId  the required action, named in its events
     * @param eventDetail the event detail that counts what happened (code_sent, wrong_code, ...)
     * @param logName     how a log line names the page, e.g. "The first-login personal e-mail offer"
     */
    SignInPersonalEmail(String handleNote, String providerId, String eventDetail, String logName) {
        this.handleNote = handleNote;
        this.providerId = providerId;
        this.eventDetail = eventDetail;
        this.logName = logName;
    }

    /**
     * "Kod gönder": the same address rule as Account center, the budgets, then the code by mail.
     *
     * <p>The order of the refusals: the person's Primary e-mail itself ({@code own_address}); then
     * the university's and the club's domain, whoever's address it is, so a School e-mail typed here
     * gets the same answer as any other school address; then a Personal e-mail the person already
     * proved ({@link #isProvenPersonal}). A Personal e-mail that is on the account but was never proved
     * (a record without {@code personalEmailVerifiedAt}) gets its code: proving it is what this page is
     * for. In the first-login offer the Primary e-mail is the School e-mail and there is no Personal
     * e-mail yet ({@link PersonalEmailOffer#due}), so its answers are the same in either order.
     */
    Next send(RequiredActionContext context, String typed) {
        KeycloakSession session = context.getSession();
        RealmModel realm = context.getRealm();
        UserModel user = context.getUser();
        if (typed == null || typed.isBlank() || typed.length() > 2 * PersonalEmailVerification.MAX_ADDRESS_LENGTH) {
            return Next.page(Stage.ADDRESS, null, Problem.INVALID_ADDRESS, null);
        }
        String address = PersonalEmailProof.normalise(typed);
        if (address.length() > PersonalEmailVerification.MAX_ADDRESS_LENGTH
                || !PersonalEmailVerification.isValidAddress(session, address)) {
            return Next.page(Stage.ADDRESS, address, refusedAddress(session, address), null);
        }
        if (address.equalsIgnoreCase(user.getEmail())) {
            return Next.page(Stage.ADDRESS, address, Problem.OWN_ADDRESS, null);
        }
        // Before the budgets: it says nothing about other accounts.
        if (PersonalEmailVerification.isSchoolDomain(address)) {
            return Next.page(Stage.ADDRESS, address, Problem.SCHOOL_DOMAIN, null);
        }
        if (ClubEmail.isClubDomain(address)) {
            return Next.page(Stage.ADDRESS, address, Problem.CLUB_DOMAIN, null);
        }
        if (isProvenPersonal(user, address)) {
            return Next.page(Stage.ADDRESS, address, Problem.OWN_ADDRESS, null);
        }
        // Charged before the address is looked up, as Account center charges its budget before
        // saying that another account uses it: every probe costs a mail's worth.
        if (!claimBudgets(context, address)) {
            return Next.page(Stage.ADDRESS, address, Problem.RATE_LIMITED, null);
        }
        if (PersonalEmailVerification.isTakenByAnother(session, realm, user, address)) {
            event(context, "address_taken").error(Errors.EMAIL_IN_USE);
            return Next.page(Stage.ADDRESS, address, Problem.TAKEN, null);
        }

        PendingEmailChanges pending = PendingEmailChanges.forLoginSessions(session.singleUseObjects());
        discard(context);
        String handle = Base64Url.encode(SecretGenerator.getInstance().randomBytes(HANDLE_BYTES));
        String code = pending.issue(handle, address, false);
        try {
            PersonalEmailVerification.send(session, realm, user, address, code);
        } catch (Exception exception) {
            pending.discard(handle);
            // Neither the address nor the code may reach the log; the SMTP diagnostics (which quote
            // the recipient) stay at DEBUG.
            LOG.errorf("%s could not send a code for user %s", logName, user.getId());
            LOG.debugf(exception, "%s: send failure", logName);
            event(context, "send_failed").error(Errors.EMAIL_SEND_FAILED);
            return Next.page(Stage.ADDRESS, address, Problem.NOT_SENT, null);
        }
        context.getAuthenticationSession().setAuthNote(handleNote, handle);
        event(context, "code_sent").success();
        return Next.page(Stage.CODE, address, null, null);
    }

    /**
     * The code from the mail: right once, wrong at most five times, dead after ten minutes. When it is
     * right and the address is still free (another account may have taken it in the ten minutes), the
     * address becomes the person's proven Personal e-mail.
     */
    Next verify(RequiredActionContext context, String typed) {
        AuthenticationSessionModel authSession = context.getAuthenticationSession();
        String handle = authSession.getAuthNote(handleNote);
        PendingEmailChanges pending = PendingEmailChanges.forLoginSessions(context.getSession().singleUseObjects());
        Waiting waiting = handle == null ? null : pending.peek(handle);
        if (waiting == null) {
            discard(context);
            return Next.page(Stage.ADDRESS, null, Problem.CODE_EXPIRED, null);
        }
        String code = PersonalEmailVerification.codeFromInput(typed);
        if (code == null) {
            return Next.page(Stage.CODE, waiting.address(), Problem.MALFORMED_CODE, null);
        }
        Outcome outcome = pending.confirm(handle, code);
        switch (outcome.status()) {
            case WRONG_CODE -> {
                event(context, "wrong_code").error(Errors.INVALID_CODE);
                if (outcome.attemptsLeft() > 0) {
                    return Next.page(Stage.CODE, waiting.address(), Problem.WRONG_CODE, outcome.attemptsLeft());
                }
                discard(context);
                return Next.page(Stage.ADDRESS, waiting.address(), Problem.TOO_MANY_TRIES, null);
            }
            case CONFIRMED -> {
                return confirmed(context, outcome.change().address());
            }
            default -> {
                discard(context);
                return Next.page(Stage.ADDRESS, waiting.address(), Problem.CODE_EXPIRED, null);
            }
        }
    }

    /**
     * The answer to an address Keycloak's validator refuses: a Unicode look-alike of the university's
     * or the club's domain (Keycloak 26.8.3 refuses a domain that is not ASCII) keeps that domain's
     * answer; anything else is an invalid address.
     */
    private static Problem refusedAddress(KeycloakSession session, String address) {
        if (address.length() <= PersonalEmailVerification.MAX_ADDRESS_LENGTH
                && PersonalEmailVerification.isValidOnceAscii(session, address)) {
            if (PersonalEmailVerification.isSchoolDomain(address)) return Problem.SCHOOL_DOMAIN;
            if (ClubEmail.isClubDomain(address)) return Problem.CLUB_DOMAIN;
        }
        return Problem.INVALID_ADDRESS;
    }

    private Next confirmed(RequiredActionContext context, String address) {
        UserModel user = context.getUser();
        if (PersonalEmailVerification.isSchoolDomain(address)) {
            discard(context);
            return Next.page(Stage.ADDRESS, address, Problem.SCHOOL_DOMAIN, null);
        }
        if (ClubEmail.isClubDomain(address)) {
            discard(context);
            return Next.page(Stage.ADDRESS, address, Problem.CLUB_DOMAIN, null);
        }
        // Ten minutes passed: somebody else may have taken the address meanwhile (Account center
        // checks again at this point too).
        if (EmailAddressOwnership.isTakenAfterLock(context.getSession(), context.getRealm(), user, address)) {
            discard(context);
            event(context, "address_taken").error(Errors.EMAIL_IN_USE);
            return Next.page(Stage.ADDRESS, address, Problem.TAKEN, null);
        }
        PersonalEmailVerification.prove(user, address, Time.currentTime());
        discard(context);
        return Next.provenAddress(address);
    }

    /** Whether the address is the person's Personal e-mail and it was proved: nothing left to prove. */
    static boolean isProvenPersonal(UserModel user, String address) {
        return address.equalsIgnoreCase(trimmed(user.getFirstAttribute(IdentityResource.PERSONAL_EMAIL_ATTRIBUTE)))
                && IdentityResource.isPersonalEmailVerified(user);
    }

    private static String trimmed(String value) {
        return value == null ? null : value.trim();
    }

    /** This session's code, if one is waiting. */
    Waiting waiting(RequiredActionContext context) {
        String handle = context.getAuthenticationSession().getAuthNote(handleNote);
        return handle == null ? null
                : PendingEmailChanges.forLoginSessions(context.getSession().singleUseObjects()).peek(handle);
    }

    /** Drops this session's code, if any, so it never works again. */
    void discard(RequiredActionContext context) {
        AuthenticationSessionModel authSession = context.getAuthenticationSession();
        String handle = authSession.getAuthNote(handleNote);
        if (handle != null) {
            PendingEmailChanges.forLoginSessions(context.getSession().singleUseObjects()).discard(handle);
            authSession.removeAuthNote(handleNote);
        }
    }

    /** A separate event of the page, so the login's own event keeps only the final outcome. */
    EventBuilder event(RequiredActionContext context, String what) {
        return context.getEvent().clone()
                .event(EventType.CUSTOM_REQUIRED_ACTION)
                .detail(Details.CUSTOM_REQUIRED_ACTION, providerId)
                .detail(eventDetail, what);
    }

    /**
     * One slot of each budget, in order, stopping at the first that is spent: this sign-in session,
     * the IP class, everybody, then the address. The IP class and address budgets are per realm (the
     * sandbox realm shares the server with production). Every key is a keyed hash ({@link BudgetKeys#keyed}) or
     * an id, never the address or the IP itself; a key lives in memory until its hour ends.
     */
    private static boolean claimBudgets(RequiredActionContext context, String address) {
        RateLimiter limiter = new RateLimiter(context.getSession().singleUseObjects());
        for (Budget budget : budgets(context, address)) {
            if (limiter.claim(budget.limit(), budget.key()) > 0) {
                return false;
            }
        }
        return true;
    }

    static List<Budget> budgets(RequiredActionContext context, String address) {
        AuthenticationSessionModel authSession = context.getAuthenticationSession();
        String remote = context.getConnection() == null ? null : context.getConnection().getRemoteAddr();
        KeycloakSession session = context.getSession();
        RealmModel realm = context.getRealm();
        return List.of(
                new Budget(RateLimiter.OFFER_SESSION,
                        BudgetKeys.keyed(session, realm, "session:" + authSession.getParentSession().getId() + "/" + authSession.getTabId())),
                new Budget(RateLimiter.OFFER_IP_CLASS, BudgetKeys.keyed(session, realm, "ip-class:" + BudgetKeys.ipClass(remote))),
                new Budget(RateLimiter.OFFER_ALL, realm.getId()),
                new Budget(RateLimiter.OFFER_ADDRESS, BudgetKeys.keyed(session, realm, "address:" + address)));
    }
}
