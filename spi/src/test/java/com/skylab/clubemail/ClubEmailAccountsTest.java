package com.skylab.clubemail;

import jakarta.persistence.EntityManager;
import jakarta.persistence.LockModeType;
import jakarta.persistence.TypedQuery;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.keycloak.connections.jpa.JpaConnectionProvider;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakTransactionManager;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.models.UserProvider;
import org.keycloak.models.jpa.entities.RealmEntity;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyMap;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.RETURNS_SELF;
import static org.mockito.Mockito.atLeastOnce;
import static org.mockito.Mockito.inOrder;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

class ClubEmailAccountsTest {

    private static final String REALM_ID = "realm-id";
    private static final String SUB = "11111111-1111-4111-8111-111111111111";
    private static final String ADDRESS = "ada.lovelace@yildizskylab.com";

    private KeycloakSession session;
    private RealmModel realm;
    private UserProvider users;
    private EntityManager em;
    private TypedQuery<String> owners;
    private Map<String, List<String>> attributes;
    private UserModel person;

    @BeforeEach
    @SuppressWarnings("unchecked")
    void setUp() {
        session = mock(KeycloakSession.class);
        realm = mock(RealmModel.class);
        when(realm.getId()).thenReturn(REALM_ID);
        users = mock(UserProvider.class);
        when(session.users()).thenReturn(users);
        when(session.getTransactionManager()).thenReturn(mock(KeycloakTransactionManager.class));
        JpaConnectionProvider jpa = mock(JpaConnectionProvider.class);
        em = mock(EntityManager.class);
        when(session.getProvider(JpaConnectionProvider.class)).thenReturn(jpa);
        when(jpa.getEntityManager()).thenReturn(em);
        when(em.find(eq(RealmEntity.class), eq(REALM_ID), eq(LockModeType.PESSIMISTIC_WRITE), anyMap()))
                .thenReturn(new RealmEntity());
        owners = mock(TypedQuery.class, RETURNS_SELF);
        when(em.createQuery(anyString(), eq(String.class))).thenReturn(owners);
        when(owners.getResultList()).thenReturn(List.of());
        attributes = new HashMap<>();
        person = person(SUB, attributes);
        when(users.getUserById(realm, SUB)).thenReturn(person);
    }

    /** A person whose attributes live in the map, as the JPA adapter keeps them. */
    private static UserModel person(String id, Map<String, List<String>> attributes) {
        UserModel user = mock(UserModel.class);
        when(user.getId()).thenReturn(id);
        when(user.getAttributeStream(anyString()))
                .thenAnswer(call -> new ArrayList<>(attributes.getOrDefault(call.<String>getArgument(0), List.of())).stream());
        org.mockito.Mockito.doAnswer(call -> {
            attributes.put(call.getArgument(0), List.of(call.<String>getArgument(1)));
            return null;
        }).when(user).setSingleAttribute(anyString(), anyString());
        org.mockito.Mockito.doAnswer(call -> {
            attributes.put(call.getArgument(0), List.copyOf(call.<List<String>>getArgument(1)));
            return null;
        }).when(user).setAttribute(anyString(), any());
        org.mockito.Mockito.doAnswer(call -> {
            attributes.remove(call.<String>getArgument(0));
            return null;
        }).when(user).removeAttribute(anyString());
        return user;
    }

    private ClubEmailAccounts accounts() {
        return new ClubEmailAccounts(session, realm);
    }

    private String code(Runnable call) {
        return assertThrows(ClubEmailProblem.Raised.class, call::run).problem().code();
    }

    @Test
    void theRealmLockIsTakenBeforeTheAccountIsReadAndWritten() {
        assertEquals(ClubEmailAccounts.Written.WRITTEN, accounts().put(SUB, ADDRESS, false));

        var order = inOrder(em, users, person);
        order.verify(em).find(eq(RealmEntity.class), eq(REALM_ID), eq(LockModeType.PESSIMISTIC_WRITE), anyMap());
        order.verify(users).getUserById(realm, SUB);
        order.verify(em).createQuery(anyString(), eq(String.class));
        order.verify(person).setSingleAttribute("clubEmail", ADDRESS);
        verify(owners).setParameter("exclude", SUB);
        verify(owners).setParameter("address", ADDRESS);
        assertEquals(Map.of("clubEmail", List.of(ADDRESS)), attributes);
    }

