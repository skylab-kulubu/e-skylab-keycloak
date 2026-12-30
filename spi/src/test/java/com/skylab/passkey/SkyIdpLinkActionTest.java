package com.skylab.passkey;

import com.skylab.account.YtuLinkGuard;
import jakarta.ws.rs.core.Response;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.keycloak.authentication.RequiredActionContext;
import org.keycloak.authentication.RequiredActionFactory;
import org.keycloak.broker.provider.IdpLinkAction;
import org.keycloak.events.EventBuilder;
import org.keycloak.forms.login.LoginFormsProvider;
import org.keycloak.models.AccountRoles;
import org.keycloak.models.ClientModel;
import org.keycloak.models.Constants;
import org.keycloak.models.IdentityProviderModel;
import org.keycloak.models.IdentityProviderStorageProvider;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.RealmModel;
import org.keycloak.models.RoleModel;
import org.keycloak.models.UserModel;
import org.keycloak.models.utils.FormMessage;
import org.keycloak.sessions.AuthenticationSessionModel;
import org.keycloak.util.JsonSerialization;

import java.util.HashMap;
import java.util.Map;
import java.util.ServiceLoader;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.RETURNS_SELF;
import static org.mockito.Mockito.clearInvocations;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

class SkyIdpLinkActionTest {

    private final RequiredActionContext context = mock(RequiredActionContext.class);
    private final AuthenticationSessionModel auth = mock(AuthenticationSessionModel.class);
    private final KeycloakSession session = mock(KeycloakSession.class);
    private final UserModel user = mock(UserModel.class);
    private final LoginFormsProvider form = mock(LoginFormsProvider.class);
    private final Map<String, String> authNotes = new HashMap<>();
    private final Map<String, String> clientNotes = new HashMap<>();
    private final Map<String, Object> attributes = new HashMap<>();
    private final SkyIdpLinkAction action = new SkyIdpLinkAction();

    @BeforeEach
    void setUp() {
        RealmModel realm = mock(RealmModel.class);
        when(context.getAuthenticationSession()).thenReturn(auth);
        when(context.getSession()).thenReturn(session);
        when(context.getRealm()).thenReturn(realm);
        when(context.getUser()).thenReturn(user);
        when(context.getEvent()).thenReturn(mock(EventBuilder.class, call -> RETURNS_SELF.answer(call)));
        when(context.form()).thenReturn(form);
        when(form.setAttribute(anyString(), any())).thenAnswer(call -> {
            attributes.put(call.getArgument(0), call.getArgument(1));
            return form;
        });
        when(form.createForm("link-idp-action.ftl")).thenReturn(mock(Response.class));
        when(auth.getAuthNote(anyString())).thenAnswer(call -> authNotes.get(call.<String>getArgument(0)));
        doAnswer(call -> authNotes.put(call.getArgument(0), call.getArgument(1)))
                .when(auth).setAuthNote(anyString(), anyString());
        doAnswer(call -> authNotes.remove(call.<String>getArgument(0))).when(auth).removeAuthNote(anyString());
        when(auth.getClientNote(anyString())).thenAnswer(call -> clientNotes.get(call.<String>getArgument(0)));
        doAnswer(call -> clientNotes.put(call.getArgument(0), call.getArgument(1)))
                .when(auth).setClientNote(anyString(), anyString());
        doAnswer(call -> clientNotes.remove(call.<String>getArgument(0))).when(auth).removeClientNote(anyString());
        clientNotes.put(Constants.KC_ACTION, IdpLinkAction.PROVIDER_ID);
        clientNotes.put(Constants.KC_ACTION_EXECUTING, IdpLinkAction.PROVIDER_ID);
        clientNotes.put(Constants.KC_ACTION_PARAMETER, "OBS");

        ClientModel client = mock(ClientModel.class);
        ClientModel account = mock(ClientModel.class);
        RoleModel manage = mock(RoleModel.class);
        IdentityProviderModel obs = new IdentityProviderModel();
        obs.setAlias("OBS");
        obs.setDisplayName("YTÜ Microsoft");
        IdentityProviderStorageProvider providers = mock(IdentityProviderStorageProvider.class);
        when(auth.getClient()).thenReturn(client);
        when(session.identityProviders()).thenReturn(providers);
        when(providers.getByAlias("OBS")).thenReturn(obs);
        when(realm.getClientByClientId(Constants.ACCOUNT_MANAGEMENT_CLIENT_ID)).thenReturn(account);
        when(account.getRole(AccountRoles.MANAGE_ACCOUNT)).thenReturn(manage);
        when(user.hasRole(manage)).thenReturn(true);
        when(client.hasScope(manage)).thenReturn(true);
    }

