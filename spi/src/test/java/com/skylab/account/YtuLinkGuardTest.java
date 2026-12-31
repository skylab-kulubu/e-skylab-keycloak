package com.skylab.account;

import com.skylab.mapper.MicrosoftMapper;
import jakarta.persistence.EntityManager;
import jakarta.persistence.Query;
import jakarta.persistence.TypedQuery;
import jakarta.ws.rs.core.Response;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.keycloak.authentication.authenticators.broker.util.SerializedBrokeredIdentityContext;
import org.keycloak.broker.provider.AbstractIdentityProvider;
import org.keycloak.broker.provider.BrokeredIdentityContext;
import org.keycloak.broker.provider.IdentityProviderMapper;
import org.keycloak.models.FederatedIdentityModel;
import org.keycloak.models.IdentityProviderMapperModel;
import org.keycloak.models.IdentityProviderModel;
import org.keycloak.models.IdentityProviderStorageProvider;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.models.KeycloakTransactionManager;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.models.UserProvider;
import org.keycloak.services.resources.IdentityBrokerService;
import org.keycloak.sessions.AuthenticationSessionModel;

import java.util.List;
import java.util.Map;
import java.util.stream.Stream;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.RETURNS_SELF;
import static org.mockito.Mockito.clearInvocations;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.inOrder;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

/** What the guard asks and when; the real transactions are in tests/existing-account-link.sh. */
class YtuLinkGuardTest {

    private final KeycloakSession session = mock(KeycloakSession.class);
    private final RealmModel realm = mock(RealmModel.class);
    private final UserProvider users = mock(UserProvider.class);
    private final AuthenticationSessionModel auth = mock(AuthenticationSessionModel.class);
    private final UserModel user = mock(UserModel.class);
    private final IdentityProviderMapper school = mock(IdentityProviderMapper.class);
    private final IdentityProviderMapper other = mock(IdentityProviderMapper.class);
    private final MicrosoftMapper department = new MicrosoftMapper();
    private final BrokeredIdentityContext broker;
    private EntityManager em;

    YtuLinkGuardTest() {
        IdentityProviderModel obs = new IdentityProviderModel();
        obs.setAlias("OBS");
        obs.setEnabled(true);
        broker = new BrokeredIdentityContext("subject", obs);
        broker.setAuthenticationSession(auth);
    }

    @BeforeEach
    void setUp() {
        when(realm.getId()).thenReturn("realm-id");
        when(session.users()).thenReturn(users);
        when(user.getId()).thenReturn("own-id");
        when(auth.getAuthenticatedUser()).thenReturn(user);
        when(auth.getAuthNote(IdentityBrokerService.LINKING_IDENTITY_PROVIDER)).thenReturn("root-account-center-OBS");
        IdentityProviderStorageProvider providers = mock(IdentityProviderStorageProvider.class);
        when(session.identityProviders()).thenReturn(providers);
        when(providers.getMappersByAliasStream("OBS")).thenAnswer(call -> Stream.of(
                mapper("school-email-importer", Map.of("jsonField", "userPrincipalName", "userAttribute", "schoolEmail")),
                mapper("university", Map.of("attribute", "university")),
                mapper(MicrosoftMapper.PROVIDER_ID, Map.of())));
        KeycloakSessionFactory factories = mock(KeycloakSessionFactory.class);
        when(session.getKeycloakSessionFactory()).thenReturn(factories);
        when(factories.getProviderFactory(IdentityProviderMapper.class, "school-email-importer")).thenReturn(school);
        when(factories.getProviderFactory(IdentityProviderMapper.class, "university")).thenReturn(other);
        when(factories.getProviderFactory(IdentityProviderMapper.class, MicrosoftMapper.PROVIDER_ID)).thenReturn(department);
        doAnswer(call -> {
            call.<BrokeredIdentityContext>getArgument(3).setUserAttribute("schoolEmail", "Ada@STD.yildiz.edu.tr");
            return null;
        }).when(school).preprocessFederatedIdentity(any(), any(), any(), any());
        em = EmailAddressOwnershipTest.mockDatabase(session, realm);
    }

