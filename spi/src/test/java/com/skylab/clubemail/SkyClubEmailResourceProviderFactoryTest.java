package com.skylab.clubemail;

import org.junit.jupiter.api.Test;

import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

class SkyClubEmailResourceProviderFactoryTest {

    @Test
    void theProviderIsMountedAsSkyClubEmail() {
        assertEquals("sky-club-email", new SkyClubEmailResourceProviderFactory().getId());
    }

    @Test
    void theCallerClientDefaultsToSkymailServiceAndIsConfigurable() {
        assertEquals("skymail-service", SkyClubEmailResourceProviderFactory.resolveClientId(null, Map.of()));
        assertEquals("skymail-service", SkyClubEmailResourceProviderFactory.resolveClientId(" ", Map.of()));
        assertEquals("sandbox-mail", SkyClubEmailResourceProviderFactory.resolveClientId(
                null, Map.of(SkyClubEmailResourceProviderFactory.CLIENT_ID_ENV, " sandbox-mail ")));
        assertEquals("configured", SkyClubEmailResourceProviderFactory.resolveClientId(
                "configured", Map.of(SkyClubEmailResourceProviderFactory.CLIENT_ID_ENV, "ignored")),
                "the provider config wins over the plain environment variable");
        assertThrows(IllegalStateException.class,
                () -> SkyClubEmailResourceProviderFactory.resolveClientId("skymail service", Map.of()));
        assertThrows(IllegalStateException.class,
                () -> SkyClubEmailResourceProviderFactory.resolveClientId("skymail\nservice", Map.of()));
        assertThrows(IllegalStateException.class,
                () -> SkyClubEmailResourceProviderFactory.resolveClientId("c".repeat(300), Map.of()));
    }
}
