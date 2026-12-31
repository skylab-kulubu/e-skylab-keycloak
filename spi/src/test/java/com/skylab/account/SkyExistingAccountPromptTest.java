package com.skylab.account;

import com.skylab.broker.SkyMicrosoftIdentityProvider;
import com.skylab.broker.SkyMicrosoftIdentityProviderFactory;
import jakarta.persistence.EntityManager;
import jakarta.persistence.TypedQuery;
import jakarta.ws.rs.core.MultivaluedHashMap;
import jakarta.ws.rs.core.MultivaluedMap;
import jakarta.ws.rs.core.Response;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.keycloak.authentication.AuthenticationFlowContext;
import org.keycloak.authentication.AuthenticationFlowError;
import org.keycloak.authentication.AuthenticationProcessor;
import org.keycloak.authentication.authenticators.broker.AbstractIdpAuthenticator;
import org.keycloak.authentication.authenticators.broker.util.ExistingUserInfo;
import org.keycloak.authentication.authenticators.broker.util.SerializedBrokeredIdentityContext;
import org.keycloak.broker.provider.DefaultDataMarshaller;
import org.keycloak.broker.provider.IdentityProvider;
import org.keycloak.broker.social.SocialIdentityProvider;
import org.keycloak.common.Profile;
import org.keycloak.common.util.Time;
import org.keycloak.credential.CredentialInput;
import org.keycloak.credential.CredentialModel;
import org.keycloak.credential.hash.PasswordHashProvider;
import org.keycloak.events.EventBuilder;
import org.keycloak.forms.login.LoginFormsProvider;
import org.keycloak.http.HttpRequest;
import org.keycloak.models.*;
import org.keycloak.sessions.AuthenticationSessionModel;
import org.keycloak.sessions.RootAuthenticationSessionModel;
import org.keycloak.userprofile.UserProfileProvider;
import org.mockito.ArgumentCaptor;

import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicReference;
import java.util.stream.Stream;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.*;
import static org.mockito.Mockito.*;

class SkyExistingAccountPromptTest {
    private final AuthenticationFlowContext context = mock(AuthenticationFlowContext.class);
    private final KeycloakSession session = mock(KeycloakSession.class);
    private final RealmModel realm = mock(RealmModel.class);
    private final UserProvider users = mock(UserProvider.class);
    private final UserModel target = mock(UserModel.class);
    private final AuthenticationSessionModel auth = mock(AuthenticationSessionModel.class);
    private final LoginFormsProvider form = mock(LoginFormsProvider.class, RETURNS_SELF);
    private final LoginCodeMail mail = mock(LoginCodeMail.class);
    private final LoginCodeFailureCounter failures = mock(LoginCodeFailureCounter.class);
    private final LoginCodeFailureCounter.Guard persistent = mock(LoginCodeFailureCounter.Guard.class);
    private final Map<String, String> notes = new HashMap<>();
    private final Map<String, Object> attributes = new HashMap<>();
    private final MultivaluedMap<String, String> posted = new MultivaluedHashMap<>();
    private final AtomicReference<UserModel> current = new AtomicReference<>();
    private final SkyExistingAccountPrompt step = new SkyExistingAccountPrompt(
            new EmailCodeSettings("OBS", 500, null, 10), mail, failures);

    private EntityManager database;

    private static boolean profileWasSet;

    @BeforeAll
    static void keycloakProfile() {
        // Keycloak's password form reads the feature profile (passkeys).
        profileWasSet = Profile.getInstance() != null;
        if (!profileWasSet) Profile.defaults();
    }

    @AfterAll
    static void resetProfile() { if (!profileWasSet) Profile.reset(); }

    @AfterEach
    void resetClock() { Time.setOffset(0); }

