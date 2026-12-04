package com.skylab.account;

import org.junit.jupiter.api.Test;
import org.keycloak.models.KeycloakSession;
import org.keycloak.representations.userprofile.config.UPConfig;
import org.keycloak.userprofile.UserProfileProvider;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

class UserProfileGuardTest {

    private final KeycloakSession session = mock(KeycloakSession.class);
    private final UserProfileProvider profiles = mock(UserProfileProvider.class);

    UserProfileGuardTest() {
        when(session.getProvider(UserProfileProvider.class)).thenReturn(profiles);
    }

    @Test
    void allowsMutationsWhilePeopleCannotEditUnmanagedAttributes() {
        for (UPConfig.UnmanagedAttributePolicy policy : new UPConfig.UnmanagedAttributePolicy[] {
                null, UPConfig.UnmanagedAttributePolicy.ADMIN_VIEW, UPConfig.UnmanagedAttributePolicy.ADMIN_EDIT}) {
            UPConfig config = new UPConfig();
            config.setUnmanagedAttributePolicy(policy);
            when(profiles.getConfiguration()).thenReturn(config);

            UserProfileGuard.requireManagedAttributes(session);
        }
    }

    @Test
    void refusesMutationsWith503WhenPeopleCanEditUnmanagedAttributes() {
        UPConfig config = new UPConfig();
        config.setUnmanagedAttributePolicy(UPConfig.UnmanagedAttributePolicy.ENABLED);
        when(profiles.getConfiguration()).thenReturn(config);

        ProblemException exception = assertThrows(ProblemException.class,
                () -> UserProfileGuard.requireManagedAttributes(session));

        assertEquals(503, exception.problem().status());
        assertEquals("unmanaged_attributes_enabled", exception.problem().code());
    }

    // Ortak-kutu 29: only the sky-club-email endpoint writes clubEmail; a profile that lets the person
    // edit it pauses mutations until reconcile closes it, an administrator-only or closed one does not.
    @Test
    void refusesMutationsWith503WhenThePersonCanEditTheClubEmail() {
        for (java.util.Set<String> edit : java.util.List.<java.util.Set<String>>of(java.util.Set.of(), java.util.Set.of("admin"))) {
            when(profiles.getConfiguration()).thenReturn(withClubEmail(edit));
            UserProfileGuard.requireManagedAttributes(session);
        }
        for (java.util.Set<String> edit : java.util.List.<java.util.Set<String>>of(java.util.Set.of("user"), java.util.Set.of("admin", "user"))) {
            when(profiles.getConfiguration()).thenReturn(withClubEmail(edit));
            ProblemException exception = assertThrows(ProblemException.class,
                    () -> UserProfileGuard.requireManagedAttributes(session));
            assertEquals(503, exception.problem().status());
            assertEquals("protected_attribute_editable", exception.problem().code());
        }
        UPConfig without = new UPConfig();
        without.setUnmanagedAttributePolicy(UPConfig.UnmanagedAttributePolicy.ADMIN_VIEW);
        when(profiles.getConfiguration()).thenReturn(without);
        UserProfileGuard.requireManagedAttributes(session);
    }

    private static UPConfig withClubEmail(java.util.Set<String> edit) {
        UPConfig config = new UPConfig();
        config.setUnmanagedAttributePolicy(UPConfig.UnmanagedAttributePolicy.ADMIN_VIEW);
        org.keycloak.representations.userprofile.config.UPAttribute club =
                new org.keycloak.representations.userprofile.config.UPAttribute("clubEmail");
        club.setPermissions(new org.keycloak.representations.userprofile.config.UPAttributePermissions(
                java.util.Set.of("admin", "user"), edit));
        config.addOrReplaceAttribute(club);
        return config;
    }

    @Test
    void failsClosedWhenTheConfigurationCannotBeRead() {
        when(profiles.getConfiguration()).thenReturn(null);
        assertEquals("unmanaged_attributes_enabled", assertThrows(ProblemException.class,
                () -> UserProfileGuard.requireManagedAttributes(session)).problem().code());

        when(session.getProvider(UserProfileProvider.class)).thenReturn(null);
        assertEquals(503, assertThrows(ProblemException.class,
                () -> UserProfileGuard.requireManagedAttributes(session)).problem().status());
    }
}
