package com.skylab.account;

import jakarta.persistence.EntityManager;
import jakarta.persistence.LockModeType;
import jakarta.persistence.LockTimeoutException;
import jakarta.persistence.Query;
import jakarta.persistence.TypedQuery;
import org.hibernate.Session;
import org.hibernate.jdbc.ReturningWork;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.keycloak.connections.jpa.JpaConnectionProvider;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakTransactionManager;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.models.UserProvider;
import org.keycloak.models.jpa.entities.RealmEntity;

import java.sql.Connection;
import java.util.List;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyMap;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.RETURNS_DEEP_STUBS;
import static org.mockito.Mockito.RETURNS_SELF;
import static org.mockito.Mockito.atLeast;
import static org.mockito.Mockito.clearInvocations;
import static org.mockito.Mockito.inOrder;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.when;

class EmailAddressOwnershipTest {

    /** The offer's existing unit fixture uses a free DB; the runtime harness proves real transactions. */
    static EntityManager mockDatabase(KeycloakSession session, RealmModel realm) {
        JpaConnectionProvider jpa = mock(JpaConnectionProvider.class);
        EntityManager em = mock(EntityManager.class);
        when(session.getProvider(JpaConnectionProvider.class)).thenReturn(jpa);
        when(jpa.getEntityManager()).thenReturn(em);
        String realmId = realm.getId();
        when(em.find(eq(RealmEntity.class), eq(realmId), eq(LockModeType.PESSIMISTIC_WRITE), anyMap()))
                .thenReturn(new RealmEntity());
        @SuppressWarnings("unchecked")
        TypedQuery<String> query = mock(TypedQuery.class, RETURNS_SELF);
        when(em.createQuery(anyString(), eq(String.class))).thenReturn(query);
        when(query.getResultList()).thenReturn(List.of());
        Query locks = mock(Query.class, RETURNS_SELF);
        when(em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY)).thenReturn(locks);
        when(locks.getSingleResult()).thenReturn(true);
        runsOn(em, "PostgreSQL");
        return em;
    }

    static void runsOn(EntityManager em, String database) {
        Session hibernate = mock(Session.class);
        when(em.unwrap(Session.class)).thenReturn(hibernate);
        when(hibernate.<String>doReturningWork(any())).thenAnswer(call -> {
            Connection connection = mock(Connection.class, RETURNS_DEEP_STUBS);
            when(connection.getMetaData().getDatabaseProductName()).thenReturn(database);
            return call.<ReturningWork<String>>getArgument(0).execute(connection);
        });
    }

    /**
     * Another request holds the narrow locks. The thread is interrupted, so the five seconds' wait ends at
     * once; clear it with {@link Thread#interrupted()} afterwards.
     */
    static void holdLocksElsewhere(EntityManager em) {
        when(em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY).getSingleResult()).thenAnswer(call -> {
            Thread.currentThread().interrupt();
            return false;
        });
    }

    @AfterEach
    void clearTheInterrupt() {
        Thread.interrupted();
    }

    @Test
    void theDatabaseLockPrecedesTheFreshScalarQueryAndProviderCheck() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        UserProvider users = mock(UserProvider.class);
        when(session.users()).thenReturn(users);
        EntityManager em = mockDatabase(session, realm);

        assertFalse(EmailAddressOwnership.isTakenAfterLock(session, realm, null, "Private@Example.COM"));

        var order = inOrder(em, users);
        order.verify(em).find(eq(RealmEntity.class), eq("realm-id"), eq(LockModeType.PESSIMISTIC_WRITE), anyMap());
        order.verify(em).createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY);
        order.verify(em).createQuery(EmailAddressOwnership.OWNERS_QUERY, String.class);
        order.verify(users).getUserByEmail(realm, "private@example.com");
        TypedQuery<String> query = em.createQuery(EmailAddressOwnership.OWNERS_QUERY, String.class);
        verify(query).setParameter("address", "private@example.com");
        verify(query).setParameter("exclude", "");
        verify(query).setMaxResults(1);
        // The writers meet a YTÜ login or link that wants the same address on this lock.
        verify(em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY))
                .setParameter("scope", "sky-email-address:8:realm-id:19:private@example.com");
    }

    // Ortak-kutu 29: the five ownership slots, the Club e-mail among them.
    @Test
    void theOwnershipQueryCoversTheFiveSlots() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        when(session.users()).thenReturn(mock(UserProvider.class));
        EntityManager em = mockDatabase(session, realm);

        assertFalse(EmailAddressOwnership.isTakenAfterLock(session, realm, null, "ada@yildizskylab.com"));

        assertTrue(EmailAddressOwnership.OWNERS_QUERY.contains("lower(u.email) = :address")
                && EmailAddressOwnership.OWNERS_QUERY.contains("lower(u.username) = :address")
                && EmailAddressOwnership.OWNERS_QUERY.contains("a.name in (:personal, :school, :club)"));
        TypedQuery<String> query = em.createQuery(EmailAddressOwnership.OWNERS_QUERY, String.class);
        verify(query).setParameter("personal", "personalEmail");
        verify(query).setParameter("school", "schoolEmail");
        verify(query).setParameter("club", "clubEmail");
    }

    @Test
    void aFreshDatabaseHolderWinsOverStaleNegativeProviderLookups() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        EntityManager em = mockDatabase(session, realm);
        when(em.createQuery(EmailAddressOwnership.OWNERS_QUERY, String.class).getResultList()).thenReturn(List.of("new-holder"));
        UserModel own = mock(UserModel.class);
        when(own.getId()).thenReturn("own-id");

        assertTrue(EmailAddressOwnership.isTakenAfterLock(session, realm, own, "private@example.com"));
        verify(em.createQuery(EmailAddressOwnership.OWNERS_QUERY, String.class)).setParameter("exclude", "own-id");
    }

    private static EmailAddressOwnership.Answer asked(KeycloakSession session, RealmModel realm, UserModel user, String address,
                                                     int wait) {
        return EmailAddressOwnership.provenByAnother(session, realm, user, "OBS", "subject", address, wait);
    }

    @Test
    void theProvenOwnerQuestionTakesTheAddressThenTheMicrosoftAccountAndNeverTheRealmRow() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        EntityManager em = mockDatabase(session, realm);
        Query locks = em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY);
        UserModel own = mock(UserModel.class);
        when(own.getId()).thenReturn("own-id");

        assertEquals(EmailAddressOwnership.Answer.FREE, asked(session, realm, own, " Ada@STD.yildiz.edu.tr ", 5_000));

        var order = inOrder(em, locks);
        order.verify(locks).setParameter("scope", "sky-email-address:8:realm-id:21:ada@std.yildiz.edu.tr");
        order.verify(locks).setParameter("scope", "sky-broker-subject:8:realm-id:3:OBS:7:subject");
        order.verify(em).createQuery(EmailAddressOwnership.LINK_OWNERS_QUERY, String.class);
        order.verify(em).createQuery(EmailAddressOwnership.PROVEN_OWNERS_QUERY, String.class);
        verify(em, never()).find(any(Class.class), any(), any(LockModeType.class), anyMap());
        TypedQuery<String> query = em.createQuery(EmailAddressOwnership.PROVEN_OWNERS_QUERY, String.class);
        verify(query).setParameter("subject", "subject");
        verify(query, times(2)).setParameter("exclude", "own-id");
        verify(query, times(2)).setParameter("provider", "OBS");
        verify(query, times(2)).setHint("org.hibernate.cacheable", false);
        verify(query).setParameter("address", "ada@std.yildiz.edu.tr");
        verify(query).setParameter("stamp", "personalEmailVerifiedAt");
    }

    @Test
    void aLockThatStaysTakenIsBusyLeavesTheTransactionIntactAndReadsNothing() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        EntityManager em = mockDatabase(session, realm);
        Query locks = em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY);
        when(locks.getSingleResult()).thenReturn(false);

        assertEquals(EmailAddressOwnership.Answer.BUSY, asked(session, realm, null, "ada@std.yildiz.edu.tr", 120));
        verify(locks, atLeast(2)).getSingleResult();

        // Without a wait it is tried once.
        clearInvocations(locks);
        assertEquals(EmailAddressOwnership.Answer.BUSY,
                asked(session, realm, null, "ada@std.yildiz.edu.tr", OwnershipKeys.NO_WAIT));
        verify(locks, times(1)).getSingleResult();

        // The Microsoft account can be the one that stays taken, too.
        when(locks.getSingleResult()).thenReturn(true, false);
        assertEquals(EmailAddressOwnership.Answer.BUSY,
                asked(session, realm, null, "ada@std.yildiz.edu.tr", OwnershipKeys.NO_WAIT));

        verify(em, never()).createQuery(anyString(), eq(String.class));
        verify(session, never()).getTransactionManager();
    }

    @Test
    void aLockThatIsReleasedInTimeIsTaken() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        EntityManager em = mockDatabase(session, realm);
        when(em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY).getSingleResult()).thenReturn(false, false, true);

        assertTrue(EmailAddressOwnership.claim(session, realm, "OBS", "subject", "ada@std.yildiz.edu.tr"));
    }

    @Test
    void aWriterThatCannotGetItsAddressFailsClosed() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        KeycloakTransactionManager transaction = mock(KeycloakTransactionManager.class);
        when(session.getTransactionManager()).thenReturn(transaction);
        holdLocksElsewhere(mockDatabase(session, realm));

        assertThrows(IllegalStateException.class,
                () -> EmailAddressOwnership.isTakenAfterLock(session, realm, null, "ada@std.yildiz.edu.tr"));
        verify(transaction).setRollbackOnly();
    }

    @Test
    void anotherDatabaseLocksTheRealmRowInstead() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        EntityManager em = mockDatabase(session, realm);
        runsOn(em, "H2");

        assertEquals(EmailAddressOwnership.Answer.FREE, asked(session, realm, null, "ada@std.yildiz.edu.tr", 5_000));

        var order = inOrder(em);
        order.verify(em).find(eq(RealmEntity.class), eq("realm-id"), eq(LockModeType.PESSIMISTIC_WRITE), anyMap());
        order.verify(em).createQuery(EmailAddressOwnership.LINK_OWNERS_QUERY, String.class);
        verify(em, never()).createNativeQuery(anyString());
    }

    @Test
    void aFailedLockQueryFailsClosed() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        KeycloakTransactionManager transaction = mock(KeycloakTransactionManager.class);
        when(session.getTransactionManager()).thenReturn(transaction);
        EntityManager em = mockDatabase(session, realm);
        when(em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY).getSingleResult())
                .thenThrow(new IllegalStateException("connection lost"));

        assertThrows(IllegalStateException.class, () -> asked(session, realm, null, "ada@std.yildiz.edu.tr", 5_000));
        assertThrows(IllegalStateException.class,
                () -> EmailAddressOwnership.claim(session, realm, "OBS", "subject", "ada@std.yildiz.edu.tr"));
        verify(transaction, times(2)).setRollbackOnly();
    }

    @Test
    void onlyProvenAddressesCountForTheProvenOwnerQuestion() {
        String query = EmailAddressOwnership.PROVEN_OWNERS_QUERY;
        assertTrue(query.contains("lower(u.email) = :address and u.emailVerified = true"));
        assertTrue(query.contains("s.name = :school") && query.contains("f.identityProvider = :provider"));
        assertTrue(query.contains("p.name = :personal") && query.contains("v.name = :stamp"));
    }

    @Test
    void withoutAnAddressOnlyTheLinkIsAsked() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        EntityManager em = mockDatabase(session, realm);

        for (String none : new String[]{null, "", "  "}) {
            assertEquals(EmailAddressOwnership.Answer.FREE, asked(session, realm, null, none, 5_000));
        }
        verify(em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY), times(3))
                .setParameter("scope", "sky-broker-subject:8:realm-id:3:OBS:7:subject");

        verify(em, never()).createQuery(EmailAddressOwnership.PROVEN_OWNERS_QUERY, String.class);
        verify(em, times(3)).createQuery(EmailAddressOwnership.LINK_OWNERS_QUERY, String.class);
    }

    @Test
    void everyCallLocksEvenWhenTheSessionIsReusedForAnotherTransaction() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        when(session.users()).thenReturn(mock(UserProvider.class));
        EntityManager em = mockDatabase(session, realm);

        assertFalse(EmailAddressOwnership.isTakenAfterLock(session, realm, null, "first@example.com"));
        assertFalse(EmailAddressOwnership.isTakenAfterLock(session, realm, null, "second@example.com"));

        verify(em, times(2)).find(eq(RealmEntity.class), eq("realm-id"), eq(LockModeType.PESSIMISTIC_WRITE), anyMap());
    }

    @Test
    void missingJpaAndLockTimeoutFailClosedAndMarkRollback() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn("realm-id");
        KeycloakTransactionManager transaction = mock(KeycloakTransactionManager.class);
        when(session.getTransactionManager()).thenReturn(transaction);
        assertThrows(IllegalStateException.class,
                () -> EmailAddressOwnership.isTakenAfterLock(session, realm, null, "private@example.com"));
        verify(transaction).setRollbackOnly();

        KeycloakSession timedOut = mock(KeycloakSession.class);
        when(timedOut.getTransactionManager()).thenReturn(mock(KeycloakTransactionManager.class));
        EntityManager em = mockDatabase(timedOut, realm);
        when(em.find(eq(RealmEntity.class), eq("realm-id"), eq(LockModeType.PESSIMISTIC_WRITE), anyMap()))
                .thenThrow(new LockTimeoutException());
        assertThrows(IllegalStateException.class,
                () -> EmailAddressOwnership.isTakenAfterLock(timedOut, realm, null, "private@example.com"));
        verify(timedOut.getTransactionManager()).setRollbackOnly();
    }
}