    @BeforeEach
    void setup() {
        when(failures.lock(session, realm, "target")).thenReturn(persistent);
        when(context.getSession()).thenReturn(session); when(context.getRealm()).thenReturn(realm);
        when(context.getAuthenticationSession()).thenReturn(auth); when(auth.getRealm()).thenReturn(realm);
        when(context.getUser()).thenAnswer(c -> current.get());
        doAnswer(c -> { current.set(c.getArgument(0)); return null; }).when(context).setUser(any());
        // Since Keycloak 26.8.3 clearUser() restarts the whole flow and drops every auth note.
        doThrow(new AssertionError("clearUser restarts the whole flow")).when(context).clearUser();
        doAnswer(c -> {
            notes.clear(); current.set(null); // AuthenticationProcessor.resetFlow, before its listener.
            c.<Runnable>getArgument(0).run();
            return null;
        }).when(context).resetFlow(any(Runnable.class));
        when(context.form()).thenReturn(form);
        when(form.createForm(anyString())).thenReturn(mock(Response.class));
        when(form.createLoginTotp()).thenReturn(mock(Response.class));
        when(form.createLoginUsernamePassword()).thenReturn(mock(Response.class));
        when(form.setAttribute(anyString(), any())).thenAnswer(c -> {
            attributes.put(c.getArgument(0), c.getArgument(1)); return form;
        });
        when(context.getEvent()).thenReturn(mock(EventBuilder.class, RETURNS_SELF));
        when(context.getExecution()).thenReturn(mock(AuthenticationExecutionModel.class));
        when(session.getProvider(PasswordHashProvider.class)).thenReturn(mock(PasswordHashProvider.class));
        HttpRequest request = mock(HttpRequest.class);
        when(context.getHttpRequest()).thenReturn(request); when(request.getDecodedFormParameters()).thenReturn(posted);
        when(auth.getAuthNote(anyString())).thenAnswer(c -> notes.get(c.getArgument(0)));
        doAnswer(c -> notes.put(c.getArgument(0), c.getArgument(1))).when(auth).setAuthNote(anyString(), anyString());
        doAnswer(c -> notes.remove(c.getArgument(0))).when(auth).removeAuthNote(anyString());
        when(realm.getId()).thenReturn("realm"); when(realm.isLoginWithEmailAllowed()).thenReturn(true);
        database = EmailAddressOwnershipTest.mockDatabase(session, realm);
        KeycloakContext keycloak = mock(KeycloakContext.class);
        when(session.getContext()).thenReturn(keycloak); when(keycloak.getRealm()).thenReturn(realm);
        when(realm.getWebAuthnPolicyPasswordless()).thenReturn(new WebAuthnPolicy());
        when(session.users()).thenReturn(users);
        when(users.searchForUserStream(eq(realm), anyMap(), anyInt(), anyInt())).thenAnswer(c -> Stream.empty());
        when(users.getUserByEmail(realm, "personal@example.org")).thenReturn(target);
        when(users.getUserById(realm, "target")).thenReturn(target);
        when(target.getId()).thenReturn("target"); when(target.getUsername()).thenReturn("canonical.user");
        when(target.getEmail()).thenReturn("primary@example.org"); when(target.isEnabled()).thenReturn(true);
        var credentials = mock(SubjectCredentialManager.class);
        when(target.credentialManager()).thenReturn(credentials);
        when(credentials.getStoredCredentialsByTypeStream("otp")).thenAnswer(c -> Stream.empty());
        var root = mock(RootAuthenticationSessionModel.class); var client = mock(ClientModel.class);
        when(root.getId()).thenReturn("root"); when(auth.getParentSession()).thenReturn(root);
        when(client.getClientId()).thenReturn("client"); when(auth.getClient()).thenReturn(client);
        when(auth.getTabId()).thenReturn("tab");
        var entries = new ConcurrentHashMap<String, Map<String, String>>();
        var store = mock(SingleUseObjectProvider.class); when(session.singleUseObjects()).thenReturn(store);
        when(store.get(anyString())).thenAnswer(c -> entries.get(c.getArgument(0)));
        when(store.remove(anyString())).thenAnswer(c -> entries.remove(c.getArgument(0)));
        when(store.putIfAbsent(anyString(), anyLong())).thenAnswer(c -> entries.putIfAbsent(c.getArgument(0), Map.of()) == null);
        doAnswer(c -> entries.put(c.getArgument(0), Map.copyOf(c.getArgument(2))))
                .when(store).put(anyString(), anyLong(), anyMap());
        IdentityProviderModel obs = new IdentityProviderModel();
        obs.setAlias("OBS"); obs.setProviderId("microsoft"); obs.setEnabled(true);
        var providers = mock(IdentityProviderStorageProvider.class);
        when(session.identityProviders()).thenReturn(providers); when(providers.getByAlias("OBS")).thenReturn(obs);
        var factory = mock(SkyMicrosoftIdentityProviderFactory.class);
        when(factory.getId()).thenReturn("microsoft");
        var provider = mock(SkyMicrosoftIdentityProvider.class);
        when(factory.create(session, obs)).thenReturn(provider);
        when(provider.getMarshaller()).thenReturn(new DefaultDataMarshaller());
        var sessionFactory = mock(KeycloakSessionFactory.class);
        when(session.getKeycloakSessionFactory()).thenReturn(sessionFactory);
        when(sessionFactory.getProviderFactoriesStream(IdentityProvider.class)).thenAnswer(c -> Stream.of(factory));
        when(sessionFactory.getProviderFactoriesStream(SocialIdentityProvider.class)).thenAnswer(c -> Stream.empty());
        SerializedBrokeredIdentityContext broker = new SerializedBrokeredIdentityContext();
        broker.setIdentityProviderId("OBS"); broker.setId("subject"); broker.setBrokerUserId("OBS.subject");
        broker.setUsername("school@std.yildiz.edu.tr"); broker.setModelUsername("school@std.yildiz.edu.tr");
        broker.setFirstName("Microsoft"); broker.setLastName("Name");
        broker.setEmail("school@std.yildiz.edu.tr");
        broker.setSingleAttribute("schoolEmail", "school@std.yildiz.edu.tr");
        broker.saveToAuthenticationSession(auth, AbstractIdpAuthenticator.BROKERED_CONTEXT_NOTE);
    }