    @Test
    void anEqualValueIsNotWrittenAgainAndADifferentOneIsReplaced() {
        attributes.put("clubEmail", List.of(ADDRESS));
        assertEquals(ClubEmailAccounts.Written.UNCHANGED, accounts().put(SUB, ADDRESS, false));
        verify(person, never()).setSingleAttribute(anyString(), anyString());

        attributes.put("clubEmail", List.of("eski.adres@yildizskylab.com"));
        assertEquals(ClubEmailAccounts.Written.WRITTEN, accounts().put(SUB, ADDRESS, false));
        assertEquals(List.of(ADDRESS), attributes.get("clubEmail"));

        attributes.put("clubEmail", List.of("Ada.Lovelace@YildizSkyLab.com"));
        assertEquals(ClubEmailAccounts.Written.WRITTEN, accounts().put(SUB, ADDRESS, false),
                "a value stored in another case is put back in lowercase");
        assertEquals(List.of(ADDRESS), attributes.get("clubEmail"));
    }

    @Test
    void aCheckRunsEveryCheckAndWritesNothing() {
        assertEquals(ClubEmailAccounts.Written.CHECKED, accounts().put(SUB, ADDRESS, true));
        verify(em, atLeastOnce()).find(eq(RealmEntity.class), eq(REALM_ID), eq(LockModeType.PESSIMISTIC_WRITE), anyMap());
        verify(owners).getResultList();
        verify(person, never()).setSingleAttribute(anyString(), anyString());
        assertEquals(Map.of(), attributes);

        when(owners.getResultList()).thenReturn(List.of("another-holder"));
        assertEquals("address_taken", code(() -> accounts().put(SUB, ADDRESS, true)));
    }

    @Test
    void nobodyAndAServiceAccountAreNotFound() {
        assertEquals("user_not_found", code(() -> accounts().put("22222222-2222-4222-8222-222222222222", ADDRESS, false)));
        assertEquals("user_not_found", code(() -> accounts().put("", ADDRESS, false)));
        assertEquals("user_not_found", code(() -> accounts().put("x".repeat(300), ADDRESS, false)));
        when(person.getServiceAccountClientLink()).thenReturn("client-uuid");
        assertEquals("user_not_found", code(() -> accounts().put(SUB, ADDRESS, false)));
        verify(person, never()).setSingleAttribute(anyString(), anyString());
    }

    @Test
    void thePersonsOwnPrimaryOrPersonalEmailIsRefused() {
        when(person.getEmail()).thenReturn("Ada.Lovelace@YildizSkyLab.com");
        assertEquals("address_is_primary", code(() -> accounts().put(SUB, ADDRESS, false)));

        when(person.getEmail()).thenReturn("ada@example.com");
        attributes.put("personalEmail", List.of(" ADA.LOVELACE@yildizskylab.com"));
        assertEquals("address_is_personal", code(() -> accounts().put(SUB, ADDRESS, true)));
        verify(person, never()).setSingleAttribute(anyString(), anyString());
    }

    // The five slots of another account: the ownership query after the same lock (EmailAddressOwnership).
    @Test
    void anAddressAnotherAccountHoldsIsTaken() {
        when(owners.getResultList()).thenReturn(List.of("another-holder"));
        assertEquals("address_taken", code(() -> accounts().put(SUB, ADDRESS, false)));
        verify(person, never()).setSingleAttribute(anyString(), anyString());
    }

    // Two PUTs of one address to two accounts: the second runs after the first committed (the lock)
    // and its ownership query, which bypasses the user cache, finds the first's value.
    @Test
    void ofTwoWritesOfOneAddressTheSecondFindsTheFirst() {
        Map<String, List<String>> otherAttributes = new HashMap<>();
        String otherSub = "33333333-3333-4333-8333-333333333333";
        UserModel other = person(otherSub, otherAttributes);
        when(users.getUserById(realm, otherSub)).thenReturn(other);

        assertEquals(ClubEmailAccounts.Written.WRITTEN, accounts().put(SUB, ADDRESS, false));
        when(owners.getResultList()).thenReturn(List.of(SUB));
        assertEquals("address_taken", code(() -> accounts().put(otherSub, ADDRESS, false)));
        assertEquals(Map.of(), otherAttributes);
    }

