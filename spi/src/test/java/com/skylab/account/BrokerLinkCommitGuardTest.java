package com.skylab.account;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.keycloak.authentication.authenticators.broker.AbstractIdpAuthenticator;
import org.keycloak.broker.provider.AbstractIdentityProvider;
import org.keycloak.broker.provider.BrokeredIdentityContext;
import org.keycloak.broker.provider.IdentityBrokerException;
import org.keycloak.common.util.Time;
import org.keycloak.connections.jpa.JpaConnectionProvider;
import jakarta.persistence.EntityManager;
import jakarta.persistence.Query;
import jakarta.persistence.TypedQuery;
import jakarta.ws.rs.core.Response;
import org.keycloak.forms.login.LoginFormsProvider;
import org.keycloak.models.*;
import org.keycloak.services.ErrorPageException;
import org.keycloak.sessions.AuthenticationSessionModel;
import org.keycloak.sessions.RootAuthenticationSessionModel;

import java.util.HashMap;
import java.util.Map;
import java.util.List;
import java.util.concurrent.ConcurrentHashMap;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.*;
import static org.mockito.Mockito.*;

class BrokerLinkCommitGuardTest {
    private final KeycloakSession session = mock(KeycloakSession.class);
    private final RealmModel realm = mock(RealmModel.class);
    private final UserModel user = mock(UserModel.class);
    private final UserProvider users = mock(UserProvider.class);
    private final KeycloakTransactionManager tx = mock(KeycloakTransactionManager.class);
    private final AuthenticationSessionModel auth = mock(AuthenticationSessionModel.class);
    private final SingleUseObjectProvider store = mock(SingleUseObjectProvider.class);
    private final Map<String, Map<String, String>> entries = new ConcurrentHashMap<>();
    private final Map<String, String> notes = new HashMap<>();
    private BrokeredIdentityContext broker;
    private final Query subjectClaim = mock(Query.class, RETURNS_SELF);
    private final Query subjectOwners = mock(Query.class, RETURNS_SELF);
    @SuppressWarnings("unchecked")
    private final TypedQuery<String> linkOwners = mock(TypedQuery.class, RETURNS_SELF);
    @SuppressWarnings("unchecked")
    private final TypedQuery<String> provenOwners = mock(TypedQuery.class, RETURNS_SELF);
    private final LoginFormsProvider form = mock(LoginFormsProvider.class, RETURNS_SELF);
    private final LoginCodeFailureCounter failures = mock(LoginCodeFailureCounter.class);
    private final LoginCodeFailureCounter.Guard persistent = mock(LoginCodeFailureCounter.Guard.class);

    @AfterEach
    void resetClock() { Time.setOffset(0); }

