package com.skylab.clubemail;

import org.keycloak.models.KeycloakSession;
import org.keycloak.services.resource.RealmResourceProvider;

final class SkyClubEmailResourceProvider implements RealmResourceProvider {

    private final KeycloakSession session;
    private final String clientId;

    SkyClubEmailResourceProvider(KeycloakSession session, String clientId) {
        this.session = session;
        this.clientId = clientId;
    }

    @Override
    public Object getResource() {
        return new SkyClubEmailResource(session, clientId);
    }

    @Override
    public void close() {
        // no-op
    }
}
