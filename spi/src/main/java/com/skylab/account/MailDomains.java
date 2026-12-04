package com.skylab.account;

import java.net.IDN;
import java.util.Locale;

/**
 * The domain of an e-mail address as a mail server sees it, and whether it is on a given domain.
 * Keycloak-free on purpose: the operator's legacy adoption ({@link LegacyPersonalEmailAdoption}) runs
 * with the JDK and Jackson of the image alone and asks the club domain question too.
 */
final class MailDomains {

    private MailDomains() {
    }

    /**
     * The domain after the last {@code @} as a mail server sees it: trimmed, IDNA {@code toASCII}
     * (Unicode compatibility forms and label separators folded, ignorable characters dropped),
     * lowercased with {@link Locale#ROOT}, trailing dots removed; null when there is no domain or
     * it has no ASCII form.
     */
    static String ascii(String address) {
        if (address == null) {
            return null;
        }
        int at = address.lastIndexOf('@');
        if (at < 0) {
            return null;
        }
        String domain = stripTrailingDots(address.substring(at + 1).strip());
        if (domain.isEmpty()) {
            return null;
        }
        try {
            domain = stripTrailingDots(IDN.toASCII(domain, IDN.ALLOW_UNASSIGNED).toLowerCase(Locale.ROOT));
        } catch (IllegalArgumentException noAsciiForm) {
            return null;
        }
        return domain.isEmpty() ? null : domain;
    }

    /**
     * Whether the address is on {@code domain} (lowercase ASCII) or one of its subdomains, compared in
     * the ASCII form of {@link #ascii}: a Unicode look-alike that a mail server turns back into the
     * domain is on it.
     */
    static boolean isOnDomain(String address, String domain) {
        String ascii = ascii(address);
        return ascii != null && (ascii.equals(domain) || ascii.endsWith("." + domain));
    }

    private static String stripTrailingDots(String domain) {
        String stripped = domain;
        while (stripped.endsWith(".")) {
            stripped = stripped.substring(0, stripped.length() - 1);
        }
        return stripped;
    }
}
