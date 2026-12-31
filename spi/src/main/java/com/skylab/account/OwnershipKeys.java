package com.skylab.account;

import jakarta.persistence.EntityManager;
import jakarta.persistence.FlushModeType;
import jakarta.persistence.LockModeType;
import org.hibernate.Session;
import org.keycloak.models.RealmModel;
import org.keycloak.models.jpa.entities.RealmEntity;

import java.util.Map;
import java.util.concurrent.TimeUnit;

/**
 * Two narrow PostgreSQL transaction locks: one for an e-mail address, one for a person of an identity
 * provider (the Microsoft account ID). They end with the transaction and hold up only requests about the
 * same address or the same Microsoft account.
 *
 * <p>One order everywhere: the realm row (only the writers of {@link EmailAddressOwnership} that hold
 * it), then the address, then the Microsoft account, then the account's own row. A request that already
 * holds an account's row either does not wait ({@link #NO_WAIT}) or gives up after the usual wait.
 *
 * <p>The lock is tried again and again instead of waited for in the database: a lock timeout there would
 * abort the transaction, and the person could not be answered any more.
 *
 * <p>Only PostgreSQL has these locks. On any other database (a development Keycloak runs on H2) the
 * realm row is locked instead: one at a time for the whole realm, never unlocked.
 */
final class OwnershipKeys {

    static final int WAIT_MILLISECONDS = 5_000;
    static final int NO_WAIT = 0;
    private static final int RETRY_MILLISECONDS = 50;
    static final String POSTGRESQL = "PostgreSQL";
    static final String TRY_LOCK_QUERY = "select pg_try_advisory_xact_lock(hashtextextended(:scope,0))";

    private OwnershipKeys() {
    }

    /** {@code address} as {@link PersonalEmailProof#normalise} returns it. */
    static String address(RealmModel realm, String address) {
        return "sky-email-address:" + sized(realm.getId()) + ":" + sized(address);
    }

    static String subject(RealmModel realm, String providerAlias, String subject) {
        return "sky-broker-subject:" + sized(realm.getId()) + ":" + sized(providerAlias) + ":" + sized(subject);
    }

    /**
     * Takes the locks in the order given, waiting {@code waitMilliseconds} for all of them together.
     * False when one stayed taken: the transaction is intact and can still answer the person. Taking a
     * lock this transaction already holds is harmless.
     */
    static boolean claim(EntityManager em, RealmModel realm, int waitMilliseconds, String... scopes) {
        String database = em.unwrap(Session.class)
                .doReturningWork(connection -> connection.getMetaData().getDatabaseProductName());
        if (!POSTGRESQL.equals(database)) {
            lockRealm(em, realm);
            return true;
        }
        long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(waitMilliseconds);
        for (String scope : scopes) {
            while (!Boolean.TRUE.equals(em.createNativeQuery(TRY_LOCK_QUERY)
                    .setFlushMode(FlushModeType.COMMIT).setParameter("scope", scope).getSingleResult())) {
                if (System.nanoTime() - deadline >= 0) {
                    return false;
                }
                try {
                    Thread.sleep(RETRY_MILLISECONDS);
                } catch (InterruptedException stopped) {
                    Thread.currentThread().interrupt();
                    return false;
                }
            }
        }
        return true;
    }

    /** The realm's own row, until the transaction ends. */
    static void lockRealm(EntityManager em, RealmModel realm) {
        if (em.find(RealmEntity.class, realm.getId(), LockModeType.PESSIMISTIC_WRITE,
                Map.of("jakarta.persistence.lock.timeout", WAIT_MILLISECONDS)) == null) {
            throw new IllegalStateException("e-mail ownership realm is unavailable");
        }
    }

    private static String sized(String part) {
        return part.length() + ":" + part;
    }
}