    @BeforeEach
    void setup() {
        when(failures.lock(session, realm, "target")).thenReturn(persistent);
        when(session.singleUseObjects()).thenReturn(store);
        when(session.getTransactionManager()).thenReturn(tx);
        when(session.users()).thenReturn(users);
        when(session.identityProviders()).thenReturn(mock(IdentityProviderStorageProvider.class)); // No department to import.
        when(store.get(anyString())).thenAnswer(c -> entries.get(c.getArgument(0)));
        when(store.remove(anyString())).thenAnswer(c -> entries.remove(c.getArgument(0)));
        doAnswer(c -> entries.put(c.getArgument(0), Map.copyOf(c.getArgument(2))))
                .when(store).put(anyString(), anyLong(), anyMap());
        when(auth.getAuthNote(anyString())).thenAnswer(c -> notes.get(c.getArgument(0)));
        doAnswer(c -> notes.remove(c.getArgument(0))).when(auth).removeAuthNote(anyString());
        when(realm.getId()).thenReturn("realm");
        AuthenticationFlowModel flow = new AuthenticationFlowModel(); flow.setId("first-broker");
        when(realm.getFirstBrokerLoginFlow()).thenReturn(flow);
        AuthenticationExecutionModel prompt = new AuthenticationExecutionModel();
        prompt.setAuthenticator(SkyExistingAccountPrompt.PROVIDER_ID);
        prompt.setRequirement(AuthenticationExecutionModel.Requirement.REQUIRED);
        when(realm.getAuthenticationExecutionsStream("first-broker")).thenAnswer(c -> java.util.stream.Stream.of(prompt));
        var jpa = mock(JpaConnectionProvider.class); var em = mock(EntityManager.class);
        when(session.getProvider(JpaConnectionProvider.class)).thenReturn(jpa); when(jpa.getEntityManager()).thenReturn(em);
        EmailAddressOwnershipTest.runsOn(em, "PostgreSQL");
        when(em.createNativeQuery(contains("pg_try_advisory"))).thenReturn(subjectClaim);
        when(em.createQuery(EmailAddressOwnership.LINK_OWNERS_QUERY, String.class)).thenReturn(linkOwners);
        when(em.createQuery(EmailAddressOwnership.PROVEN_OWNERS_QUERY, String.class)).thenReturn(provenOwners);
        when(linkOwners.getResultList()).thenReturn(List.of()); when(provenOwners.getResultList()).thenReturn(List.of());
        when(em.createNativeQuery(contains("FEDERATED_IDENTITY"))).thenReturn(subjectOwners);
        when(subjectClaim.getSingleResult()).thenReturn(true);
        when(subjectOwners.getResultList()).thenReturn(List.of("target"));
        when(user.getId()).thenReturn("target");
        var root = mock(RootAuthenticationSessionModel.class);
        var client = mock(ClientModel.class);
        when(root.getId()).thenReturn("root");
        when(client.getClientId()).thenReturn("client");
        when(auth.getParentSession()).thenReturn(root);
        when(auth.getClient()).thenReturn(client);
        when(auth.getTabId()).thenReturn("tab");
        IdentityProviderModel idp = new IdentityProviderModel();
        idp.setAlias("OBS"); idp.setEnabled(true);
        when(session.getProvider(LoginFormsProvider.class)).thenReturn(form);
        when(form.createErrorPage(any())).thenAnswer(c -> { // There is no JAX-RS runtime to build one.
            Response page = mock(Response.class);
            when(page.getStatus()).thenReturn(c.<Response.Status>getArgument(0).getStatusCode());
            return page;
        });
        broker = new BrokeredIdentityContext("subject", idp);
        broker.setAuthenticationSession(auth);
        broker.setUserAttribute("schoolEmail", "school@std.yildiz.edu.tr");
        broker.setFirstName("Microsoft"); broker.setLastName("Name");
        FederatedIdentityModel link = new FederatedIdentityModel("OBS", "subject", "school@std.yildiz.edu.tr");
        when(users.getFederatedIdentity(realm, user, "OBS")).thenReturn(link);
        when(users.getUserByFederatedIdentity(realm, link)).thenReturn(user);
    }

    private BrokerLinkCommitGuard.Snapshot snapshot() {
        return new BrokerLinkCommitGuard.Snapshot(true, "primary@example.org", null, "realm", "");
    }

    private void check(BrokerLinkCommitGuard.Snapshots snapshots) {
        BrokerLinkCommitGuard.check(session, realm, user, broker, snapshots, failures);
    }

    private void proof() {
        proof("email_code");
    }

    private void proof(String method) {
        notes.put(BrokerLinkState.REQUIRED, "true"); notes.put(BrokerLinkState.PROOF, "handle");
        new BrokerLinkProofs(store).issueProof("handle",
                BrokerLinkState.binding(realm, auth, broker, user, "primary@example.org"), "", method,
                Time.currentTime() + 600);
    }

    @Test
    void anEmailProofCannotCommitWhenAnotherRequestHasReached100() {
        proof();
        when(persistent.blocked()).thenReturn(true);
        assertThrows(IdentityBrokerException.class, () -> check((s, r, u) -> snapshot()));
        verify(tx).setRollbackOnly();
        verify(user, never()).setFirstName(any());
        verify(user, never()).setLastName(any());
    }