    private void action(String action, String field, String value) {
        posted.clear();
        if (action != null) posted.putSingle(SkyExistingAccountPrompt.ACTION, action);
        if (field != null) posted.putSingle(field, value);
        attributes.clear(); step.action(context);
    }

    private String send() {
        action("send", "username", "personal@example.org");
        ArgumentCaptor<String> code = ArgumentCaptor.forClass(String.class);
        verify(mail).sendCode(eq(context), eq(target), eq("primary@example.org"), code.capture(), eq("link"));
        return code.getValue();
    }

    @Test
    void thePersistentLimitSuppressesANewLinkMailWithoutChangingTheCodePage() {
        when(persistent.blocked()).thenReturn(true);
        action("send", "username", "personal@example.org");
        assertEquals("code", attributes.get("skyExistingAccountStage"));
        assertEquals("", notes.get(BrokerLinkState.TARGET));
        verify(mail, never()).sendCode(any(), any(), anyString(), anyString(), anyString());
        verify(context, never()).success();
    }

    @Test
    void aPreviouslyIssuedCorrectLinkCodeCannotPassAt100() {
        String code = send();
        when(persistent.blocked()).thenReturn(true);
        action("verify", "code", code);
        assertEquals("wrong_code", attributes.get("skyExistingAccountError"));
        assertNull(notes.get(BrokerLinkState.PROOF));
        verify(context, never()).success();
        verify(persistent, never()).wrongCode();
        verify(mail, never()).consecutiveAlarm(any(), anyInt());
    }

    @Test
    void aComparedWrongLinkCodeAt99SharesTheCounterAndAlarmsOnce() {
        String code = send();
        when(persistent.wrongCode()).thenReturn(true);
        action("verify", "code", (code.charAt(0) == '9' ? "0" : "9") + code.substring(1));
        verify(persistent).wrongCode();
        verify(mail).consecutiveAlarm(context, 100);
        assertEquals("wrong_code", attributes.get("skyExistingAccountError"));
        verify(context, never()).success();
    }

    @Test
    void firstLoginAsksBeforeCreatingAnyAccount() {
        step.authenticate(context);
        assertEquals("question", attributes.get("skyExistingAccountStage"));
        verify(users, never()).addUser(any(), anyString()); verify(context, never()).success();
    }

    @Test
    void aMicrosoftProvenSchoolAddressSuggestsItsUniquePersonalEmailHolderWithoutProvingIt() {
        when(users.searchForUserStream(eq(realm), argThat((Map<String, String> values) ->
                        "school@std.yildiz.edu.tr".equals(values.get("personalEmail"))), anyInt(), anyInt()))
                .thenAnswer(c -> Stream.of(target));
        when(target.getFirstAttribute("personalEmail")).thenReturn("SCHOOL@std.yildiz.edu.tr");
        when(target.getFirstAttribute("personalEmailVerifiedAt")).thenReturn("2026-10-01T00:00:00Z");
        step.authenticate(context);
        assertEquals(true, attributes.get("skyExistingAccountSchoolCandidate"));
        action("existing", null, null);
        assertEquals("school@std.yildiz.edu.tr", attributes.get("skyExistingAccountIdentifier"));
        assertFalse(attributes.containsValue("canonical.user"));
        assertFalse(attributes.containsValue("primary@example.org"));
        assertNull(current.get()); verifyNoInteractions(mail); verify(context, never()).success();
    }

    @Test
    void nativeDuplicateAndAnAlreadyAuthenticatedLinkSkipThePrompt() {
        when(users.getUserByEmail(realm, "school@std.yildiz.edu.tr")).thenReturn(target);
        step.authenticate(context);
        verify(context).success(); verifyNoInteractions(mail);
        clearInvocations(context);
        current.set(target); step.authenticate(context); verify(context).success();
    }

