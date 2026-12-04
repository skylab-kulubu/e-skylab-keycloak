package com.skylab.clubemail;

import com.skylab.account.ClubEmail;
import com.skylab.account.EmailAddressOwnership;
import com.skylab.account.PersonalEmailProof;
import jakarta.persistence.EntityManager;
import org.keycloak.connections.jpa.JpaConnectionProvider;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;

import java.util.List;
import java.util.Objects;

/**
 * The Club e-mail of the realm's accounts as SkyMail keeps it: the one {@code clubEmail} attribute,
 * written through {@link UserModel} in the request's transaction and nothing else on the account.
 * A write or a removal first takes the realm lock every e-mail ownership write shares
 * ({@link EmailAddressOwnership}) and only then reads the account, so it sees every write that
 * committed before it: of two writes of one address to two accounts, the second finds the first's.
 * A service account is no account here: it is not found, never written and never listed.
 */
final class ClubEmailAccounts {

    /** The holders of the attribute, service accounts left out, by {@code sub} and then by value. */
    static final String LIST_QUERY = "select u.id, a.value from UserAttributeEntity a join a.user u"
            + " where u.realmId = :realm and a.name = :name and u.serviceAccountClientLink is null"
            + " order by u.id, a.value";
    static final int MAX_SUB_LENGTH = 255;

    enum Written { WRITTEN, UNCHANGED, CHECKED }

    enum Removed { REMOVED, ABSENT, NO_ACCOUNT }

    record Holder(String sub, String address) {
    }

    private final KeycloakSession session;
    private final RealmModel realm;

    ClubEmailAccounts(KeycloakSession session, RealmModel realm) {
        this.session = session;
        this.realm = realm;
    }

    /**
     * Puts the Club e-mail on the account, over a different earlier value; with {@code check} only
     * the same checks run and nothing is written.
     *
     * @param address a Club e-mail already in its form ({@link ClubEmail#address})
     */
    Written put(String sub, String address, boolean check) {
        EmailAddressOwnership.lock(session, realm);
        UserModel user = account(sub);
        if (user == null) {
            throw ClubEmailProblem.userNotFound().exception();
        }
        if (same(user.getEmail(), address)) {
            throw ClubEmailProblem.addressIsPrimary().exception();
        }
        if (user.getAttributeStream(PersonalEmailProof.ADDRESS_ATTRIBUTE).anyMatch(value -> same(value, address))) {
            throw ClubEmailProblem.addressIsPersonal().exception();
        }
        if (EmailAddressOwnership.isTakenAfterLock(session, realm, user, address)) {
            throw ClubEmailProblem.addressTaken().exception();
        }
        if (check) {
            return Written.CHECKED;
        }
        if (user.getAttributeStream(ClubEmail.ATTRIBUTE).toList().equals(List.of(address))) {
            return Written.UNCHANGED;
        }
        user.setSingleAttribute(ClubEmail.ATTRIBUTE, address);
        return Written.WRITTEN;
    }

    /**
     * Removes the Club e-mail when it is {@code address} (ignoring case); a different value stays
     * and is refused, so a removal never takes away a value written after it was asked for.
     */
    Removed remove(String sub, String address) {
        EmailAddressOwnership.lock(session, realm);
        UserModel user = account(sub);
        if (user == null) {
            return Removed.NO_ACCOUNT;
        }
        List<String> values = user.getAttributeStream(ClubEmail.ATTRIBUTE).toList();
        if (values.isEmpty()) {
            return Removed.ABSENT;
        }
        List<String> rest = values.stream().filter(value -> !same(value, address)).toList();
        if (rest.size() == values.size()) {
            throw ClubEmailProblem.clubEmailChanged().exception();
        }
        if (rest.isEmpty()) {
            user.removeAttribute(ClubEmail.ATTRIBUTE);
        } else {
            user.setAttribute(ClubEmail.ATTRIBUTE, rest);
        }
        return Removed.REMOVED;
    }

    /** A page of the accounts that hold a Club e-mail, as stored. */
    List<Holder> list(int first, int max) {
        JpaConnectionProvider jpa = session.getProvider(JpaConnectionProvider.class);
        if (jpa == null) {
            throw new IllegalStateException("the Club e-mail list requires JPA");
        }
        EntityManager em = jpa.getEntityManager();
        return em.createQuery(LIST_QUERY, Object[].class)
                .setParameter("realm", realm.getId())
                .setParameter("name", ClubEmail.ATTRIBUTE)
                .setFirstResult(first)
                .setMaxResults(max)
                .getResultList().stream()
                .map(row -> new Holder((String) row[0], (String) row[1]))
                .toList();
    }

    /** The person behind {@code sub}; null for nobody and for a service account. */
    private UserModel account(String sub) {
        if (sub == null || sub.isBlank() || sub.length() > MAX_SUB_LENGTH) {
            return null;
        }
        UserModel user = session.users().getUserById(realm, sub);
        return user == null || user.getServiceAccountClientLink() != null ? null : user;
    }

    private static boolean same(String stored, String address) {
        return stored != null && Objects.equals(PersonalEmailProof.normalise(stored), PersonalEmailProof.normalise(address));
    }
}
