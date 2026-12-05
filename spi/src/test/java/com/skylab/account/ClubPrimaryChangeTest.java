package com.skylab.account;

import jakarta.persistence.EntityManager;
import jakarta.ws.rs.core.MultivaluedHashMap;
import jakarta.ws.rs.core.Response;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.keycloak.authentication.InitiatedActionSupport;
import org.keycloak.authentication.RequiredActionContext;
import org.keycloak.authentication.RequiredActionFactory;
import org.keycloak.common.ClientConnection;
import org.keycloak.common.util.Time;
import org.keycloak.email.EmailException;
import org.keycloak.email.EmailTemplateProvider;
import org.keycloak.events.EventBuilder;
import org.keycloak.events.EventType;
import org.keycloak.forms.login.LoginFormsProvider;
import org.keycloak.http.HttpRequest;
import org.keycloak.models.FederatedIdentityModel;
import org.keycloak.models.KeycloakContext;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakTransactionManager;
import org.keycloak.models.RealmModel;
import org.keycloak.models.SingleUseObjectProvider;
import org.keycloak.models.UserModel;
import org.keycloak.models.UserProvider;
import org.keycloak.sessions.AuthenticationSessionModel;
import org.keycloak.sessions.RootAuthenticationSessionModel;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.ServiceLoader;
import java.util.concurrent.ConcurrentHashMap;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyBoolean;
import static org.mockito.ArgumentMatchers.anyList;
import static org.mockito.ArgumentMatchers.anyMap;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.RETURNS_SELF;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

/**
 * The club-domain Primary step against mocked Keycloak models, an in-memory
 * single-use store and a mail provider that keeps the codes it was handed. Keycloak running it before
 * every other required action, and the page on a real login, are tests/club-primary-change.sh's.
 */
class ClubPrimaryChangeTest {

    private static final String CLUB = "ada.lovelace@yildizskylab.com";
    private static final String SCHOOL = "ada.lovelace@std.yildiz.edu.tr";
    private static final String PERSONAL = "ada@example.org";

    private final ClubPrimaryChange step = new ClubPrimaryChange();
    private final MemoryStore store = new MemoryStore();
    private final KeycloakSession session = mock(KeycloakSession.class);
    private final RealmModel realm = mock(RealmModel.class);
    private final UserProvider users = mock(UserProvider.class);
    private final EmailTemplateProvider mail = mock(EmailTemplateProvider.class, RETURNS_SELF);
    private final KeycloakTransactionManager transaction = mock(KeycloakTransactionManager.class);
    private final List<String[]> mailed = new ArrayList<>();

    private final RequiredActionContext context = mock(RequiredActionContext.class);
    private final AuthenticationSessionModel authSession = mock(AuthenticationSessionModel.class);
    private final Map<String, String> notes = new HashMap<>();
    private final List<String> sessionActions = new ArrayList<>();
    private final Map<String, String> attributes = new HashMap<>();
    private final UserModel user = mock(UserModel.class);
    private final EventBuilder event = mock(EventBuilder.class, RETURNS_SELF);
    private final LoginFormsProvider form = mock(LoginFormsProvider.class, RETURNS_SELF);
    private final MultivaluedHashMap<String, String> posted = new MultivaluedHashMap<>();
    private Map<String, Object> page = new HashMap<>();
    private String email = CLUB;
    private boolean emailVerified = true;
    private EntityManager database;