    @Test
    void aNewAccountIsNotOpenedOnceTheYtuAccountWasLinkedElsewhereMeanwhile() {
        @SuppressWarnings("unchecked")
        TypedQuery<String> owners = mock(TypedQuery.class, RETURNS_SELF);
        when(owners.getResultList()).thenReturn(java.util.List.of("linked-meanwhile"));
        when(database.createQuery(EmailAddressOwnership.PROVEN_OWNERS_QUERY, String.class)).thenReturn(owners);
        when(form.setError(YtuLinkGuard.SCHOOL_EMAIL_IN_USE)).thenReturn(form);
        Response refusal = mock(Response.class);
        when(form.createErrorPage(Response.Status.CONFLICT)).thenReturn(refusal);

        action("new-account", null, null);
        verify(context).challenge(refusal);

        notes.put(BrokerLinkState.STAGE, "new-account"); // After a new start of the flow.
        step.authenticate(context);
        verify(context, times(2)).challenge(refusal);
        verify(context, never()).success();
    }

    @Test
    void aNewAccountWhoseLocksStayTakenIsNotOpenedAndTheReloadedPageAsksAgain() {
        when(form.setError(YtuLinkGuard.BUSY)).thenReturn(form);
        Response tryAgain = mock(Response.class);
        when(form.createErrorPage(Response.Status.SERVICE_UNAVAILABLE)).thenReturn(tryAgain);
        EmailAddressOwnershipTest.holdLocksElsewhere(database);

        action("new-account", null, null);
        assertTrue(Thread.interrupted());
        verify(context).challenge(tryAgain); verify(context, never()).success();

        var locks = database.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY);
        doReturn(true).when(locks).getSingleResult();
        step.authenticate(context); // The reload.
        verify(context).success();
        assertNull(notes.get(BrokerLinkState.STAGE));
    }

    @SuppressWarnings("unchecked")
    private void provenOnAThirdAccount() {
        TypedQuery<String> owners = mock(TypedQuery.class, RETURNS_SELF);
        when(owners.getResultList()).thenReturn(java.util.List.of("third-account"));
        when(database.createQuery(EmailAddressOwnership.PROVEN_OWNERS_QUERY, String.class)).thenReturn(owners);
    }

    @Test
    void theChosenAccountIsNotLinkedWhenAThirdAccountHasProvenTheSchoolAddress() {
        String code = send();
        provenOnAThirdAccount();

        action("verify", "code", code);

        verify(context, never()).success();
        assertNull(notes.get(BrokerLinkState.PROOF)); assertNull(notes.get(BrokerLinkState.REQUIRED));
        assertNull(current.get(), "a new start drops the proven person");
        step.authenticate(context);
        assertEquals("identifier", attributes.get("skyExistingAccountStage"));
        assertEquals("school_email_in_use", attributes.get("skyExistingAccountError"));
        assertEquals("school@std.yildiz.edu.tr", attributes.get("skyExistingAccountIdentifier"));
        assertFalse(attributes.containsValue("third-account"));
    }

    @Test
    void theChosenAccountIsNotLinkedWhileAnotherRequestHoldsTheAddress() {
        String code = send();
        when(database.createNativeQuery(OwnershipKeys.TRY_LOCK_QUERY).getSingleResult()).thenReturn(false);

        action("verify", "code", code);

        verify(context, never()).success(); assertNull(notes.get(BrokerLinkState.PROOF));
        step.authenticate(context);
        assertEquals("identifier", attributes.get("skyExistingAccountStage"));
        assertEquals("try_again", attributes.get("skyExistingAccountError"));
    }

    /** The profile page of a first login that opens an account, answered with these usernames. */
    private void reviewProfile(String... usernames) {
        posted.clear();
        posted.put("username", java.util.List.of(usernames));
        new SkyExistingAccountPromptFactory.Review().create(session).action(context);
    }

    private void postProfile(Map<String, String> fields) {
        posted.clear();
        fields.forEach(posted::putSingle);
        new SkyExistingAccountPromptFactory.Review().create(session).action(context);
    }

    private Response profilePage() {
        when(form.setErrors(anyList())).thenReturn(form);
        when(form.setFormData(any())).thenReturn(form);
        Response page = mock(Response.class);
        when(form.createUpdateProfilePage()).thenReturn(page);
        return page;
    }

    @Test
    void theProfilePageRefusesAUsernameThatIsAnAddressUnlessMicrosoftSentIt() {
        Response page = profilePage();

        for (String[] typed : new String[][]{{"victim@example.org"}, {" victim@example.org "}, {"@"}, {"ada", "victim@example.org"}}) {
            clearInvocations(context, form);
            reviewProfile(typed);
            verify(context).challenge(page);
            verify(form).setErrors(argThat(errors -> errors.size() == 1 && "username".equals(errors.getFirst().getField())
                    && "usernameWithAtMessage".equals(errors.getFirst().getMessage())));
            verify(form).setFormData(posted);
            verify(context, never()).success();
        }
        verify(session, never()).getProvider(UserProfileProvider.class);

        // Everything else is Keycloak's own page: here it stops at the profile provider this test lacks.
        for (String typed : new String[]{"ada.lovelace", "School@STD.yildiz.edu.tr"}) {
            assertThrows(NullPointerException.class, () -> reviewProfile(typed));
        }
        verify(session, times(2)).getProvider(UserProfileProvider.class);
    }

    /** Keycloak strips "user.attributes." from posted names; its map order decides which username stays. */
    @Test
    void theProfilePageRefusesAnAddressInKeycloaksOtherUsernameFieldToo() {
        Response page = profilePage();
        String other = "user.attributes.username";
        String microsoft = "school@std.yildiz.edu.tr";
        Map<String, String> many = new HashMap<>(Map.of("username", microsoft, other, "victim@example.org"));
        for (int field = 0; field < 500; field++) many.put("field" + field, "x");

        for (Map<String, String> fields : List.of(
                Map.of(other, "victim@example.org"),
                Map.of("username", "ada.lovelace", other, "victim@example.org"),
                Map.of("username", "victim@example.org", other, microsoft),
                many)) {
            clearInvocations(context, form);
            postProfile(fields);
            verify(context).challenge(page);
            verify(form).setErrors(anyList());
        }
        verify(session, never()).getProvider(UserProfileProvider.class);

        for (Map<String, String> fields : List.of(
                Map.of(other, "ada.lovelace"),
                Map.of(other, microsoft),
                Map.of("username", microsoft, other, "ada.lovelace"))) {
            assertThrows(NullPointerException.class, () -> postProfile(fields));
        }
        verify(session, times(3)).getProvider(UserProfileProvider.class);
    }

    /** The page opens with the name Microsoft sent, an address, in the field: only a change is refused. */
    @Test
    void theAddressMicrosoftPutInTheUsernameFieldGivesNoErrorUntilThePersonChangesIt() {
        Response page = profilePage();
        notes.put(AbstractIdpAuthenticator.ENFORCE_UPDATE_PROFILE, "true");
        String prefilled = SerializedBrokeredIdentityContext
                .readFromAuthenticationSession(auth, AbstractIdpAuthenticator.BROKERED_CONTEXT_NOTE).getUsername();
        assertEquals("school@std.yildiz.edu.tr", prefilled);

        new SkyExistingAccountPromptFactory.Review().create(session).authenticate(context);
        verify(context).challenge(page);
        verify(form, never()).setErrors(anyList());

        assertThrows(NullPointerException.class, () -> reviewProfile(prefilled)); // On to Keycloak's own page.
        verify(form, never()).setErrors(anyList());

        reviewProfile("other." + prefilled);
        verify(form).setErrors(anyList());
    }

    @Test
    void anExplicitNewAccountChoiceContinuesWithoutAuthenticatingOrChangingAnExistingUser() {
        action("new-account", null, null);
        verify(context).success(); assertNull(current.get());
        verifyNoInteractions(mail); verify(target, never()).setEmail(any());
    }

    @Test
    void linkCodeGoesToCurrentPrimaryAndCompletesAProvenCandidateWithoutPrimaryMutation() {
        String code = send();
        assertEquals("code", attributes.get("skyExistingAccountStage"));
        assertFalse(attributes.containsValue("primary@example.org"));
        action("verify", "code", code);
        verify(context).success(); assertSame(target, current.get());
        assertEquals("true", notes.get(BrokerLinkState.REQUIRED));
        assertNotNull(BrokerLinkState.proof(session, auth));
        assertNull(SkyExistingAccountPrompt.broker(context).getEmail());
        verify(target, never()).setEmail(any()); verify(target, never()).setEmailVerified(anyBoolean());
        verify(users, never()).addFederatedIdentity(any(), any(), any());
    }

    @Test
    void unknownIdentifierGetsTheSameCodePageWithoutMail() {
        action("send", "username", "unknown@example.org");
        assertEquals("code", attributes.get("skyExistingAccountStage")); verifyNoInteractions(mail);
        assertNotNull(new BrokerLinkProofs(session.singleUseObjects()).waiting(notes.get(BrokerLinkState.CODE)));
        assertNull(current.get()); verify(context, never()).success();
    }

    @Test
    void changingPrimaryOrLinkingAnotherMicrosoftIdentityWhileWaitingInvalidatesTheCode() {
        String code = send();
        when(target.getEmail()).thenReturn("changed@example.org");
        action("verify", "code", code);
        assertEquals("code_expired", attributes.get("skyExistingAccountError"));
        verify(context, never()).success(); assertNull(notes.get(BrokerLinkState.REQUIRED));
    }

    @Test
    void anExistingMicrosoftLinkIsNeverOverridden() {
        when(users.getFederatedIdentity(realm, target, "OBS"))
                .thenReturn(new FederatedIdentityModel("OBS", "other-subject", "other-school"));
        action("send", "username", "personal@example.org");
        assertEquals("code", attributes.get("skyExistingAccountStage")); verifyNoInteractions(mail);
        verify(users, never()).removeFederatedIdentity(any(), any(), anyString());
    }

    @Test
    void aMarkedButInvalidProofBlocksInsteadOfFallingThroughToCreateUser() {
        notes.put(BrokerLinkState.REQUIRED, "true"); notes.put(BrokerLinkState.PROOF, "missing");
        new SkyExistingAccountPromptFactory.Proven().create(session).authenticate(context);
        verify(context).failureChallenge(any(), any()); verify(context, never()).attempted();
        verify(context, never()).success(); verify(users, never()).addUser(any(), anyString());
    }

    @Test
    void explicitEscapeFromAFailedProofRestoresTheBrokerAfterNativeResetClearsEveryAuthNote() {
        String code = send(); action("verify", "code", code);
        String proofHandle = notes.get(BrokerLinkState.PROOF);
        assertNull(SkyExistingAccountPrompt.broker(context).getEmail());
        doAnswer(call -> {
            notes.clear(); // AuthenticationProcessor.resetFlow does this BEFORE running the listener.
            call.<Runnable>getArgument(0).run();
            return null;
        }).when(context).resetFlow(any(Runnable.class));
        posted.clear(); posted.putSingle(SkyExistingAccountPrompt.ACTION, "new-account");
        new SkyExistingAccountPromptFactory.Proven().create(session).action(context);
        assertEquals("school@std.yildiz.edu.tr", SkyExistingAccountPrompt.broker(context).getEmail());
        assertEquals("new-account", notes.get(BrokerLinkState.STAGE));
        assertNull(notes.get(BrokerLinkState.PROOF));
        assertNull(new BrokerLinkProofs(session.singleUseObjects()).peekProof(proofHandle));
    }

    @Test
    void nativePasswordPasskeyAndOtpKeepCredentialBookkeepingOnlyForTheSelectedTarget() throws Exception {
        var adapter = SkyExistingAccountPrompt.class.getDeclaredMethod("nativeContext",
                AuthenticationFlowContext.class, Runnable.class);
        adapter.setAccessible(true);
        var completed = new java.util.concurrent.atomic.AtomicInteger();
        AuthenticationFlowContext nativeContext = (AuthenticationFlowContext) adapter.invoke(step, context,
                (Runnable) completed::incrementAndGet);
        notes.put(BrokerLinkState.TARGET, target.getId()); current.set(target);
        for (String category : new String[]{"password", "webauthn-passwordless", "otp"}) {
            notes.remove(AuthenticationProcessor.AUTHN_CREDENTIALS);
            nativeContext.success(category);
            assertTrue(notes.get(AuthenticationProcessor.AUTHN_CREDENTIALS).contains(category));
        }
        assertEquals(3, completed.get());
        notes.remove(AuthenticationProcessor.AUTHN_CREDENTIALS);
        notes.put(BrokerLinkState.TARGET, "another-user");
        nativeContext.success("password");
        assertNull(notes.get(AuthenticationProcessor.AUTHN_CREDENTIALS));
        verify(context, never()).success(); // The adapter holds completion for the next factor.
    }

    @Test
    void aChangeAfterAFactorSelectedThePersonStartsAgainAtTheIdentifierInsteadOfClearingThem() {
        send();
        String codeHandle = notes.get(BrokerLinkState.CODE);
        // As at the TOTP step: a first factor selected the person.
        current.set(target);
        notes.put(BrokerLinkState.STAGE, "otp");

        action("change", null, null);

        verify(context).resetFlow(any(Runnable.class));
        assertNull(current.get());
        assertEquals("identifier", notes.get(BrokerLinkState.STAGE));
        assertEquals("school@std.yildiz.edu.tr", SkyExistingAccountPrompt.broker(context).getEmail());
        assertNull(notes.get(BrokerLinkState.TARGET));
        assertNull(new BrokerLinkProofs(session.singleUseObjects()).waiting(codeHandle));
        verify(context, never()).success();
    }

    @Test
    void aNewAccountChoiceAfterAFactorSelectedThePersonStartsAgainAtAccountCreation() {
        current.set(target);
        notes.put(BrokerLinkState.STAGE, "otp");

        action("new-account", null, null);

        verify(context).resetFlow(any(Runnable.class));
        assertNull(current.get());
        assertEquals("new-account", notes.get(BrokerLinkState.STAGE));
        assertNotNull(SkyExistingAccountPrompt.broker(context));
        verify(context, never()).success();
        step.authenticate(context);
        verify(context).success();
    }

    @Test
    void anotherIdentifierAfterAFactorSelectedThePersonStartsAgainWithTryAgain() {
        current.set(target);
        notes.put(BrokerLinkState.STAGE, "otp");

        action("send", "username", "personal@example.org");

        verify(context).resetFlow(any(Runnable.class));
        verifyNoInteractions(mail);
        assertEquals("identifier", notes.get(BrokerLinkState.STAGE));
        assertEquals("personal@example.org", notes.get(BrokerLinkState.IDENTIFIER));
        attributes.clear();
        step.authenticate(context);
        assertEquals("identifier", attributes.get("skyExistingAccountStage"));
        assertEquals("try_again", attributes.get("skyExistingAccountError"));
        assertNull(notes.get(BrokerLinkState.ERROR), "the error is shown once");
        attributes.clear();
        step.authenticate(context);
        assertNull(attributes.get("skyExistingAccountError"));
    }

    @Test
    void aCounterBlockedBetweenTheCodeAndTheLinkStartsAgainAtTheIdentifier() {
        String code = send();
        when(persistent.blocked()).thenReturn(false, true);

        action("verify", "code", code);

        verify(context).resetFlow(any(Runnable.class));
        assertNull(current.get());
        assertNull(notes.get(BrokerLinkState.PROOF));
        assertEquals("identifier", notes.get(BrokerLinkState.STAGE));
        assertEquals("try_again", notes.get(BrokerLinkState.ERROR));
        verify(context, never()).success();
    }

    /** The target has an authenticator app; its stored secret is {@code secret}. */
    private void authenticatorApp(String secret) {
        CredentialModel app = new CredentialModel();
        app.setId("app"); app.setCredentialData("{}"); app.setSecretData(secret);
        when(target.credentialManager().getStoredCredentialsByTypeStream("otp")).thenAnswer(c -> Stream.of(app));
    }

    private void assertStartedAgainAtTheIdentifier(String error) {
        assertNull(current.get());
        assertEquals("identifier", notes.get(BrokerLinkState.STAGE));
        assertEquals("personal@example.org", notes.get(BrokerLinkState.IDENTIFIER));
        assertNull(notes.get(BrokerLinkState.PROOF));
        verify(context, never()).success();
        attributes.clear();
        step.authenticate(context);
        assertEquals("identifier", attributes.get("skyExistingAccountStage"));
        assertEquals(error, attributes.get("skyExistingAccountError"));
    }

    @Test
    void theTotpPageStartsAgainWithAMessageOnceTheTenMinutesAreOver() {
        authenticatorApp("secret");
        for (boolean reload : new boolean[]{false, true}) {
            clearInvocations(context, mail);
            action("verify", "code", send());
            assertEquals("otp", notes.get(BrokerLinkState.STAGE));
            assertSame(target, current.get());
            Time.setOffset(LoginCodes.TTL_SECONDS + 1);

            if (reload) step.authenticate(context);
            else action(null, "otp", "123456");

            verify(context).resetFlow(any(Runnable.class));
            assertStartedAgainAtTheIdentifier("link_expired");
            Time.setOffset(0);
        }
    }

    @Test
    void theRightPasswordAfterTheTenMinutesStartsAgainWithAMessage() {
        when(users.getUserByUsername(realm, "canonical.user")).thenReturn(target);
        acceptsPassword(target, "right");
        action("password", "username", "personal@example.org");
        Time.setOffset(LoginCodes.TTL_SECONDS + 1);

        postPassword("personal@example.org", "right");

        assertStartedAgainAtTheIdentifier("link_expired");
    }

    @Test
    void anAuthenticatorAppChangedMeanwhileStartsAgainInsteadOfShowingTheSameErrorOnEveryReload() {
        authenticatorApp("secret");
        action("verify", "code", send());
        authenticatorApp("another-secret");

        action(null, "otp", "123456");

        assertStartedAgainAtTheIdentifier("try_again");
    }

    @Test
    void aNewStartSchedulesThePersonalEmailOfferOfTheNewAccountAgain() {
        RequiredActionProviderModel offer = new RequiredActionProviderModel();
        offer.setEnabled(true);
        when(realm.getRequiredActionProviderByAlias(PersonalEmailOffer.PROVIDER_ID)).thenReturn(offer);
        notes.put(PersonalEmailOffer.SCHEDULED_NOTE, "school@std.yildiz.edu.tr");
        current.set(target);
        notes.put(BrokerLinkState.STAGE, "otp");

        action("new-account", null, null);

        assertEquals("school@std.yildiz.edu.tr", notes.get(PersonalEmailOffer.SCHEDULED_NOTE));
        verify(auth).addRequiredAction(PersonalEmailOffer.PROVIDER_ID);
    }

    /** Posts the password page as the browser does: Keycloak's own form runs, down to validateForm. */
    private void postPassword(String username, String password) {
        posted.clear(); posted.putSingle("username", username); posted.putSingle("password", password);
        attributes.clear(); step.action(context);
    }

    private UserModel person(String id, String rightPassword) {
        UserModel person = mock(UserModel.class);
        when(person.getId()).thenReturn(id); when(person.isEnabled()).thenReturn(true);
        acceptsPassword(person, rightPassword);
        return person;
    }

    private static void acceptsPassword(UserModel person, String rightPassword) {
        SubjectCredentialManager credentials = mock(SubjectCredentialManager.class);
        when(person.credentialManager()).thenReturn(credentials);
        when(credentials.getStoredCredentialsByTypeStream("otp")).thenAnswer(c -> Stream.empty());
        when(credentials.isValid(any(CredentialInput[].class))).thenAnswer(c ->
                rightPassword.equals(c.<CredentialInput>getArgument(0).getChallengeResponse()));
    }

    @Test
    void theRightPasswordProvesTheTargetAndOnlyThenNamesThemToKeycloaksOwnSteps() {
        when(users.getUserByUsername(realm, "canonical.user")).thenReturn(target);
        acceptsPassword(target, "right");

        action("password", "username", "personal@example.org");
        assertEquals("password", notes.get(BrokerLinkState.STAGE));
        // Keycloak's other flows (the forgotten-password page) read this note.
        assertNull(notes.get(AbstractIdpAuthenticator.EXISTING_USER_INFO));

        postPassword("personal@example.org", "wrong");
        assertNull(notes.get(AbstractIdpAuthenticator.EXISTING_USER_INFO));
        assertNull(current.get());
        verify(context).failureChallenge(eq(AuthenticationFlowError.INVALID_CREDENTIALS), any());
        verify(context, never()).success();

        postPassword("personal@example.org", "right");
        verify(context).success();
        assertSame(target, current.get());
        assertEquals("target", ExistingUserInfo.deserialize(notes.get(AbstractIdpAuthenticator.EXISTING_USER_INFO))
                .getExistingUserId());
        assertNotNull(BrokerLinkState.proof(session, auth));
    }

    @Test
    void thePasswordPageNeverChecksAnotherPersonWhoseEmailIsTheTargetsUsername() {
        // Keycloak looks a username with '@' up as an e-mail first: it would check the other person.
        UserModel other = person("other", "others-password");
        when(target.getUsername()).thenReturn("shared@example.org");
        when(users.getUserByEmail(realm, "shared@example.org")).thenReturn(other);
        when(users.getUserByUsername(realm, "shared@example.org")).thenReturn(target);
        acceptsPassword(target, "right");
        action("password", "username", "personal@example.org");

        for (String password : new String[]{"others-password", "right"}) {
            postPassword("personal@example.org", password);
        }

        verify(other, never()).credentialManager();
        assertNull(current.get());
        // Answered like an address that names nobody.
        verify(context, times(2)).failureChallenge(eq(AuthenticationFlowError.INVALID_USER), any());
        verify(context, never()).resetFlow(any(Runnable.class));
        verify(context, never()).success();
    }

    @Test
    void aPasswordPostedWhileSomebodyIsSelectedStartsAgainWhateverTheAddressNames() {
        when(users.getUserByUsername(realm, "canonical.user")).thenReturn(target);
        acceptsPassword(target, "right");
        UserModel other = person("other", "right");
        Set<Map<String, String>> answers = new HashSet<>();
        for (String address : new String[]{"personal@example.org", "nobody@example.org"}) {
            for (UserModel selected : new UserModel[]{target, other}) {
                current.set(null);
                action("password", "username", address);
                // Selected without a credential, as Keycloak's passkey step selects a username.
                current.set(selected);

                postPassword(address, "right");

                assertNull(current.get());
                assertEquals("identifier", notes.get(BrokerLinkState.STAGE));
                assertEquals("try_again", notes.get(BrokerLinkState.ERROR));
                assertEquals(address, notes.remove(BrokerLinkState.IDENTIFIER));
                answers.add(Map.copyOf(notes));
            }
        }
        assertEquals(1, answers.size(), "the answer does not depend on the address");
        verify(context, times(4)).resetFlow(any(Runnable.class));
        verify(context, never()).failureChallenge(any(), any());
        verify(context, never()).success();
    }

    @Test
    void anExplicitChangeOrEscapeClearsPreviouslyRecordedCredentialCategories() {
        notes.put(AuthenticationProcessor.AUTHN_CREDENTIALS, "password,otp");
        action("existing", null, null);
        assertNull(notes.get(AuthenticationProcessor.AUTHN_CREDENTIALS));
        notes.put(AuthenticationProcessor.AUTHN_CREDENTIALS, "webauthn-passwordless");
        action("new-account", null, null);
        assertNull(notes.get(AuthenticationProcessor.AUTHN_CREDENTIALS));
    }
}