    @Test
    void aPasswordOrPasskeyProofRemainsAvailableForABlockedEmailAccount() {
        proof("password_or_passkey");
        when(persistent.blocked()).thenReturn(true);
        assertDoesNotThrow(() -> check((s, r, u) -> snapshot()));
        verifyNoInteractions(failures);
        verify(user).setFirstName("Microsoft");
        verify(tx, never()).setRollbackOnly();
    }

    @Test
    void anUnavailableCounterRollsBackAnEmailProvenCallbackBeforeTrustedNamesAreWritten() {
        proof();
        when(failures.lock(session, realm, "target")).thenThrow(new IllegalStateException("fixture"));
        assertThrows(IdentityBrokerException.class, () -> check((s, r, u) -> snapshot()));
        verify(tx).setRollbackOnly();
        verify(user, never()).setFirstName(any());
    }

    @Test
    void ordinaryLinkedLoginNativeDuplicateAndA6DoNotEnterTheGuard() {
        when(realm.getFirstBrokerLoginFlow()).thenReturn(null);
        check((s, r, u) -> {
            fail("No lock or snapshot may run outside the prompt's marked path"); return null;
        });
        verifyNoInteractions(tx, store);
    }

    @Test
    void callbackConsumesProofAndUsesTrustedNamesWithoutWritingPrimaryOrVerified() {
        proof();
        check((s, r, u) -> snapshot());
        verify(user).setFirstName("Microsoft"); verify(user).setLastName("Name");
        verify(user, never()).setEmail(any()); verify(user, never()).setEmailVerified(anyBoolean());
        verify(tx, never()).setRollbackOnly();
        assertNull(new BrokerLinkProofs(store).peekProof("handle"));
        assertNull(notes.get(BrokerLinkState.REQUIRED));
    }

    @Test
    void primaryChangingBetweenFlowAndCallbackRollsBackTheNativeLinkTransaction() {
        proof();
        assertThrows(IdentityBrokerException.class, () -> check(
                (s, r, u) -> new BrokerLinkCommitGuard.Snapshot(true, "new@example.org", null, "realm", "")));
        verify(tx).setRollbackOnly();
        verify(user, never()).setFirstName(any()); verify(user, never()).setLastName(any());
    }

    @Test
    void disabledTargetAndChangedOtpCannotCommitALink() {
        proof();
        assertThrows(IdentityBrokerException.class, () -> check(
                (s, r, u) -> new BrokerLinkCommitGuard.Snapshot(false, "primary@example.org", null, "realm", "")));
        verify(tx).setRollbackOnly();
        reset(tx);
        proof();
        assertThrows(IdentityBrokerException.class, () -> check(
                (s, r, u) -> new BrokerLinkCommitGuard.Snapshot(true, "primary@example.org", null, "realm", "new-otp")));
        verify(tx).setRollbackOnly();
    }

    @Test
    void missingExpiredOrReplayedProofIsABlockingRollback() {
        proof();
        new BrokerLinkProofs(store).consumeProof("handle");
        assertThrows(IdentityBrokerException.class,
                () -> check((s, r, u) -> snapshot()));
        verify(tx).setRollbackOnly();
    }

    @Test
    void aPresentMalformedMarkerOrProofWithoutRequiredNeverFallsBackToNative() {
        for (String malformed : List.of("false", "broken", "")) {
            notes.clear(); reset(tx);
            notes.put(BrokerLinkState.REQUIRED, malformed);
            assertThrows(IdentityBrokerException.class,
                    () -> check((s, r, u) -> snapshot()));
            verify(tx).setRollbackOnly();
        }
        notes.clear(); reset(tx);
        notes.put(BrokerLinkState.PROOF, "orphaned-proof");
        assertThrows(IdentityBrokerException.class,
                () -> check((s, r, u) -> snapshot()));
        verify(tx).setRollbackOnly();
    }