    @BeforeEach
    void setUp() throws EmailException {
        KeycloakContext keycloakContext = mock(KeycloakContext.class);
        when(session.getContext()).thenReturn(keycloakContext);
        when(keycloakContext.getRealm()).thenReturn(realm);
        when(realm.getSmtpConfig()).thenReturn(Map.of());
        when(realm.getId()).thenReturn("realm-id");
        database = EmailAddressOwnershipTest.mockDatabase(session, realm);
        when(session.singleUseObjects()).thenReturn(store);
        when(session.users()).thenReturn(users);
        when(session.getTransactionManager()).thenReturn(transaction);
        when(session.getProvider(EmailTemplateProvider.class)).thenReturn(mail);
        doAnswer(call -> {
            Map<String, Object> mailAttributes = call.getArgument(3);
            mailed.add(new String[] {call.getArgument(4), (String) mailAttributes.get("code")});
            return null;
        }).when(mail).send(anyString(), anyList(), anyString(), anyMap(), anyString());

        when(context.getSession()).thenReturn(session);
        when(context.getRealm()).thenReturn(realm);
        when(context.getUser()).thenReturn(user);
        when(context.getAuthenticationSession()).thenReturn(authSession);
        when(context.getEvent()).thenReturn(event);
        when(context.form()).thenAnswer(call -> {
            page = new HashMap<>();
            return form;
        });
        when(form.setAttribute(anyString(), any())).thenAnswer(call -> {
            page.put(call.getArgument(0), call.getArgument(1));
            return form;
        });
        when(form.createForm(ClubPrimaryChange.TEMPLATE)).thenReturn(mock(Response.class));
        HttpRequest request = mock(HttpRequest.class);
        when(context.getHttpRequest()).thenReturn(request);
        when(request.getDecodedFormParameters()).thenReturn(posted);
        ClientConnection connection = mock(ClientConnection.class);
        when(connection.getRemoteAddr()).thenReturn("203.0.113.7");
        when(context.getConnection()).thenReturn(connection);

        RootAuthenticationSessionModel root = mock(RootAuthenticationSessionModel.class);
        when(root.getId()).thenReturn("root-1");
        when(authSession.getParentSession()).thenReturn(root);
        when(authSession.getTabId()).thenReturn("tab");
        when(authSession.getAuthNote(anyString())).thenAnswer(call -> notes.get(call.<String>getArgument(0)));
        doAnswer(call -> notes.put(call.getArgument(0), call.getArgument(1)))
                .when(authSession).setAuthNote(anyString(), anyString());
        doAnswer(call -> notes.remove(call.<String>getArgument(0)))
                .when(authSession).removeAuthNote(anyString());
        doAnswer(call -> sessionActions.add(call.getArgument(0)))
                .when(authSession).addRequiredAction(anyString());

        when(user.getId()).thenReturn("club-user");
        when(user.getEmail()).thenAnswer(call -> email);
        when(user.isEmailVerified()).thenAnswer(call -> emailVerified);
        doAnswer(call -> email = call.getArgument(0)).when(user).setEmail(any());
        doAnswer(call -> emailVerified = call.getArgument(0)).when(user).setEmailVerified(anyBoolean());
        when(user.getFirstAttribute(anyString())).thenAnswer(call -> attributes.get(call.<String>getArgument(0)));
        doAnswer(call -> attributes.put(call.getArgument(0), call.getArgument(1)))
                .when(user).setSingleAttribute(anyString(), anyString());
    }

    @AfterEach
    void resetClock() {
        Time.setOffset(0);
    }

    private void linkYtu() {
        when(users.getFederatedIdentity(realm, user, "OBS")).thenReturn(mock(FederatedIdentityModel.class));
    }

    private void provenPersonal(String address) {
        attributes.put(IdentityResource.PERSONAL_EMAIL_ATTRIBUTE, address);
        attributes.put(IdentityResource.PERSONAL_EMAIL_VERIFIED_AT_ATTRIBUTE, "2026-09-21T14:13:20Z");
    }

    private void post(String action, String name, String value) {
        posted.clear();
        if (action != null) {
            posted.putSingle(ClubPrimaryChange.ACTION_PARAM, action);
        }
        if (name != null) {
            posted.putSingle(name, value);
        }
        step.processAction(context);
    }