    private void comesBackFromMicrosoft(String status, String message) throws Exception {
        authNotes.put(IdpLinkAction.KC_ACTION_LINKING_IDENTITY_PROVIDER, "true");
        authNotes.put(IdpLinkAction.IDP_LINK_STATUS, status);
        if (message != null) {
            authNotes.put(IdpLinkAction.IDP_LINK_ERROR, JsonSerialization.writeValueAsString(new FormMessage(message)));
        }
    }

    @Test
    void theConfirmationPageNamesTheAccountThatWillBeLinked() {
        when(user.getFirstName()).thenReturn("Ayşe");
        when(user.getLastName()).thenReturn("Yılmaz");
        when(user.getEmail()).thenReturn("ayse@example.org");

        action.requiredActionChallenge(context);

        assertEquals("Ayşe Yılmaz", attributes.get("skyLinkAccountName"));
        assertEquals("ayse@example.org", attributes.get("skyLinkAccountAddress"));
        assertTrue(attributes.containsKey("idpDisplayName"), "Keycloak's own page follows");
        verify(context).challenge(any());
    }

    @Test
    void anAccountWithoutANameOrAnEmailIsShownByItsUsername() {
        when(user.getUsername()).thenReturn("ayse.yilmaz");

        action.requiredActionChallenge(context);

        assertFalse(attributes.containsKey("skyLinkAccountName"));
        assertEquals("ayse.yilmaz", attributes.get("skyLinkAccountAddress"));
    }

    @Test
    void theSchoolAddressRefusalGoesBackToTheApplicationWithItsOwnStatus() throws Exception {
        comesBackFromMicrosoft("ERROR", YtuLinkGuard.SCHOOL_EMAIL_IN_USE);

        action.processAction(context);

        verify(context).cancel();
        verify(context, never()).challenge(any());
        assertEquals("school_email_in_use", clientNotes.get(Constants.KC_ACTION_STATUS));
        assertNull(clientNotes.get(Constants.KC_ACTION), "or Keycloak writes \"cancelled\" over the status");
        assertNull(clientNotes.get(Constants.KC_ACTION_EXECUTING));
        assertTrue(authNotes.isEmpty());
    }

    @Test
    void aLinkThatCouldNotBeCheckedInTimeIsAnOrdinaryFailedLinkToTheApplication() throws Exception {
        comesBackFromMicrosoft("ERROR", YtuLinkGuard.BUSY);

        action.processAction(context);

        verify(context).cancel();
        verify(context, never()).challenge(any());
        assertEquals("error", clientNotes.get(Constants.KC_ACTION_STATUS));
        assertNull(clientNotes.get(Constants.KC_ACTION));
        assertTrue(authNotes.isEmpty());
    }

    @Test
    void theSignUpsOwnYtuStepGoesOnToTheLastPageWhichSaysWhy() throws Exception {
        for (String refusal : new String[]{YtuLinkGuard.SCHOOL_EMAIL_IN_USE, YtuLinkGuard.BUSY}) {
            clearInvocations(context);
            clientNotes.put(Constants.KC_ACTION, IdpLinkAction.PROVIDER_ID);
            clientNotes.put(Constants.KC_ACTION_EXECUTING, IdpLinkAction.PROVIDER_ID);
            comesBackFromMicrosoft("ERROR", refusal);
            authNotes.put(AfterSignUpState.NOTE, "state");

            action.processAction(context);

            verify(context).cancel();
            verify(context, never()).challenge(any());
            // SignUpCredentialsRequiredAction continues at a finished action with this parameter.
            assertEquals(Map.of(Constants.KC_ACTION_STATUS, "error", Constants.KC_ACTION_PARAMETER, "OBS"), clientNotes);
            assertEquals(Map.of(AfterSignUpState.NOTE, "state", "sky-after-sign-up.not-linked",
                    refusal.equals(YtuLinkGuard.BUSY) ? "afterSignUpSchoolDeferred" : refusal), authNotes);
        }
    }

    @Test
    void everyOtherResultIsKeycloaksOwn() throws Exception {
        comesBackFromMicrosoft("SUCCESS", null);
        action.processAction(context);
        verify(context).success();

        comesBackFromMicrosoft("ERROR", "identityProviderAlreadyLinkedMessage");
        LoginFormsProvider errors = mock(LoginFormsProvider.class, RETURNS_SELF);
        when(session.getProvider(LoginFormsProvider.class)).thenReturn(errors);
        action.processAction(context);
        verify(context, never()).cancel();
        assertNull(clientNotes.get(Constants.KC_ACTION_STATUS));
    }

    @Test
    void itReplacesKeycloaksActionUnderTheSameId() {
        assertEquals("idp_link", action.getId());
        assertTrue(ServiceLoader.load(RequiredActionFactory.class).stream()
                .anyMatch(provider -> provider.type() == SkyIdpLinkAction.class));
    }
}
