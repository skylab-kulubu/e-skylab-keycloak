package com.skylab.clubemail;

import com.skylab.account.ClubEmail;
import org.keycloak.Config;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.KeycloakSessionFactory;
import org.keycloak.services.resource.RealmResourceProvider;
import org.keycloak.services.resource.RealmResourceProviderFactory;

import java.util.Map;
import java.util.regex.Pattern;

/**
 * Mounts {@code /realms/{realm}/sky-club-email}: SkyMail's writer of the Club e-mail (e-skylab
 * ADR-0100's addendum of 2026-12-03), apart from {@code sky-account}, which serves Account Center
 * only, with its own guard ({@link ClubEmailGuard}).
 *
 * <p>One setting names the client whose service account may call it ({@code client-id}, default
 * {@value #DEFAULT_CLIENT_ID}): the provider config
 * ({@code --spi-realm-restapi-extension--sky-club-email--client-id}, env
 * {@code KC_SPI_REALM_RESTAPI_EXTENSION__SKY_CLUB_EMAIL__CLIENT_ID}), then the plain environment
 * variable {@value #CLIENT_ID_ENV}, then the default. The club's domain is sky-account's
 * {@code SKY_CLUB_EMAIL_DOMAIN} ({@link ClubEmail#domain}); a malformed one stops the server here too.
 */
public final class SkyClubEmailResourceProviderFactory implements RealmResourceProviderFactory {

    public static final String PROVIDER_ID = "sky-club-email";
    static final String CLIENT_ID_CONFIG = "client-id";
    static final String CLIENT_ID_ENV = "SKY_CLUB_EMAIL_CLIENT_ID";
    static final String DEFAULT_CLIENT_ID = "skymail-service";

    private static final Pattern CLIENT_ID = Pattern.compile("^[^\\p{Cntrl}\\s]{1,255}$");

    private volatile String clientId = DEFAULT_CLIENT_ID;

    @Override
    public String getId() {
        return PROVIDER_ID;
    }

    @Override
    public RealmResourceProvider create(KeycloakSession session) {
        return new SkyClubEmailResourceProvider(session, clientId);
    }

    @Override
    public void init(Config.Scope config) {
        clientId = resolveClientId(config == null ? null : config.get(CLIENT_ID_CONFIG), System.getenv());
        ClubEmail.domain();
    }

    static String resolveClientId(String configured, Map<String, String> environment) {
        String candidate = configured;
        if (candidate == null || candidate.isBlank()) {
            candidate = environment.get(CLIENT_ID_ENV);
        }
        if (candidate == null || candidate.isBlank()) {
            return DEFAULT_CLIENT_ID;
        }
        String trimmed = candidate.trim();
        if (!CLIENT_ID.matcher(trimmed).matches()) {
            throw new IllegalStateException("sky-club-email client-id must be 1-255 characters without spaces or control characters");
        }
        return trimmed;
    }

    @Override
    public void postInit(KeycloakSessionFactory factory) {
        // no-op
    }

    @Override
    public void close() {
        // no-op
    }
}