    @Test
    void aProofExpiringWhileTheCallbackWaitsForTheTargetLockCannotCommit() {
        proof();
        assertThrows(IdentityBrokerException.class, () -> check(
                (s, r, u) -> {
                    Time.setOffset(BrokerLinkProofs.PROOF_TTL_SECONDS + 1);
                    return snapshot();
                }));
        verify(tx).setRollbackOnly();
        verify(user, never()).setFirstName(any());
    }

    @Test
    void featureOnNativeAndA6CallbacksJoinOnlyTheNarrowSubjectGuard() {
        check((s, r, u) -> {
            fail("An unmarked native callback must not take the proof target/factor locks"); return null;
        });
        verify(subjectClaim).getSingleResult(); verify(subjectOwners).getResultList();
        verify(user, never()).setFirstName(any()); verify(tx, never()).setRollbackOnly();
    }

    /** The first login's second request for an account it opened with the free School e-mail. */
    private void opened() {
        notes.put(AbstractIdpAuthenticator.FIRST_BROKER_LOGIN_SUCCESS, "OBS");
        notes.put(AbstractIdentityProvider.BROKER_REGISTERED_NEW_USER, "true");
        broker.setEmail("school@std.yildiz.edu.tr");
    }

    private void refusedWith(Response.Status status, String message) {
        var refused = assertThrows(ErrorPageException.class, () -> check((s, r, u) -> snapshot()));
        assertEquals(status.getStatusCode(), refused.getResponse().getStatus());
        verify(form).setError(message);
        verify(tx, atLeastOnce()).setRollbackOnly();
        clearInvocations(form, tx);
    }

    @Test
    void aNewAccountLosesTheIdentityToWhoeverLinkedItBetweenTheTwoRequests() {
        opened();
        for (boolean prompt : new boolean[]{true, false}) {
            if (!prompt) when(realm.getFirstBrokerLoginFlow()).thenReturn(null);
            when(linkOwners.getResultList()).thenReturn(List.of("linked-meanwhile"));
            refusedWith(Response.Status.CONFLICT, YtuLinkGuard.SCHOOL_EMAIL_IN_USE);
            when(linkOwners.getResultList()).thenReturn(List.of());
            when(provenOwners.getResultList()).thenReturn(List.of("proven-meanwhile"));
            refusedWith(Response.Status.CONFLICT, YtuLinkGuard.SCHOOL_EMAIL_IN_USE);
            when(provenOwners.getResultList()).thenReturn(List.of());
            // It waits like the first request; the interrupt ends the five seconds at once.
            doAnswer(c -> { Thread.currentThread().interrupt(); return false; }).when(subjectClaim).getSingleResult();
            refusedWith(Response.Status.SERVICE_UNAVAILABLE, YtuLinkGuard.FINISH_BUSY);
            assertTrue(Thread.interrupted());
            doReturn(false, true).when(subjectClaim).getSingleResult();
            assertDoesNotThrow(() -> check((s, r, u) -> snapshot()));
        }
        verify(linkOwners, atLeastOnce()).setParameter("exclude", "target");
        verify(user, never()).setFirstName(any());
    }

    @Test
    void anAddressThatWasAnotherAccountsFromTheStartIsNotAskedForTheNewAccount() {
        opened(); broker.setEmail("typed@example.org");
        when(provenOwners.getResultList()).thenReturn(List.of("older-account"));
        assertDoesNotThrow(() -> check((s, r, u) -> snapshot()));
        // Nor for an account Keycloak found by that address itself.
        notes.remove(AbstractIdentityProvider.BROKER_REGISTERED_NEW_USER); broker.setEmail("school@std.yildiz.edu.tr");
        assertDoesNotThrow(() -> check((s, r, u) -> snapshot()));
        verify(provenOwners, never()).getResultList();
    }