    private String lastCodeTo(String address) {
        for (int index = mailed.size() - 1; index >= 0; index--) {
            if (mailed.get(index)[0].equals(address)) {
                return mailed.get(index)[1];
            }
        }
        return null;
    }

    private void assertNoClubAddressOnThePage() {
        for (Object value : page.values()) {
            assertFalse(String.valueOf(value).toLowerCase().contains("yildizskylab.com"), "the page shows " + value);
        }
    }

    // ------------------------------------------------------------------ when

    @Test
    void dueOnlyForAPersonWhosePrimaryIsOnTheClubsDomain() {
        assertTrue(ClubPrimaryChange.due(user));
        email = " Ada.Lovelace@YildizSkyLab.COM ";
        assertTrue(ClubPrimaryChange.due(user), "any case, spaces around");
        email = "ada@lists.yildizskylab.com";
        assertTrue(ClubPrimaryChange.due(user), "a subdomain");
        email = "ada@" + "ｙ" + "ildizskylab.com";
        assertTrue(ClubPrimaryChange.due(user), "a Unicode look-alike a mail server delivers to the club");

        email = PERSONAL;
        assertFalse(ClubPrimaryChange.due(user));
        email = "ada@notyildizskylab.com";
        assertFalse(ClubPrimaryChange.due(user), "another domain that ends the same");
        email = null;
        assertFalse(ClubPrimaryChange.due(user), "no Primary e-mail");
        email = CLUB;
        when(user.getServiceAccountClientLink()).thenReturn("client-id");
        assertFalse(ClubPrimaryChange.due(user), "a service account");
        assertFalse(ClubPrimaryChange.due(null));
    }

    @Test
    void theTriggerPutsItOnTheSignInSessionAndNeverOnThePerson() {
        step.evaluateTriggers(context);
        assertEquals(List.of(ClubPrimaryChange.PROVIDER_ID), sessionActions);

        sessionActions.clear();
        email = PERSONAL;
        step.evaluateTriggers(context);
        assertTrue(sessionActions.isEmpty(), "not for a Primary e-mail off the club's domain");
        verify(user, never()).addRequiredAction(anyString());
        verify(user, never()).setSingleAttribute(anyString(), anyString());
    }

    @Test
    void aPersonWhosePrimaryMovedMeanwhileGoesOnWithoutAPage() {
        email = PERSONAL;
        step.requiredActionChallenge(context);
        verify(context).success();
        verify(context, never()).challenge(any());
    }

    @Test
    void itIsARequiredActionOfItsOwnThatNoApplicationCanRequest() {
        assertEquals("sky-club-primary", step.getId());
        assertSame(step, step.create(session));
        assertEquals(InitiatedActionSupport.NOT_SUPPORTED, step.initiatedActionSupport());
        assertFalse(step.getDisplayText().isBlank());
        List<String> registered = ServiceLoader.load(RequiredActionFactory.class).stream()
                .map(provider -> provider.type().getName()).toList();
        assertTrue(registered.contains(ClubPrimaryChange.class.getName()), registered.toString());
    }

    // ------------------------------------------------------------------ the page

