package com.skylab.account;

import java.util.Locale;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * The Club e-mail (CONTEXT "Club e-mail", ADR-0100's addendum of 2026-12-03): the club address
 * SkyMail gave a person, kept on the account as {@value #ATTRIBUTE} while the address is active.
 * Only SkyMail writes it, through this extension's sky-club-email endpoint; the User Profile lets
 * nobody edit it ({@code permissions.edit = []}, config/account-center-user-profile.json), neither
 * the person nor an administrator. It is a sign-in identifier like the School and Personal e-mail
 * ({@link LoginIdentifiers}), never a Primary e-mail, and no account mail goes to it. An account whose
 * Primary e-mail is still on the club's domain (from before this rule) moves it at its next sign-in
 * ({@link ClubPrimaryChange}); until then no reset link, Login code or Sudo code goes there (Login
 * codes go to the School or proven Personal e-mail instead), nor any other Keycloak mail with a link
 * (e-mail verification, an administrator's actions mail: {@code SkyNotifyEmailSenderProvider}), while
 * mail without a link (security notices) still does.
 *
 * <p>The club's domain is {@value #DOMAIN_ENV} (default {@value #DEFAULT_DOMAIN}). Two questions,
 * two strictnesses:
 * <ul>
 *   <li>{@link #isClubDomain}: whether an address someone wants as a Personal e-mail, a
 *   Self-registration address or a Primary e-mail is on the club's domain or a subdomain. It is
 *   asked after IDNA {@code toASCII} ({@link MailDomains#ascii}), so a Unicode look-alike that a mail
 *   server turns back into the club's domain (a fullwidth letter, an ideographic full stop, a
 *   zero-width space) is refused too: mail to it would land in the club's shared mailbox.</li>
 *   <li>{@link #address}: whether a value is a Club e-mail at all: ASCII only (compared after
 *   lowercasing, so case does not matter), exactly the club's domain (not a subdomain). The same rule as core's {@code validAddress}, which refuses
 *   a domain with any non-ASCII character. A stored value or a typed identifier that is not one
 *   names nobody by this route.</li>
 * </ul>
 * Keycloak-free on purpose: the operator's legacy adoption ({@link LegacyPersonalEmailAdoption})
 * runs with the JDK and Jackson of the image alone.
 */
public final class ClubEmail {

    public static final String ATTRIBUTE = "clubEmail";
    static final String DOMAIN_ENV = "SKY_CLUB_EMAIL_DOMAIN";
    static final String DEFAULT_DOMAIN = "yildizskylab.com";
    static final int MAX_LOCAL_PART_LENGTH = 64;

    private static final Pattern DOMAIN = Pattern.compile(
            "^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$");
    private static final Pattern LOCAL_PART = Pattern.compile("^[a-z0-9._+-]{1," + MAX_LOCAL_PART_LENGTH + "}$");

    private ClubEmail() {
    }

    /** The club's domain, read once from {@value #DOMAIN_ENV}; a malformed value stops the server at startup. */
    public static String domain() {
        return Domain.NAME;
    }

    static String resolveDomain(Map<String, String> environment) {
        String candidate = environment.get(DOMAIN_ENV);
        if (candidate == null || candidate.isBlank()) {
            return DEFAULT_DOMAIN;
        }
        String domain = candidate.trim().toLowerCase(Locale.ROOT);
        if (!DOMAIN.matcher(domain).matches()) {
            throw new IllegalStateException(DOMAIN_ENV + " must be a domain name in lowercase ASCII (e.g. "
                    + DEFAULT_DOMAIN + ")");
        }
        return domain;
    }

    /** Whether the address is on the club's domain or one of its subdomains, in its ASCII form. */
    public static boolean isClubDomain(String address) {
        return isClubDomain(address, domain());
    }

    static boolean isClubDomain(String address, String domain) {
        return MailDomains.isOnDomain(address, domain);
    }

    /**
     * The value as a Club e-mail (trimmed, lowercased with {@link Locale#ROOT}) when it is one: ASCII
     * only, one {@code @}, a local part of letters, digits and {@code . _ + -}, and exactly the club's
     * domain; null otherwise.
     */
    public static String address(String value) {
        return address(value, domain());
    }

    static String address(String value, String domain) {
        if (value == null) {
            return null;
        }
        String address = PersonalEmailProof.normalise(value);
        int at = address.indexOf('@');
        if (at <= 0 || at != address.lastIndexOf('@') || !address.substring(at + 1).equals(domain)) {
            return null;
        }
        return LOCAL_PART.matcher(address.substring(0, at)).matches() ? address : null;
    }

    /** The account's Club e-mail when it holds one ({@link #address}); null otherwise. */
    static String of(String stored) {
        return stored == null || stored.isBlank() ? null : address(stored);
    }

    /** Lazily resolved, so a class that only names {@link #ATTRIBUTE} never reads the environment. */
    private static final class Domain {
        static final String NAME = resolveDomain(System.getenv());
    }
}