    @Test
    void theChosenAccountLosesTheLinkWhenAThirdAccountProvesTheAddressBeforeTheCallback() {
        proof();
        when(provenOwners.getResultList()).thenReturn(List.of("third-account"));
        refusedWith(Response.Status.CONFLICT, YtuLinkGuard.SCHOOL_EMAIL_IN_USE);
        assertNotNull(new BrokerLinkProofs(store).peekProof("handle"), "the proof was not even looked at");
        verify(user, never()).setFirstName(any());
    }

    @Test
    void aLinkFinishedByAPasswordResetOnTheWayTakesTheProvenNameUnderTheRowLock() {
        notes.put(BrokerLinkState.STAGE, "password");
        broker.setEmail("school@std.yildiz.edu.tr");
        var locked = new java.util.concurrent.atomic.AtomicBoolean();
        doAnswer(c -> { assertTrue(locked.get(), "the row is locked before the name is written"); return null; })
                .when(user).setFirstName(any());
        check((s, r, u) -> { locked.set(true); return snapshot(); });
        verify(user).setFirstName("Microsoft"); verify(user).setLastName("Name");
        assertNull(broker.getEmail(), "no sync mode may copy the School e-mail over the Primary e-mail");
        verify(user, never()).setEmail(any());
        verifyNoInteractions(store);
        verify(tx, never()).setRollbackOnly();
    }

    @Test
    void aBusyTargetRowRollsBackALinkFinishedByAPasswordReset() {
        notes.put(BrokerLinkState.STAGE, "password");
        assertThrows(IdentityBrokerException.class, () -> check((s, r, u) -> {
            throw new IllegalStateException("fixture");
        }));
        verify(tx).setRollbackOnly();
        verify(user, never()).setFirstName(any());
    }

    @Test
    void subjectBusyOrTwoSubjectOwnersRollBackTheLinkInsteadOfWaiting() {
        when(subjectClaim.getSingleResult()).thenReturn(false);
        assertThrows(IdentityBrokerException.class,
                () -> check((s, r, u) -> snapshot()));
        verify(tx).setRollbackOnly(); verify(subjectOwners, never()).getResultList();
        reset(tx); when(subjectClaim.getSingleResult()).thenReturn(true);
        when(subjectOwners.getResultList()).thenReturn(List.of("target", "other-target"));
        assertThrows(IdentityBrokerException.class,
                () -> check((s, r, u) -> snapshot()));
        verify(tx).setRollbackOnly();
    }

    @Test
    void aProofExpiringAfterTheHookStillVetoesTheDatabaseCommitInThePreparePhase() {
        proof();
        check((s, r, u) -> snapshot());
        var prepare = org.mockito.ArgumentCaptor.forClass(KeycloakTransaction.class);
        verify(tx).enlistPrepare(prepare.capture());
        prepare.getValue().begin();
        Time.setOffset(BrokerLinkProofs.PROOF_TTL_SECONDS + 1);
        assertThrows(IdentityBrokerException.class, () -> prepare.getValue().commit());
        verify(tx).setRollbackOnly();
    }

    @Test
    void aPendingProofCannotSurviveOperatorOffOrAChangedEffectiveBrokerFlow() {
        proof(); when(realm.getFirstBrokerLoginFlow()).thenReturn(null);
        assertThrows(IdentityBrokerException.class,
                () -> check((s, r, u) -> snapshot()));
        verify(tx).setRollbackOnly(); reset(tx);
        AuthenticationFlowModel flow = new AuthenticationFlowModel(); flow.setId("first-broker");
        when(realm.getFirstBrokerLoginFlow()).thenReturn(flow);
        proof();
        assertThrows(IdentityBrokerException.class, () -> check(
                (s, r, u) -> new BrokerLinkCommitGuard.Snapshot(true, "primary@example.org", null, "realm", "", false)));
        verify(tx).setRollbackOnly();
    }
}