    @Test
    void aRemovalTakesAwayOnlyTheNamedValue() {
        attributes.put("clubEmail", List.of(ADDRESS));
        assertEquals(ClubEmailAccounts.Removed.REMOVED, accounts().remove(SUB, "Ada.Lovelace@YildizSkyLab.com"));
        assertEquals(Map.of(), attributes);
        var order = inOrder(em, users);
        order.verify(em).find(eq(RealmEntity.class), eq(REALM_ID), eq(LockModeType.PESSIMISTIC_WRITE), anyMap());
        order.verify(users).getUserById(realm, SUB);

        assertEquals(ClubEmailAccounts.Removed.ABSENT, accounts().remove(SUB, ADDRESS));
        assertEquals(ClubEmailAccounts.Removed.NO_ACCOUNT, accounts().remove("nobody", ADDRESS));
        when(person.getServiceAccountClientLink()).thenReturn("client-uuid");
        attributes.put("clubEmail", List.of(ADDRESS));
        assertEquals(ClubEmailAccounts.Removed.NO_ACCOUNT, accounts().remove(SUB, ADDRESS),
                "a service account is nobody here: nothing is removed");
        assertEquals(List.of(ADDRESS), attributes.get("clubEmail"));
    }

    // SkyMail asked to remove the old value; a new one was written after it: the new one stays.
    @Test
    void aRemovalOfAnEarlierValueLeavesTheLaterOne() {
        attributes.put("clubEmail", List.of("yeni.adres@yildizskylab.com"));
        assertEquals("club_email_changed", code(() -> accounts().remove(SUB, ADDRESS)));
        assertEquals(List.of("yeni.adres@yildizskylab.com"), attributes.get("clubEmail"));
        verify(person, never()).removeAttribute(anyString());
    }

    @Test
    void aRemovalFromADriftedMultiValueKeepsTheOtherValues() {
        attributes.put("clubEmail", List.of(ADDRESS, "baska@yildizskylab.com"));
        assertEquals(ClubEmailAccounts.Removed.REMOVED, accounts().remove(SUB, ADDRESS));
        assertEquals(List.of("baska@yildizskylab.com"), attributes.get("clubEmail"));
    }

    @Test
    @SuppressWarnings("unchecked")
    void theListIsOnePageOfHoldersBySubWithoutServiceAccounts() {
        TypedQuery<Object[]> list = mock(TypedQuery.class, RETURNS_SELF);
        when(em.createQuery(ClubEmailAccounts.LIST_QUERY, Object[].class)).thenReturn(list);
        when(list.getResultList()).thenReturn(List.of(
                new Object[]{"aaaa", "a@yildizskylab.com"}, new Object[]{"bbbb", "b@yildizskylab.com"}));

        assertEquals(List.of(new ClubEmailAccounts.Holder("aaaa", "a@yildizskylab.com"),
                        new ClubEmailAccounts.Holder("bbbb", "b@yildizskylab.com")),
                accounts().list(20, 2));
        verify(list).setParameter("realm", REALM_ID);
        verify(list).setParameter("name", "clubEmail");
        verify(list).setFirstResult(20);
        verify(list).setMaxResults(2);
        verify(em, never()).find(eq(RealmEntity.class), any(), any(LockModeType.class), anyMap());
        String query = ClubEmailAccounts.LIST_QUERY;
        org.junit.jupiter.api.Assertions.assertTrue(query.contains("u.serviceAccountClientLink is null")
                && query.endsWith("order by u.id, a.value"), query);
    }

    @Test
    void aLockThatCannotBeTakenFailsClosed() {
        when(em.find(eq(RealmEntity.class), eq(REALM_ID), eq(LockModeType.PESSIMISTIC_WRITE), anyMap()))
                .thenThrow(new jakarta.persistence.LockTimeoutException());
        assertThrows(IllegalStateException.class, () -> accounts().put(SUB, ADDRESS, false));
        assertThrows(IllegalStateException.class, () -> accounts().remove(SUB, ADDRESS));
        verify(users, never()).getUserById(any(), anyString());
        verify(person, never()).setSingleAttribute(anyString(), anyString());
    }
}
