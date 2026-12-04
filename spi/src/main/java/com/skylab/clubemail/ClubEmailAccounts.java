package com.skylab.clubemail;

import com.skylab.account.ClubEmail;
import com.skylab.account.EmailAddressOwnership;
import com.skylab.account.PersonalEmailProof;
import jakarta.persistence.EntityManager;
import jakarta.persistence.FlushModeType;
import org.jboss.logging.Logger;
import org.keycloak.connections.jpa.JpaConnectionProvider;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.models.cache.UserCache;

import java.util.List;
import java.util.Objects;

/**
 * The Club e-mail of the realm's accounts as SkyMail keeps it: the one {@code clubEmail} attribute,
 * written through {@link UserModel} in the request's transaction and nothing else on the account.
 *
 * <p>A write or a removal first takes the realm lock every e-mail ownership write shares
 * ({@link EmailAddressOwnership}), which it holds until its transaction ends. Only then does it read
 * the account, and not from Keycloak's user cache: the cached entry is evicted and the account read
 * again from the database. A node's local cache may hold the account as it was before another
 * node's write (two replicas side by side while a release starts, each with its own local cache), so
 * a cached read could pass a removal over a value written since, or write over a Primary or Personal
 * e-mail changed since. The ownership check of the other accounts is a scalar query after the same
 * lock. So every decision sees every write that committed before it: of two writes of one address to
 * two accounts the second finds the first's, and of a removal and a write to one account the later
 * one sees the earlier one's result. A lock that cannot be taken is {@code 503}, never a guess.
 *
 * <p>A service account is no account here: it is not found, never written and never listed.
 */
final class ClubEmailAccounts {

    /** One page of the accounts holding the attribute, service accounts left out, after a {@code sub}. */
    static final String SUBS_QUERY = "select distinct u.id from UserAttributeEntity a join a.user u"
            + " where u.realmId = :realm and a.name = :name and u.serviceAccountClientLink is null"
            + " and u.id > :after order by u.id";
    /** Every value those accounts hold, by {@code sub} and then by value. */
    static final String VALUES_QUERY = "select u.id, a.value from UserAttributeEntity a join a.user u"
            + " where u.realmId = :realm and a.name = :name and u.id in :subs order by u.id, a.value";
    static final int MAX_SUB_LENGTH = 255;

    private static final Logger LOG = Logger.getLogger(ClubEmailAccounts.class);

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
        lock();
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
        if (takenByAnother(user, address)) {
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
        lock();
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

    /**
     * The holders of the {@code max} accounts after {@code after} (keyset, by {@code sub}), as
     * stored. An account holding several values (only by hand) has all of them on its page, so a
     * page may have more entries than {@code max}; the next page starts after its last {@code sub}.
     */
    List<Holder> list(String after, int max) {
        EntityManager em = entityManager();
        List<String> subs = em.createQuery(SUBS_QUERY, String.class)
                .setFlushMode(FlushModeType.COMMIT)
                .setParameter("realm", realm.getId())
                .setParameter("name", ClubEmail.ATTRIBUTE)
                .setParameter("after", after)
                .setMaxResults(max)
                .getResultList();
        if (subs.isEmpty()) {
            return List.of();
        }
        return em.createQuery(VALUES_QUERY, Object[].class)
                .setFlushMode(FlushModeType.COMMIT)
                .setParameter("realm", realm.getId())
                .setParameter("name", ClubEmail.ATTRIBUTE)
                .setParameter("subs", subs)
                .getResultList().stream()
                .map(row -> new Holder((String) row[0], (String) row[1]))
                .toList();
    }

    /** The e-mail ownership lock; a database that cannot give it is 503, the request rolled back. */
    private void lock() {
        try {
            EmailAddressOwnership.lock(session, realm);
        } catch (IllegalStateException failed) {
            LOG.warn("sky-club-email: the e-mail ownership lock could not be taken", failed);
            throw ClubEmailProblem.ownershipUnavailable().exception();
        }
    }

    private boolean takenByAnother(UserModel user, String address) {
        try {
            return EmailAddressOwnership.isTakenAfterLock(session, realm, user, address);
        } catch (IllegalStateException failed) {
            LOG.warn("sky-club-email: the e-mail ownership could not be checked", failed);
            throw ClubEmailProblem.ownershipUnavailable().exception();
        }
    }

    /**
     * The person behind {@code sub} as the database holds them now; null for nobody and for a
     * service account. Called after the lock: the cached entry is evicted and read again.
     */
    private UserModel account(String sub) {
        if (sub == null || sub.isBlank() || sub.length() > MAX_SUB_LENGTH) {
            return null;
        }
        UserModel user = session.users().getUserById(realm, sub);
        UserCache cache = session.getProvider(UserCache.class);
        if (user != null && cache != null) {
            cache.evict(realm, user);
            user = session.users().getUserById(realm, sub);
        }
        return user == null || user.getServiceAccountClientLink() != null ? null : user;
    }

    private EntityManager entityManager() {
        JpaConnectionProvider jpa = session.getProvider(JpaConnectionProvider.class);
        if (jpa == null) {
            throw new IllegalStateException("the Club e-mail list requires JPA");
        }
        return jpa.getEntityManager();
    }

    private static boolean same(String stored, String address) {
        return stored != null && Objects.equals(PersonalEmailProof.normalise(stored), PersonalEmailProof.normalise(address));
    }
}
