package com.skylab.clubemail;

import org.junit.jupiter.api.Test;
import org.keycloak.models.ClientModel;
import org.keycloak.models.RoleModel;
import org.keycloak.models.UserModel;
import org.keycloak.representations.AccessToken;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

class ClubEmailGuardTest {

    private static final String CLIENT_UUID = "0b5a5d0e-1111-4111-8111-111111111111";

    @Test
    void admitsTheConfiguredClientsServiceAccountWithItsApplicationPermission() {
        Fixture fixture = Fixture.valid();
        assertNull(ClubEmailGuard.rejectionReason(fixture.token, fixture.user, fixture.client));
        assertEquals("club-email:write", ClubEmailGuard.ROLE);
    }

    @Test
    void refusesAMissingTokenOrUserAndARealmWithoutTheClient() {
        Fixture fixture = Fixture.valid();
        assertEquals("no verified token", ClubEmailGuard.rejectionReason(null, fixture.user, fixture.client));
        assertEquals("no verified token", ClubEmailGuard.rejectionReason(fixture.token, null, fixture.client));
        assertEquals("the configured client does not exist in the realm",
                ClubEmailGuard.rejectionReason(fixture.token, fixture.user, null));
    }

    @Test
    void refusesATokenIssuedToAnotherClient() {
        Fixture fixture = Fixture.valid();
        fixture.token.issuedFor("forms");
        fixture.token.setOtherClaims("client_id", "forms");
        assertEquals("azp is not the configured client",
                ClubEmailGuard.rejectionReason(fixture.token, fixture.user, fixture.client));
    }

    @Test
    void refusesATokenThatIsNotAClientCredentialsToken() {
        Fixture missing = Fixture.valid();
        missing.token.getOtherClaims().remove("client_id");
        assertEquals("not a client-credentials token (client_id is not azp)",
                ClubEmailGuard.rejectionReason(missing.token, missing.user, missing.client));

        Fixture other = Fixture.valid();
        other.token.setOtherClaims("client_id", "core");
        assertEquals("not a client-credentials token (client_id is not azp)",
                ClubEmailGuard.rejectionReason(other.token, other.user, other.client));
    }

    // ADR 0101: a person's token is refused even when it carries the role and the person holds it.
    @Test
    void refusesAPersonsTokenWhateverItCarries() {
        Fixture fixture = Fixture.valid();
        when(fixture.user.getServiceAccountClientLink()).thenReturn(null);
        assertEquals("a person's token", ClubEmailGuard.rejectionReason(fixture.token, fixture.user, fixture.client));
    }

    @Test
    void refusesTheServiceAccountOfAnotherClient() {
        Fixture fixture = Fixture.valid();
        when(fixture.user.getServiceAccountClientLink()).thenReturn("another-client-uuid");
        assertEquals("the service account of another client",
                ClubEmailGuard.rejectionReason(fixture.token, fixture.user, fixture.client));
    }

    @Test
    void refusesWithoutTheApplicationPermission() {
        Fixture noRole = Fixture.valid();
        when(noRole.client.getRole("club-email:write")).thenReturn(null);
        assertEquals("the role club-email:write does not exist",
                ClubEmailGuard.rejectionReason(noRole.token, noRole.user, noRole.client));

        Fixture notInToken = Fixture.valid();
        notInToken.token.getResourceAccess().clear();
        assertEquals("the token lacks club-email:write",
                ClubEmailGuard.rejectionReason(notInToken.token, notInToken.user, notInToken.client));

        Fixture otherRole = Fixture.valid();
        otherRole.token.getResourceAccess().clear();
        otherRole.token.addAccess("skymail-service").addRole("something:else");
        otherRole.token.addAccess("core").addRole("club-email:write");
        assertEquals("the token lacks club-email:write",
                ClubEmailGuard.rejectionReason(otherRole.token, otherRole.user, otherRole.client),
                "the role is the configured client's own, not another client's of the same name");
    }

    @Test
    void takingTheRoleAwayEndsAccessBeforeTheTokenExpires() {
        Fixture fixture = Fixture.valid();
        when(fixture.user.hasRole(fixture.role)).thenReturn(false);
        assertEquals("the service account no longer holds club-email:write",
                ClubEmailGuard.rejectionReason(fixture.token, fixture.user, fixture.client));
    }

    private static final class Fixture {
        final AccessToken token = new AccessToken();
        final UserModel user = mock(UserModel.class);
        final ClientModel client = mock(ClientModel.class);
        final RoleModel role = mock(RoleModel.class);

        static Fixture valid() {
            Fixture fixture = new Fixture();
            when(fixture.client.getClientId()).thenReturn("skymail-service");
            when(fixture.client.getId()).thenReturn(CLIENT_UUID);
            when(fixture.client.getRole("club-email:write")).thenReturn(fixture.role);
            when(fixture.user.getServiceAccountClientLink()).thenReturn(CLIENT_UUID);
            when(fixture.user.hasRole(fixture.role)).thenReturn(true);
            fixture.token.issuedFor("skymail-service");
            fixture.token.setOtherClaims("client_id", "skymail-service");
            fixture.token.addAccess("skymail-service").addRole("club-email:write");
            fixture.token.addAccess("core").addRole("members:read");
            return fixture;
        }
    }
}