    @Test
    void thePageOffersTheSchoolAndProvenPersonalEmailAndNeverTheClubAddress() {
        linkYtu();
        attributes.put(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE, "Ada.Lovelace@STD.Yildiz.edu.tr");
        provenPersonal(PERSONAL);
        attributes.put(ClubEmail.ATTRIBUTE, CLUB);

        step.requiredActionChallenge(context);
        step.requiredActionChallenge(context);

        verify(context, times(2)).challenge(any());
        assertEquals("choose", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE));
        assertEquals(SCHOOL, page.get(ClubPrimaryChange.SCHOOL_ATTRIBUTE));
        assertEquals(PERSONAL, page.get(ClubPrimaryChange.PERSONAL_ATTRIBUTE));
        assertEquals("10", page.get(ClubPrimaryChange.CODE_MINUTES_ATTRIBUTE));
        assertNull(page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));
        assertNoClubAddressOnThePage();
        verify(event, times(1)).detail(ClubPrimaryChange.EVENT_DETAIL, "shown");
    }

    @Test
    void onlyAddressesAccountCenterWouldApplyAreOffered() {
        // A School e-mail without the YTÜ link, an unproven Personal e-mail: neither.
        attributes.put(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE, SCHOOL);
        attributes.put(IdentityResource.PERSONAL_EMAIL_ATTRIBUTE, PERSONAL);
        step.requiredActionChallenge(context);
        assertNull(page.get(ClubPrimaryChange.SCHOOL_ATTRIBUTE));
        assertNull(page.get(ClubPrimaryChange.PERSONAL_ATTRIBUTE));

        // Addresses on the club's domain (from before the rule): neither.
        linkYtu();
        attributes.put(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE, "ada@ytu.yildizskylab.com");
        provenPersonal("ada.eski@yildizskylab.com");
        step.requiredActionChallenge(context);
        assertNull(page.get(ClubPrimaryChange.SCHOOL_ATTRIBUTE));
        assertNull(page.get(ClubPrimaryChange.PERSONAL_ATTRIBUTE));
        assertNoClubAddressOnThePage();
    }

    @Test
    void thereIsNoSkip() {
        linkYtu();
        attributes.put(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE, SCHOOL);
        step.requiredActionChallenge(context);

        post("skip", null, null);
        post(null, null, null);
        post("anything", null, null);
        post("cancel", null, null);
        posted.clear();
        posted.putSingle("cancel-aia", "true");
        step.processAction(context);

        verify(context, never()).success();
        verify(context, times(6)).challenge(any());
        assertEquals(CLUB, email);
        assertEquals("choose", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE));
    }

    // ------------------------------------------------------------------ choosing

    @Test
    void choosingTheSchoolEmailMakesItTheVerifiedPrimaryAndTheLoginGoesOn() {
        linkYtu();
        attributes.put(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE, "Ada.Lovelace@STD.Yildiz.edu.tr");

        post(ClubPrimaryChange.SCHOOL, null, null);

        assertEquals(SCHOOL, email);
        assertTrue(emailVerified);
        verify(event).event(EventType.UPDATE_EMAIL);
        verify(event).success();
        verify(event, times(2)).detail(ClubPrimaryChange.EVENT_DETAIL, ClubPrimaryChange.SCHOOL);
        verify(database).flush();
        verify(context).success();
        assertFalse(ClubPrimaryChange.due(user), "never again");
    }

    @Test
    void choosingTheProvenPersonalEmailMakesItThePrimary() {
        provenPersonal(PERSONAL);
        emailVerified = false;

        post(ClubPrimaryChange.PERSONAL, null, null);

        assertEquals(PERSONAL, email);
        assertTrue(emailVerified);
        verify(context).success();
    }

    @Test
    void aChoiceThePersonDoesNotHaveIsRefusedAndNothingChanges() {
        attributes.put(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE, SCHOOL);

        post(ClubPrimaryChange.SCHOOL, null, null);
        assertEquals("choice_unavailable", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE), "no YTÜ link");
        post(ClubPrimaryChange.PERSONAL, null, null);
        assertEquals("choice_unavailable", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE), "no Personal e-mail");

        assertEquals(CLUB, email);
        verify(user, never()).setEmail(any());
        verify(context, never()).success();
    }

    @Test
    void aChosenAddressAnotherAccountTookIsNotWritten() {
        provenPersonal(PERSONAL);
        when(database.createQuery(EmailAddressOwnership.OWNERS_QUERY, String.class).getResultList())
                .thenReturn(List.of("someone-else"));

        post(ClubPrimaryChange.PERSONAL, null, null);

        assertEquals("email_taken", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));
        assertEquals("choose", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE));
        assertEquals(CLUB, email);
        verify(context, never()).success();
    }

    // ------------------------------------------------------------------ a new Personal e-mail

    @Test
    void aNewPersonalEmailProvenWithTheCodeBecomesThePrimary() {
        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, " Yeni.Adres@Example.ORG ");
        assertEquals("code", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE));
        assertEquals("yeni.adres@example.org", page.get(ClubPrimaryChange.ADDRESS_ATTRIBUTE));
        String code = lastCodeTo("yeni.adres@example.org");
        assertTrue(code != null && code.matches("^[0-9]{6}$"));
        assertEquals(CLUB, email, "nothing is written before the code");

        // Shown again (a reload): still the code stage.
        step.requiredActionChallenge(context);
        assertEquals("code", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE));

        post(ClubPrimaryChange.VERIFY, ClubPrimaryChange.CODE_PARAM, code.substring(0, 3) + " " + code.substring(3));

        assertEquals("yeni.adres@example.org", attributes.get(IdentityResource.PERSONAL_EMAIL_ATTRIBUTE));
        assertTrue(IdentityResource.isPersonalEmailVerified(user));
        assertEquals("yeni.adres@example.org", email);
        assertTrue(emailVerified);
        verify(event).event(EventType.UPDATE_EMAIL);
        verify(event, times(2)).detail(ClubPrimaryChange.EVENT_DETAIL, ClubPrimaryChange.ADDED);
        verify(context).success();
        assertNull(notes.get(ClubPrimaryChange.HANDLE_NOTE));
    }

    @Test
    void aClubAddressIsRefusedWithoutSpendingABudgetAndIsNotShownBack() {
        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, "ada.baska@yildizskylab.com");
        assertEquals("email_club_domain", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));
        assertNoClubAddressOnThePage();

        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, "ADA.Lovelace@yildizskylab.com");
        assertEquals("own_address", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE), "the club Primary itself");
        assertNoClubAddressOnThePage();

        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, "ada@ce.yildiz.edu.tr");
        assertEquals("email_school_domain", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));
        assertEquals("ada@ce.yildiz.edu.tr", page.get(ClubPrimaryChange.ADDRESS_ATTRIBUTE), "an address off the club's domain is kept");

        assertTrue(mailed.isEmpty());
        assertEquals(0, store.claimedSlots());
    }

    @Test
    void aPersonalEmailOnTheAccountThatWasNeverProvedGetsItsCodeAndBecomesThePrimary() {
        attributes.put(IdentityResource.PERSONAL_EMAIL_ATTRIBUTE, PERSONAL);

        step.requiredActionChallenge(context);
        assertNull(page.get(ClubPrimaryChange.PERSONAL_ATTRIBUTE), "an unproved Personal e-mail is not a choice");

        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, "ADA@Example.org");
        assertEquals("code", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE), "not refused as the person's own");
        assertNull(page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));
        String code = lastCodeTo(PERSONAL);
        assertTrue(code != null && code.matches("^[0-9]{6}$"));

        post(ClubPrimaryChange.VERIFY, ClubPrimaryChange.CODE_PARAM, code);

        assertTrue(IdentityResource.isPersonalEmailVerified(user));
        assertEquals(PERSONAL, attributes.get(IdentityResource.PERSONAL_EMAIL_ATTRIBUTE));
        assertEquals(PERSONAL, email);
        assertTrue(emailVerified);
        verify(context).success();
    }

    @Test
    void aProvedPersonalEmailTypedAgainIsTheirOwnAndCostsNothing() {
        provenPersonal(PERSONAL);

        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, " Ada@Example.ORG ");

        assertEquals("own_address", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));
        assertEquals("choose", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE));
        assertEquals(PERSONAL, page.get(ClubPrimaryChange.PERSONAL_ATTRIBUTE), "its button is right there");
        assertTrue(mailed.isEmpty());
        assertEquals(0, store.claimedSlots());
    }

    @Test
    void theirOwnSchoolEmailTypedGetsTheAnswerOfEverySchoolAddress() {
        linkYtu();
        attributes.put(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE, SCHOOL);

        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, "Ada.Lovelace@STD.Yildiz.EDU.TR");
        assertEquals("email_school_domain", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));
        assertEquals(SCHOOL, page.get(ClubPrimaryChange.SCHOOL_ATTRIBUTE), "the School e-mail stays a choice");

        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, "baska.ogrenci@std.yildiz.edu.tr");
        assertEquals("email_school_domain", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));

        assertTrue(mailed.isEmpty());
        assertEquals(0, store.claimedSlots());
        assertEquals(CLUB, email);
    }

    @Test
    void aWrongCodeCostsATryAndChangeGoesBackToTheChoices() {
        linkYtu();
        attributes.put(IdentityResource.SCHOOL_EMAIL_ATTRIBUTE, SCHOOL);
        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, PERSONAL);
        String code = lastCodeTo(PERSONAL);
        String wrong = String.format("%06d", (Integer.parseInt(code) + 1) % 1_000_000);

        post(ClubPrimaryChange.VERIFY, ClubPrimaryChange.CODE_PARAM, wrong);
        assertEquals("wrong_code", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));
        assertEquals("4", page.get(ClubPrimaryChange.ATTEMPTS_LEFT_ATTRIBUTE));
        assertEquals("code", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE));
        assertNull(page.get(ClubPrimaryChange.SCHOOL_ATTRIBUTE), "the code stage offers no choice");

        post(ClubPrimaryChange.CHANGE, null, null);
        assertEquals("choose", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE));
        assertEquals(SCHOOL, page.get(ClubPrimaryChange.SCHOOL_ATTRIBUTE));
        assertNull(notes.get(ClubPrimaryChange.HANDLE_NOTE));

        post(ClubPrimaryChange.VERIFY, ClubPrimaryChange.CODE_PARAM, code);
        assertEquals("code_expired", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE), "the discarded code is dead");
        assertEquals(CLUB, email);
        verify(context, never()).success();
    }

    @Test
    void theStepSpendsTheOffersBudgets() {
        for (int index = 0; index < RateLimiter.OFFER_SESSION.maxAttempts(); index++) {
            post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, "kisi" + index + "@example.org");
            assertEquals("code", page.get(ClubPrimaryChange.STAGE_ATTRIBUTE));
        }
        post(ClubPrimaryChange.SEND, ClubPrimaryChange.ADDRESS_PARAM, "kisi-son@example.org");
        assertEquals("rate_limited", page.get(ClubPrimaryChange.ERROR_ATTRIBUTE));
        assertEquals(RateLimiter.OFFER_SESSION.maxAttempts(), mailed.size());
    }

    /** Keycloak's single-use store: atomic remove and putIfAbsent, lifespans ignored (Time drives expiry). */
    private static final class MemoryStore implements SingleUseObjectProvider {
        private final ConcurrentHashMap<String, Map<String, String>> entries = new ConcurrentHashMap<>();

        long claimedSlots() {
            return entries.keySet().stream().filter(key -> key.startsWith("sky-account:rate:")).count();
        }

        @Override
        public void put(String key, long lifespanSeconds, Map<String, String> notes) {
            entries.put(key, Map.copyOf(notes));
        }

        @Override
        public Map<String, String> get(String key) {
            return entries.get(key);
        }

        @Override
        public Map<String, String> remove(String key) {
            return entries.remove(key);
        }

        @Override
        public boolean replace(String key, Map<String, String> notes) {
            throw new UnsupportedOperationException();
        }

        @Override
        public boolean putIfAbsent(String key, long lifespanInSeconds) {
            return entries.putIfAbsent(key, Map.of()) == null;
        }

        @Override
        public boolean contains(String key) {
            return entries.containsKey(key);
        }

        @Override
        public void close() {
            // no-op
        }
    }
}