    private static IdentityProviderMapperModel mapper(String provider, Map<String, String> config) {
        IdentityProviderMapperModel model = new IdentityProviderMapperModel();
        model.setIdentityProviderMapper(provider);
        model.setConfig(config);
        return model;
    }

    @AfterEach
    void clearTheInterrupt() {
        Thread.interrupted();
    }

    @SuppressWarnings("unchecked")
    private TypedQuery<String> answers(String jpql, List<String> owners) {
        TypedQuery<String> query = mock(TypedQuery.class, RETURNS_SELF);
        when(query.getResultList()).thenReturn(owners);
        when(em.createQuery(jpql, String.class)).thenReturn(query);
        return query;
    }

    @Test
    void aFreeSchoolAddressIsLinked() {
        TypedQuery<String> query = answers(EmailAddressOwnership.PROVEN_OWNERS_QUERY, List.of());

        assertNull(YtuLinkGuard.refusal(session, realm, broker));

        verify(query).setParameter("address", "ada@std.yildiz.edu.tr");
        verify(query).setParameter("exclude", "own-id");
        verify(other, never()).preprocessFederatedIdentity(any(), any(), any(), any());
    }

    @Test
    void anAddressProvenOnAnotherAccountIsRefusedAfterTheLockAndBeforeAnyWrite() {
        answers(EmailAddressOwnership.PROVEN_OWNERS_QUERY, List.of("older-account"));

        assertEquals(YtuLinkGuard.SCHOOL_EMAIL_IN_USE, YtuLinkGuard.refusal(session, realm, broker));

        var order = inOrder(school, em);
        order.verify(school).preprocessFederatedIdentity(any(), any(), any(), any());
        order.verify(em, times(2)).createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY);
        order.verify(em).createQuery(EmailAddressOwnership.PROVEN_OWNERS_QUERY, String.class);
        verify(users, never()).addFederatedIdentity(any(), any(), any());
        verify(user, never()).setAttribute(any(), any());
    }

    @Test
    void aYtuAccountLinkedToAnotherAccountIsRefusedToo() {
        TypedQuery<String> query = answers(EmailAddressOwnership.LINK_OWNERS_QUERY, List.of("older-account"));

        assertEquals(YtuLinkGuard.SCHOOL_EMAIL_IN_USE, YtuLinkGuard.refusal(session, realm, broker));

        verify(query).setParameter("subject", "subject");
    }

    @Test
    void theDepartmentOfALinkedAccountIsReadBeforeTheLocksOfTheSecondRequest() {
        KeycloakSessionFactory factories = session.getKeycloakSessionFactory();

        YtuLinkGuard.checkFinishedFirstLogin(session, realm, user, broker, true);

        var order = inOrder(factories, em);
        order.verify(factories).getProviderFactory(IdentityProviderMapper.class, MicrosoftMapper.PROVIDER_ID);
        order.verify(em).createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY);

        // Keycloak imports the department of an account this login opened before it asks here.
        when(auth.getAuthNote(AbstractIdentityProvider.BROKER_REGISTERED_NEW_USER)).thenReturn("true");
        clearInvocations(factories);
        YtuLinkGuard.checkFinishedFirstLogin(session, realm, user, broker, false);
        verify(factories, never()).getProviderFactory(IdentityProviderMapper.class, MicrosoftMapper.PROVIDER_ID);
    }

    @Test
    void anOrdinaryLoginIsNeverAskedAndNeverLocks() {
        when(auth.getAuthNote(IdentityBrokerService.LINKING_IDENTITY_PROVIDER)).thenReturn(null);

        assertNull(YtuLinkGuard.refusal(session, realm, broker));

        verify(em, never()).createNativeQuery(anyString());
        verify(school, never()).preprocessFederatedIdentity(any(), any(), any(), any());
    }

    @Test
    void anAccountThatIsAlreadyLinkedKeepsKeycloaksOwnBehaviour() {
        when(users.getFederatedIdentity(realm, user, "OBS")).thenReturn(new FederatedIdentityModel("OBS", "subject", "ada"));

        assertNull(YtuLinkGuard.refusal(session, realm, broker));

        verify(em, never()).createNativeQuery(anyString());
    }

    @Test
    void aLinkWhoseLocksStayTakenAsksToTryAgainAndRollsNothingBack() {
        KeycloakTransactionManager transaction = mock(KeycloakTransactionManager.class);
        when(session.getTransactionManager()).thenReturn(transaction);
        EmailAddressOwnershipTest.holdLocksElsewhere(em);

        assertEquals(YtuLinkGuard.BUSY, YtuLinkGuard.refusal(session, realm, broker));

        verify(em, never()).createQuery(anyString(), eq(String.class));
        verify(transaction, never()).setRollbackOnly();
        assertEquals(Response.Status.SERVICE_UNAVAILABLE, YtuLinkGuard.status(YtuLinkGuard.BUSY));
        assertEquals(Response.Status.CONFLICT, YtuLinkGuard.status(YtuLinkGuard.SCHOOL_EMAIL_IN_USE));
    }

    @Test
    void aLinkThatCannotBeCheckedIsNotMade() {
        KeycloakTransactionManager transaction = mock(KeycloakTransactionManager.class);
        when(session.getTransactionManager()).thenReturn(transaction);
        when(em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY).getSingleResult())
                .thenThrow(new IllegalStateException("fixture"));

        assertThrows(IllegalStateException.class, () -> YtuLinkGuard.refusal(session, realm, broker));

        verify(transaction).setRollbackOnly();
    }

    @Test
    void aNewAccountAsksForTheAddressOnlyWhenTheFirstStepFoundItFree() {
        TypedQuery<String> query = answers(EmailAddressOwnership.PROVEN_OWNERS_QUERY, List.of("linked-meanwhile"));
        SerializedBrokeredIdentityContext first = new SerializedBrokeredIdentityContext();
        first.setId("subject");
        first.setIdentityProviderId("OBS");
        first.setSingleAttribute("schoolEmail", "Ada@STD.yildiz.edu.tr");

        // The profile page's path: the address was another account's before this login began.
        assertNull(YtuLinkGuard.refusalToOpen(session, realm, first));

        first.setEmail("ada@std.yildiz.edu.tr");
        assertEquals(YtuLinkGuard.SCHOOL_EMAIL_IN_USE, YtuLinkGuard.refusalToOpen(session, realm, first));
        verify(query).setParameter("exclude", "");
    }

    @Test
    void theAccountChosenOnThePromptIsRefusedWhenAThirdAccountHasProvenTheAddress() {
        TypedQuery<String> query = answers(EmailAddressOwnership.PROVEN_OWNERS_QUERY, List.of("third-account"));
        SerializedBrokeredIdentityContext first = new SerializedBrokeredIdentityContext();
        first.setId("subject");
        first.setIdentityProviderId("OBS");
        first.setSingleAttribute("schoolEmail", "Ada@STD.yildiz.edu.tr");

        assertEquals(YtuLinkGuard.SCHOOL_EMAIL_IN_USE, YtuLinkGuard.refusalToChoose(session, realm, user, first));
        verify(query).setParameter("exclude", "own-id");
        verify(query).setParameter("address", "ada@std.yildiz.edu.tr");

        // The sign-in code may already hold the chosen account's row: one try, no wait.
        Query locks = em.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY);
        clearInvocations(locks);
        when(locks.getSingleResult()).thenReturn(false);
        assertEquals(YtuLinkGuard.BUSY, YtuLinkGuard.refusalToChoose(session, realm, user, first));
        verify(locks, times(1)).getSingleResult();
    }
}
