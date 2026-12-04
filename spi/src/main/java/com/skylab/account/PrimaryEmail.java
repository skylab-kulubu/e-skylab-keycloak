package com.skylab.account;

import org.keycloak.connections.jpa.JpaConnectionProvider;
import org.keycloak.events.Details;
import org.keycloak.events.Errors;
import org.keycloak.events.EventBuilder;
import org.keycloak.events.EventType;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.ModelDuplicateException;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;

/**
 * Writing the Primary e-mail (Keycloak {@code email}): the one place every path that points it at one
 * of the person's proven addresses goes through. Account center's {@code email/primary}, the fallback
 * of {@code DELETE email/personal} and {@code email/confirm} ({@link EmailResource}), and the step that
 * moves a Primary e-mail off the club's domain ({@link ClubPrimaryChange}). Which address may become
 * the Primary e-mail is {@link EmailResource#choosePrimary}'s rule; this class writes it.
 */
final class PrimaryEmail {

    /** What {@link #write} did. */
    enum Written {
        /** It already is the verified Primary e-mail: nothing was written. */
        UNCHANGED,
        /** Keycloak {@code email} now holds it, verified; an {@code UPDATE_EMAIL} event was written. */
        WRITTEN,
        /**
         * It is on the club's domain: it never becomes the Primary e-mail (ADR-0100's addendum of
         * 2026-12-03, decision 6). Nothing was written.
         */
        CLUB_DOMAIN,
        /**
         * Another account holds it in one of the five ownership slots ({@link EmailAddressOwnership}).
         * Nothing was written; when Keycloak's own unique constraint caught it, the transaction is
         * rolled back.
         */
        TAKEN
    }

    private PrimaryEmail() {
    }

    /**
     * Points Keycloak {@code email} at {@code address} and marks it verified, after a final ownership
     * check under the transaction lock, and flushes at once, so a concurrent claim on the same address
     * surfaces here as {@link ModelDuplicateException} instead of failing the commit after the response
     * was built. {@code event} is the caller's builder (client, user, context); this method makes it an
     * {@code UPDATE_EMAIL} with the previous and the new address and writes it.
     */
    static Written write(KeycloakSession session, RealmModel realm, UserModel user, String address, EventBuilder event) {
        String previous = user.getEmail();
        if (address.equalsIgnoreCase(previous) && user.isEmailVerified()) {
            return Written.UNCHANGED;
        }
        if (ClubEmail.isClubDomain(address)) {
            return Written.CLUB_DOMAIN;
        }
        if (EmailAddressOwnership.isTakenAfterLock(session, realm, user, address)) {
            return Written.TAKEN;
        }
        EventBuilder updated = event
                .event(EventType.UPDATE_EMAIL)
                .detail(Details.PREVIOUS_EMAIL, previous)
                .detail(Details.UPDATED_EMAIL, address);
        try {
            user.setEmail(address);
            user.setEmailVerified(true);
            JpaConnectionProvider jpa = session.getProvider(JpaConnectionProvider.class);
            if (jpa != null) {
                jpa.getEntityManager().flush();
            }
        } catch (ModelDuplicateException exception) {
            session.getTransactionManager().setRollbackOnly();
            updated.clone().error(Errors.EMAIL_IN_USE);
            return Written.TAKEN;
        }
        updated.success();
        return Written.WRITTEN;
    }
}
