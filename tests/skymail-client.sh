# shellcheck shell=bash
# Sourced by run-integration.sh; uses its kcadm, fail, json_assert, v2_jwt_payload, V2_REALM,
# COMPOSE, ADMIN_CONFIG and TEST_STATE_DIR, lca_client_uuid, lca_login, LCA_USER, LCA_PASSWORD and
# LCA_ACCESS_PAYLOAD from login-client-audiences.sh, AP_USER and AP_PASSWORD from
# admin-panel-client.sh, cr_group_id and CR_ATTRIBUTE from core-roles.sh, and csr_service_token,
# csr_newest_event, csr_events_since and csr_expect_lines from core-service-roles.sh.
#
# SkyMail (e-skylab ADR 0100; sky_lab_genel ortak-kutu ticket 08; runbook §37):
#   - the first reconciliation (the reconciler identity) makes the login client skymail as a
#     confidential BFF client (authorization code with PKCE S256 required, no implicit flow, no
#     password grant, no service account, no front-channel logout, fullScopeAllowed=false, no role
#     scope mapping), with its own default scope skymail-api-audience (one Audience mapper naming
#     skymail) and skymail-core-audience (one naming core: the BFF calls core's
#     GET /v1/users/me/shell with the person's token), the default scopes basic, roles and profile, no scope writing groups, and the
#     addresses of mail.yildizskylab.com alone (the harness realm is not the sandbox: no localhost);
#     its four roles skymail:use, skymail:manage, skymail:read and skymail:addresses with their
#     descriptions, unseeded
#     (a WARNING names the operator step); and skymail-service, client credentials only and without
#     full scope, with skynotify:notifications:send, skynotify:access (the gate of SkyNotify's /v1,
#     ortak-kutu tickets 19 and 35) and core's members:read (ortak-kutu ticket 11) in its role scope and
#     its own club-email:write (ortak-kutu ticket 30, the sky-club-email provider), none granted yet;
#     and skymail-exchange-worker (SkyMail's Exchange worker, e-skylab ADR 0104), client credentials
#     only and without full scope, with skymail's skymail:exchange (created by the run, a service
#     accounts' role, not a Privileged one) in its role scope and nothing else, not granted yet; no
#     secret appears in the output;
#   - the core-roles operator step seeds skymail:use and skymail:manage to /UYELER/YK, skymail:read
#     to /UYELER/DK alone and skymail:addresses (the club addresses, no mail) to /ADMIN and /UYELER/YK;
#     /ADMIN holds skymail:addresses alone, no mail role; a real login of the YK member through skymail
#     then carries aud skymail, resource_access with skymail's three YK roles alone, no realm_access and
#     no groups, and
#     Keycloak's userinfo (skymail-backend's check) answers with the same sub; a person outside the
#     Privileged groups gets aud skymail and no skymail role (skymail-backend answers 403);
#   - after the service-roles operator step, skymail-service's client-credentials token carries azp
#     skymail-service, aud skynotify and core, skynotify:access, skynotify:notifications:send,
#     members:read of core and its own club-email:write alone (tests/core-service-roles.sh checks
#     members:read is held by SkyNotify's service account alone besides it, club-email:write by nobody
#     else; tests/sky-club-email-contract.sh uses the token), and its service account holds no realm-management role; skymail-exchange-worker's
#     token carries azp and client_id skymail-exchange-worker, aud skymail, resource_access exactly
#     skymail's skymail:exchange and no realm_access (what skymail-backend's Application permission on
#     GET /v1/exchange-commands/{id} reads), its service account holds that role alone and no
#     realm-management role, and nobody else holds it;
#   - SkyNotify's old names (a client skymail-seed, a role of skymail that is not SkyMail's) make the
#     skymail step leave everything alone with a WARNING and write nothing;
#   - the skymail operator step (the sandbox path) makes the three clients from nothing: its dry run writes
#     nothing, its real run makes, seeds and grants everything without a WARNING, a second run changes
#     nothing (no admin event) and its dry run plans nothing.
# tests/check-app-assignments-drift.sh covers the drift alarm's view of the four roles (seeded on YK,
# DK and ADMIN, write roles on DK) without a Keycloak.

SM_CLIENT=skymail
SM_SERVICE_CLIENT=skymail-service
SM_SERVICE_ACCOUNT=service-account-skymail-service
SM_ORIGIN=https://mail.yildizskylab.com
SM_REDIRECT=https://mail.yildizskylab.com/api/auth/callback/keycloak
SM_SCOPE=skymail-api-audience
# core for everyone too: SkyMail's BFF calls core's GET /v1/users/me/shell with the person's token.
SM_CORE_SCOPE=skymail-core-audience
SM_ROLES='["skymail:addresses","skymail:manage","skymail:read","skymail:use"]'
SM_YK_ROLES='["skymail:addresses","skymail:manage","skymail:use"]'
# ADMIN: the club addresses alone, no mail (Yusuf, 2026-12-06).
SM_ADMIN_ROLES='["skymail:addresses"]'
SM_NOTIFY_ROLE=skynotify:notifications:send
# SkyNotify's /v1 gate: POST /v1/notifications is refused with 403 without it (skynotify-backend main.go
# protectedAPI; ortak-kutu tickets 19 and 35).
SM_ACCESS_ROLE=skynotify:access
SM_SKYNOTIFY_ROLES='["skynotify:access","skynotify:notifications:send"]'
# core's Member reads (ortak-kutu ticket 11, core docs/club-members.md).
SM_MEMBERS_ROLE=members:read
# Its own Application permission for the sky-club-email provider (ortak-kutu ticket 30).
SM_CLUB_ROLE=club-email:write
# SkyMail's Exchange worker (e-skylab ADR 0104): skymail's skymail:exchange, its service account's only
# (skymail-backend's GET /v1/exchange-commands/{id}).
SM_WORKER_CLIENT=skymail-exchange-worker
SM_WORKER_ACCOUNT=service-account-skymail-exchange-worker
SM_EXCHANGE_ROLE=skymail:exchange

# The skymail roles a group holds directly, sorted JSON array.
sm_group_roles() {
  kcadm get "groups/$(cr_group_id "$1")/role-mappings/clients/$(lca_client_uuid "$SM_CLIENT")" -r "$V2_REALM" -c \
    | jq -c '[.[].name] | sort'
}

# The seed mark of a skymail role ("" when absent).
sm_seed_mark() {
  kcadm get "clients/$(lca_client_uuid "$SM_CLIENT")/roles" -r "$V2_REALM" -q briefRepresentation=false -c \
    | jq -r --arg r "$1" --arg a "$CR_ATTRIBUTE" '.[] | select(.name == $r) | ((.attributes // {})[$a][0] // "")'
}

sm_secret() {
  kcadm get "clients/$(lca_client_uuid "$1")/client-secret" -r "$V2_REALM" -c | jq -r '.value // empty'
}

# The skymail step alone with the harness administrator's kcadm session (the operator path, as in the
# sandbox realm). Arguments are extra `exec` options (environment).
sm_operator() {
  "${COMPOSE[@]}" exec -T \
    -e "KEYCLOAK_REALM=$V2_REALM" \
    -e "KEYCLOAK_RECONCILE_KCADM_CONFIG=$ADMIN_CONFIG" \
    -e KEYCLOAK_RECONCILE_ONLY=skymail \
    "$@" \
    keycloak /opt/keycloak/config/reconcile-account-center.sh 2>&1
}

# The login client's contract (both the first reconciliation's and the skymail step's).
sm_assert_login_client() {
  local uuid scope_uuid
  uuid=$(lca_client_uuid "$SM_CLIENT")
  [[ -n $uuid ]] || fail "the client $SM_CLIENT does not exist"
  json_assert "$(kcadm get "clients/$uuid" -r "$V2_REALM" -c)" \
    '.enabled == true and .name == "SkyMail" and .publicClient == false and .bearerOnly == false and .clientAuthenticatorType == "client-secret" and .standardFlowEnabled == true and .implicitFlowEnabled == false and .directAccessGrantsEnabled == false and .serviceAccountsEnabled == false and .fullScopeAllowed == false and .consentRequired == false and .frontchannelLogout == false and .rootUrl == $o and .baseUrl == ($o + "/") and .redirectUris == [$r] and .webOrigins == [$o] and .attributes["post.logout.redirect.uris"] == $o and .attributes["backchannel.logout.url"] == ($o + "/api/auth/backchannel-logout") and .attributes["backchannel.logout.session.required"] == "true" and .attributes["pkce.code.challenge.method"] == "S256" and .attributes["oauth2.device.authorization.grant.enabled"] == "false" and .attributes["oidc.ciba.grant.enabled"] == "false" and .attributes["standard.token.exchange.enabled"] == "false"' \
    "the client $SM_CLIENT is not the confidential BFF client of $SM_ORIGIN" --arg o "$SM_ORIGIN" --arg r "$SM_REDIRECT"
  json_assert "$(kcadm get "clients/$uuid/scope-mappings" -r "$V2_REALM" -c)" \
    '((.realmMappings // []) | length) == 0 and ((.clientMappings // {}) | length) == 0' \
    "the role scope of $SM_CLIENT is not empty"
  scope_uuid=$(kcadm get client-scopes -r "$V2_REALM" -c | jq -r --arg n "$SM_SCOPE" '[.[] | select(.name == $n) | .id] | if length == 1 then .[0] else "" end')
  [[ -n $scope_uuid ]] || fail "the client scope $SM_SCOPE is missing or duplicated"
  json_assert "$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c)" \
    'length == 1 and .[0].name == "skymail-audience" and .[0].protocolMapper == "oidc-audience-mapper" and .[0].config["included.client.audience"] == "skymail" and .[0].config["access.token.claim"] == "true" and .[0].config["id.token.claim"] == "false" and .[0].config["introspection.token.claim"] == "true"' \
    "the client scope $SM_SCOPE does not carry exactly the skymail Audience mapper"
  scope_uuid=$(kcadm get client-scopes -r "$V2_REALM" -c | jq -r --arg n "$SM_CORE_SCOPE" '[.[] | select(.name == $n) | .id] | if length == 1 then .[0] else "" end')
  [[ -n $scope_uuid ]] || fail "the client scope $SM_CORE_SCOPE is missing or duplicated"
  json_assert "$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c)" \
    'length == 1 and .[0].name == "core-audience" and .[0].protocolMapper == "oidc-audience-mapper" and .[0].config["included.client.audience"] == "core" and .[0].config["access.token.claim"] == "true" and .[0].config["id.token.claim"] == "false" and .[0].config["introspection.token.claim"] == "true"' \
    "the client scope $SM_CORE_SCOPE does not carry exactly the core Audience mapper"
  json_assert "$(kcadm get "clients/$uuid/default-client-scopes" -r "$V2_REALM" -c)" \
    '[.[].name] as $n | all(["basic", "roles", "profile", $s, $c][]; . as $w | $n | index($w) != null)' \
    "the default scopes of $SM_CLIENT lack basic, roles, profile, $SM_SCOPE or $SM_CORE_SCOPE" --arg s "$SM_SCOPE" --arg c "$SM_CORE_SCOPE"
  json_assert "$(kcadm get "clients/$uuid/optional-client-scopes" -r "$V2_REALM" -c)" '[.[] | select(.name == $s or .name == $c)] | length == 0' \
    "$SM_SCOPE or $SM_CORE_SCOPE is an optional scope of $SM_CLIENT" --arg s "$SM_SCOPE" --arg c "$SM_CORE_SCOPE"
  json_assert "$(kcadm get "clients/$uuid/protocol-mappers/models" -r "$V2_REALM" -c 2>/dev/null || printf '[]')" \
    '[.[] | select(.protocolMapper == "oidc-group-membership-mapper" or (.config["claim.name"] // "") == "groups")] | length == 0' \
    "the client $SM_CLIENT has a mapper writing groups"
}

# The service client's contract.
sm_assert_service_client() {
  local uuid
  uuid=$(lca_client_uuid "$SM_SERVICE_CLIENT")
  [[ -n $uuid ]] || fail "the client $SM_SERVICE_CLIENT does not exist"
  json_assert "$(kcadm get "clients/$uuid" -r "$V2_REALM" -c)" \
    '.enabled == true and .publicClient == false and .bearerOnly == false and .clientAuthenticatorType == "client-secret" and .serviceAccountsEnabled == true and .standardFlowEnabled == false and .implicitFlowEnabled == false and .directAccessGrantsEnabled == false and .fullScopeAllowed == false and ((.redirectUris // []) | length == 0) and ((.webOrigins // []) | length == 0)' \
    "the client $SM_SERVICE_CLIENT is not a confidential client-credentials-only client without full scope"
  json_assert "$(kcadm get "clients/$uuid/service-account-user" -r "$V2_REALM" -c)" '.username == $a' \
    "the client $SM_SERVICE_CLIENT has no service account $SM_SERVICE_ACCOUNT" --arg a "$SM_SERVICE_ACCOUNT"
  json_assert "$(kcadm get "clients/$uuid/scope-mappings" -r "$V2_REALM" -c)" \
    '((.realmMappings // []) | length) == 0 and ((.clientMappings // {}) | keys) == ["core", "skynotify"] and ([.clientMappings.skynotify.mappings[].name] | sort) == $n and ([.clientMappings.core.mappings[].name] == [$m])' \
    "the role scope of $SM_SERVICE_CLIENT is not exactly skynotify/$SM_ACCESS_ROLE, skynotify/$SM_NOTIFY_ROLE and core/$SM_MEMBERS_ROLE" --argjson n "$SM_SKYNOTIFY_ROLES" --arg m "$SM_MEMBERS_ROLE"
}

# The Exchange worker's contract: the skymail-service shape, and skymail/skymail:exchange alone in its
# role scope.
sm_assert_worker_client() {
  local uuid
  uuid=$(lca_client_uuid "$SM_WORKER_CLIENT")
  [[ -n $uuid ]] || fail "the client $SM_WORKER_CLIENT does not exist"
  json_assert "$(kcadm get "clients/$uuid" -r "$V2_REALM" -c)" \
    '.enabled == true and .publicClient == false and .bearerOnly == false and .clientAuthenticatorType == "client-secret" and .serviceAccountsEnabled == true and .standardFlowEnabled == false and .implicitFlowEnabled == false and .directAccessGrantsEnabled == false and .fullScopeAllowed == false and .consentRequired == false and ((.redirectUris // []) | length == 0) and ((.webOrigins // []) | length == 0) and ((.attributes // {})["oauth2.device.authorization.grant.enabled"] == "false") and ((.attributes // {})["oidc.ciba.grant.enabled"] == "false") and ((.attributes // {})["standard.token.exchange.enabled"] == "false")' \
    "the client $SM_WORKER_CLIENT is not a confidential client-credentials-only client without full scope"
  json_assert "$(kcadm get "clients/$uuid/service-account-user" -r "$V2_REALM" -c)" '.username == $a' \
    "the client $SM_WORKER_CLIENT has no service account $SM_WORKER_ACCOUNT" --arg a "$SM_WORKER_ACCOUNT"
  json_assert "$(kcadm get "clients/$uuid/scope-mappings" -r "$V2_REALM" -c)" \
    '((.realmMappings // []) | length) == 0 and ((.clientMappings // {}) | keys) == ["skymail"] and ([.clientMappings.skymail.mappings[].name] == [$r])' \
    "the role scope of $SM_WORKER_CLIENT is not exactly skymail/$SM_EXCHANGE_ROLE" --arg r "$SM_EXCHANGE_ROLE"
  json_assert "$(kcadm get "clients/$uuid/default-client-scopes" -r "$V2_REALM" -c)" '[.[].name] | index("roles") != null' \
    "the client $SM_WORKER_CLIENT lacks the default client scope roles (no resource_access, no aud skymail)"
}

# skymail:exchange on skymail: its description, not a composite.
sm_assert_exchange_role() {
  json_assert "$(kcadm get "clients/$(lca_client_uuid "$SM_CLIENT")/roles/$SM_EXCHANGE_ROLE" -r "$V2_REALM" -c)" \
    '.composite == false and (.description | startswith("SkyMail: Exchange işçisi")) and (.description | test("ADR 0104"))' \
    "$SM_EXCHANGE_ROLE was created without its description or as a composite"
}

# The Exchange worker's client-credentials token is what skymail-backend's Application permission
# reads; its service account holds skymail:exchange alone, no realm-management role, and nobody else
# holds the role (csr_held_by_service_account_only: no other user, group, composite or default role).
sm_assert_worker_token() {
  local account_id
  csr_service_token "$SM_WORKER_CLIENT"
  json_assert "$CSR_PAYLOAD" \
    '.azp == $c and .client_id == $c and ((.aud // []) | if type == "array" then . else [.] end | index("skymail")) != null and ((.resource_access // {}) | keys) == ["skymail"] and .resource_access.skymail.roles == [$r] and (has("realm_access") | not)' \
    "the $SM_WORKER_CLIENT token is not azp and client_id $SM_WORKER_CLIENT, aud skymail with $SM_EXCHANGE_ROLE of skymail alone" --arg c "$SM_WORKER_CLIENT" --arg r "$SM_EXCHANGE_ROLE"
  account_id=$(kcadm get "clients/$(lca_client_uuid "$SM_WORKER_CLIENT")/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  json_assert "$(kcadm get "users/$account_id/role-mappings" -r "$V2_REALM" -c)" \
    '((.clientMappings // {}) | keys) == ["skymail"] and ([(.clientMappings.skymail.mappings // [])[].name] == [$r])' \
    "$SM_WORKER_ACCOUNT holds another client role than skymail/$SM_EXCHANGE_ROLE" --arg r "$SM_EXCHANGE_ROLE"
  json_assert "$(kcadm get "users/$account_id/role-mappings/clients/$(lca_client_uuid realm-management)/composite" -r "$V2_REALM" -c)" \
    'length == 0' "$SM_WORKER_ACCOUNT holds a realm-management role"
  csr_held_by_service_account_only "$SM_EXCHANGE_ROLE" "$SM_CLIENT" "$SM_WORKER_ACCOUNT"
}

stage_skymail_after_first_reconciliation() {
  CURRENT_STAGE='SkyMail: the login client, its roles and its service client made by the first reconciliation'
  local log="$TEST_STATE_DIR/reconcile-first.log" roles path secret client
  grep -Fq "[reconcile] SkyNotify's old client names in realm $V2_REALM: none (verified)" "$log" \
    || fail 'the first reconciliation did not check the old SkyNotify names'
  for client in "$SM_CLIENT" "$SM_SERVICE_CLIENT" "$SM_WORKER_CLIENT"; do
    grep -Fq "[reconcile] client $client: created" "$log" || fail "the first reconciliation did not create the client $client"
  done
  grep -Fq "[reconcile] client $SM_CLIENT addresses ($SM_ORIGIN): updated (" "$log" \
    || fail "the first reconciliation did not set the addresses of $SM_CLIENT"
  grep -Fq "[reconcile] client $SM_CLIENT back-channel logout ($SM_ORIGIN/api/auth/backchannel-logout): updated (" "$log" \
    || fail "the first reconciliation did not set the back-channel logout of $SM_CLIENT"
  sm_assert_login_client
  grep -Fq "[reconcile] Privileged roles of $SM_CLIENT (4): created (skymail:use, skymail:manage, skymail:read, skymail:addresses)" "$log" \
    || fail "the first reconciliation did not create SkyMail's four roles"
  grep -Fq "[reconcile] WARNING: skymail roles not yet granted to the Privileged groups: skymail:use skymail:manage skymail:read skymail:addresses" "$log" \
    || fail 'the first reconciliation did not report the unseeded skymail roles'
  roles=$(kcadm get "clients/$(lca_client_uuid "$SM_CLIENT")/roles" -r "$V2_REALM" -q briefRepresentation=false -c)
  # Its four Privileged roles and the Exchange worker's service role skymail:exchange.
  json_assert "$roles" '([.[] | select(.name != $x) | .name] | sort) == $want and all(.[] | select(.name != $x); .composite == false and (.description | startswith("SkyMail: ")) and (.description | test("ADR 0100")))' \
    "the roles of $SM_CLIENT are not exactly its four with their descriptions" --argjson want "$SM_ROLES" --arg x "$SM_EXCHANGE_ROLE"
  json_assert "$roles" '[.[].name] | index($x) != null' "the first reconciliation did not create $SM_EXCHANGE_ROLE on $SM_CLIENT" --arg x "$SM_EXCHANGE_ROLE"
  sm_assert_exchange_role
  for path in /ADMIN /UYELER/YK; do
    [[ $(sm_group_roles "$path") == '[]' ]] || fail "the reconciler identity granted a skymail role to $path"
  done
  [[ -z $(sm_seed_mark skymail:use) ]] || fail 'the reconciler identity marked skymail:use as seeded'
  sm_assert_service_client
  grep -Fq "[reconcile] role scope of $SM_SERVICE_CLIENT: updated (+skynotify/$SM_NOTIFY_ROLE; fullScopeAllowed is false)" "$log" \
    || fail "the first reconciliation did not map $SM_NOTIFY_ROLE into the role scope of $SM_SERVICE_CLIENT"
  grep -Fq "[reconcile] WARNING: $SM_NOTIFY_ROLE is not yet granted to service account $SM_SERVICE_ACCOUNT by the operator step" "$log" \
    || fail "the first reconciliation did not report $SM_NOTIFY_ROLE for $SM_SERVICE_ACCOUNT"
  grep -Fq "[reconcile] role scope of $SM_SERVICE_CLIENT: updated (+skynotify/$SM_ACCESS_ROLE; fullScopeAllowed is false)" "$log" \
    || fail "the first reconciliation did not map $SM_ACCESS_ROLE into the role scope of $SM_SERVICE_CLIENT"
  grep -Fq "[reconcile] WARNING: $SM_ACCESS_ROLE is not yet granted to service account $SM_SERVICE_ACCOUNT by the operator step" "$log" \
    || fail "the first reconciliation did not report $SM_ACCESS_ROLE for $SM_SERVICE_ACCOUNT"
  grep -Fq "[reconcile] role scope of $SM_SERVICE_CLIENT: updated (+core/$SM_MEMBERS_ROLE; fullScopeAllowed is false)" "$log" \
    || fail "the first reconciliation did not map $SM_MEMBERS_ROLE into the role scope of $SM_SERVICE_CLIENT"
  grep -Fq "[reconcile] WARNING: $SM_MEMBERS_ROLE is not yet granted to service account $SM_SERVICE_ACCOUNT by the operator step" "$log" \
    || fail "the first reconciliation did not report $SM_MEMBERS_ROLE for $SM_SERVICE_ACCOUNT"
  grep -Fq "[reconcile] client role $SM_CLUB_ROLE of $SM_SERVICE_CLIENT: created" "$log" \
    || fail "the first reconciliation did not create $SM_CLUB_ROLE on $SM_SERVICE_CLIENT"
  grep -Fq "[reconcile] WARNING: $SM_CLUB_ROLE is not yet granted to service account $SM_SERVICE_ACCOUNT by the operator step" "$log" \
    || fail "the first reconciliation did not report $SM_CLUB_ROLE for $SM_SERVICE_ACCOUNT"
  # The Exchange worker: skymail:exchange made on skymail, mapped into its role scope, held by nobody.
  sm_assert_worker_client
  grep -Fq "[reconcile] client role $SM_EXCHANGE_ROLE of $SM_CLIENT: created" "$log" \
    || fail "the first reconciliation did not create $SM_EXCHANGE_ROLE on $SM_CLIENT"
  grep -Fq "[reconcile] role scope of $SM_WORKER_CLIENT: updated (+$SM_CLIENT/$SM_EXCHANGE_ROLE; fullScopeAllowed is false)" "$log" \
    || fail "the first reconciliation did not map $SM_EXCHANGE_ROLE into the role scope of $SM_WORKER_CLIENT"
  grep -Fq "[reconcile] WARNING: $SM_EXCHANGE_ROLE is not yet granted to service account $SM_WORKER_ACCOUNT by the operator step" "$log" \
    || fail "the first reconciliation did not report $SM_EXCHANGE_ROLE for $SM_WORKER_ACCOUNT"
  json_assert "$(kcadm get "clients/$(lca_client_uuid "$SM_CLIENT")/roles/$SM_EXCHANGE_ROLE/users" -r "$V2_REALM" -c)" 'length == 0' \
    "a user holds $SM_EXCHANGE_ROLE after the first reconciliation"
  json_assert "$(kcadm get "clients/$(lca_client_uuid "$SM_CLIENT")/roles/$SM_EXCHANGE_ROLE/groups" -r "$V2_REALM" -c)" 'length == 0' \
    "a group holds $SM_EXCHANGE_ROLE after the first reconciliation"
  for client in "$SM_CLIENT" "$SM_SERVICE_CLIENT" "$SM_WORKER_CLIENT"; do
    secret=$(sm_secret "$client")
    [[ -n $secret ]] || fail "Keycloak generated no client secret for $client"
    ! grep -Fq -- "$secret" "$log" || fail "the first reconciliation printed the client secret of $client"
  done
}

# After stage_skynotify_roles_seeded_by_operator (the core-roles operator runs, /UYELER/DK in place
# for the first of them).
stage_skymail_roles_seeded_by_operator() {
  CURRENT_STAGE='SkyMail: roles seeded once to YK and DK by the core-roles operator step'
  local role access sub userinfo
  for role in skymail:use skymail:manage; do
    [[ $(sm_seed_mark "$role") =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ /UYELER/YK$ ]] \
      || fail "$role was not seeded to YK alone (got: $(sm_seed_mark "$role"))"
  done
  [[ $(sm_seed_mark skymail:read) =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ /UYELER/DK$ ]] \
    || fail "skymail:read was not seeded to DK alone (got: $(sm_seed_mark skymail:read))"
  [[ $(sm_seed_mark skymail:addresses) =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ /ADMIN,/UYELER/YK$ ]] \
    || fail "skymail:addresses was not seeded to ADMIN and YK alone (got: $(sm_seed_mark skymail:addresses))"
  [[ $(sm_group_roles /UYELER/YK) == "$SM_YK_ROLES" ]] || fail "/UYELER/YK does not hold exactly skymail:use, skymail:manage and skymail:addresses: $(sm_group_roles /UYELER/YK)"
  [[ $(sm_group_roles /ADMIN) == "$SM_ADMIN_ROLES" ]] || fail "/ADMIN does not hold exactly skymail:addresses (no mail role): $(sm_group_roles /ADMIN)"

  CURRENT_STAGE='SkyMail: the YK member'"'"'s token is what skymail-backend reads'
  lca_login "$SM_CLIENT" "$SM_REDIRECT" "$(sm_secret "$SM_CLIENT")" "$AP_USER" "$AP_PASSWORD" 'openid email profile'
  json_assert "$LCA_ACCESS_PAYLOAD" \
    '.azp == "skymail" and ((.aud // []) | if type == "array" then . else [.] end | sort) == ["core", "skymail"]' \
    'the YK member'"'"'s skymail token is not aud skymail and core'
  json_assert "$LCA_ID_PAYLOAD" '((.aud // []) | if type == "array" then . else [.] end | index("core")) == null' \
    'the YK member'"'"'s skymail ID token names core'
  json_assert "$LCA_ACCESS_PAYLOAD" \
    '((.resource_access // {}) | keys) == ["skymail"] and ((.resource_access.skymail.roles // []) | sort) == $want and (has("realm_access") | not) and (has("groups") | not)' \
    'the YK member'"'"'s skymail token does not carry skymail:use, skymail:manage and skymail:addresses alone (or carries realm roles or groups)' --argjson want "$SM_YK_ROLES"
  access=$LCA_ACCESS_TOKEN
  sub=$(jq -r .sub <<<"$LCA_ACCESS_PAYLOAD")
  userinfo=$(curl --fail --silent --show-error -H "Authorization: Bearer $access" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/userinfo") \
    || fail 'Keycloak userinfo refused the YK member'"'"'s skymail token'
  json_assert "$userinfo" '.sub == $s' 'userinfo does not answer with the token'"'"'s sub' --arg s "$sub"

  CURRENT_STAGE='SkyMail: a person outside the Privileged groups gets aud skymail and core and no role'
  lca_login "$SM_CLIENT" "$SM_REDIRECT" "$(sm_secret "$SM_CLIENT")" "$LCA_USER" "$LCA_PASSWORD"
  json_assert "$LCA_ACCESS_PAYLOAD" \
    '((.aud // []) | if type == "array" then . else [.] end | sort) == ["core", "skymail"] and ((.resource_access.skymail.roles // []) | length) == 0' \
    'a person outside the Privileged groups got a skymail role, or not aud skymail and core'
}

# After stage_core_service_roles_granted_by_operator (the service-roles operator step granted
# skymail-service its SkyNotify role), before the no-op reconciliation.
stage_skymail_after_operator_steps() {
  CURRENT_STAGE='SkyMail: the skymail-service token carries skynotify:access, skynotify:notifications:send, members:read and club-email:write alone'
  local output before skymail_uuid service_uuid dk_id seed_uuid old_role_id role status account_id
  csr_service_token "$SM_SERVICE_CLIENT"
  json_assert "$CSR_PAYLOAD" \
    '.azp == $c and .client_id == $c and ((.aud // []) | if type == "array" then . else [.] end | (index("skynotify") != null and index("core") != null)) and ((.resource_access // {}) | keys) == ["core", "skymail-service", "skynotify"] and (.resource_access.skynotify.roles | sort) == $n and .resource_access.core.roles == [$m] and .resource_access[$c].roles == [$w] and (has("realm_access") | not)' \
    "the $SM_SERVICE_CLIENT token is not aud skynotify and core with $SM_ACCESS_ROLE, $SM_NOTIFY_ROLE, $SM_MEMBERS_ROLE and its own $SM_CLUB_ROLE alone" --arg c "$SM_SERVICE_CLIENT" --argjson n "$SM_SKYNOTIFY_ROLES" --arg m "$SM_MEMBERS_ROLE" --arg w "$SM_CLUB_ROLE"
  # The service account itself: SkyNotify's two roles exactly, and no Keycloak admin role
  # (realm-management, effective: composites included), whatever the role scope lets into the token.
  account_id=$(kcadm get "clients/$(lca_client_uuid "$SM_SERVICE_CLIENT")/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  json_assert "$(kcadm get "users/$account_id/role-mappings/clients/$(lca_client_uuid skynotify)" -r "$V2_REALM" -c)" \
    '([.[].name] | sort) == $n' "$SM_SERVICE_ACCOUNT does not hold exactly $SM_ACCESS_ROLE and $SM_NOTIFY_ROLE of skynotify" --argjson n "$SM_SKYNOTIFY_ROLES"
  json_assert "$(kcadm get "users/$account_id/role-mappings/clients/$(lca_client_uuid realm-management)/composite" -r "$V2_REALM" -c)" \
    'length == 0' "$SM_SERVICE_ACCOUNT holds a realm-management role"

  CURRENT_STAGE='SkyMail: the Exchange worker token carries skymail:exchange of skymail alone'
  sm_assert_worker_token

  CURRENT_STAGE='SkyMail: SkyNotify'"'"'s old names stop the skymail step'
  seed_uuid=$(kcadm create clients -r "$V2_REALM" -s clientId=skymail-seed -s publicClient=false -i)
  before=$(csr_newest_event)
  status=0
  output=$(sm_operator) || status=$?
  [[ $status == 3 ]] || { printf '%s\n' "$output" >&2; fail "the skymail step next to an old SkyNotify client exited $status, not 3"; }
  csr_expect_lines "$output" 'the skymail step next to an old SkyNotify client' \
    "[reconcile] WARNING: SkyNotify's old names are still in realm $V2_REALM (client skymail-seed): SkyMail's clients" \
    "SkyMail not touched: SkyNotify's old names are still in realm $V2_REALM; rename SkyNotify first (runbook §36)"
  ! grep -Fq 'SkyMail clients and roles are' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'the skymail step next to an old SkyNotify client said it reconciled SkyMail'; }
  [[ $(csr_events_since "$before") == 0 ]] || fail 'the skymail step wrote something next to an old SkyNotify client'
  kcadm delete "clients/$seed_uuid" -r "$V2_REALM" >/dev/null
  skymail_uuid=$(lca_client_uuid "$SM_CLIENT")
  kcadm create "clients/$skymail_uuid/roles" -r "$V2_REALM" -s name=skymail:access >/dev/null
  old_role_id=$(kcadm get "clients/$skymail_uuid/roles" -r "$V2_REALM" -c | jq -r '.[] | select(.name == "skymail:access") | .id')
  before=$(csr_newest_event)
  status=0
  output=$(sm_operator) || status=$?
  [[ $status == 3 ]] || { printf '%s\n' "$output" >&2; fail "the skymail step next to an old SkyNotify role exited $status, not 3"; }
  csr_expect_lines "$output" 'the skymail step next to an old SkyNotify role' \
    "[reconcile] WARNING: SkyNotify's old names are still in realm $V2_REALM (role skymail:access of skymail): SkyMail's clients" \
    "SkyMail not touched: SkyNotify's old names are still in realm $V2_REALM; rename SkyNotify first (runbook §36)"
  [[ $(csr_events_since "$before") == 0 ]] || fail 'the skymail step wrote something next to an old SkyNotify role'
  kcadm delete "roles-by-id/$old_role_id" -r "$V2_REALM" >/dev/null

  CURRENT_STAGE='SkyMail: the skymail operator step makes SkyMail from nothing (the sandbox path)'
  service_uuid=$(lca_client_uuid "$SM_SERVICE_CLIENT")
  kcadm delete "clients/$skymail_uuid" -r "$V2_REALM" >/dev/null
  kcadm delete "clients/$service_uuid" -r "$V2_REALM" >/dev/null
  kcadm delete "clients/$(lca_client_uuid "$SM_WORKER_CLIENT")" -r "$V2_REALM" >/dev/null
  # DK as production has it, for the seeding of skymail:read (DK alone).
  dk_id=$(kcadm create "groups/$(cr_group_id /UYELER)/children" -r "$V2_REALM" -s name=DK -i)
  before=$(csr_newest_event)
  output=$(sm_operator -e KEYCLOAK_RECONCILE_CHECK=true) || { printf '%s\n' "$output" >&2; fail 'the dry run of the skymail step failed'; }
  csr_expect_lines "$output" 'the dry run of the skymail step' \
    '[reconcile] would kcadm create clients (-s clientId=skymail ' \
    '[reconcile] would kcadm create clients (-s clientId=skymail-service ' \
    '[reconcile] would kcadm create clients (-s clientId=skymail-exchange-worker ' \
    "[reconcile] client $SM_CLIENT: created" \
    "[reconcile] client $SM_SERVICE_CLIENT: created" \
    "[reconcile] client $SM_WORKER_CLIENT: created" \
    'SkyMail clients and roles are checked; nothing was written ('
  [[ $(csr_events_since "$before") == 0 ]] || fail 'the dry run of the skymail step wrote something'
  [[ -z $(lca_client_uuid "$SM_CLIENT") && -z $(lca_client_uuid "$SM_SERVICE_CLIENT") && -z $(lca_client_uuid "$SM_WORKER_CLIENT") ]] \
    || fail 'the dry run of the skymail step made a client'
  output=$(sm_operator) || { printf '%s\n' "$output" >&2; fail 'the skymail step failed'; }
  csr_expect_lines "$output" 'the skymail step' \
    'SkyMail clients and roles are reconciled.' \
    "[reconcile] client $SM_CLIENT: created" \
    "[reconcile] Privileged roles of $SM_CLIENT (4): created (skymail:use, skymail:manage, skymail:read, skymail:addresses)" \
    '[reconcile] skymail role skymail:use: seeded once to /UYELER/YK (granted to: /UYELER/YK)' \
    '[reconcile] skymail role skymail:manage: seeded once to /UYELER/YK (granted to: /UYELER/YK)' \
    '[reconcile] skymail role skymail:read: seeded once to /UYELER/DK (granted to: /UYELER/DK)' \
    '[reconcile] skymail role skymail:addresses: seeded once to /ADMIN,/UYELER/YK (granted to: /ADMIN, /UYELER/YK)' \
    "[reconcile] client $SM_SERVICE_CLIENT: created" \
    "[reconcile] role scope of $SM_SERVICE_CLIENT: updated (+skynotify/$SM_NOTIFY_ROLE; fullScopeAllowed is false)" \
    "[reconcile] service account $SM_SERVICE_ACCOUNT: $SM_NOTIFY_ROLE granted" \
    "[reconcile] role scope of $SM_SERVICE_CLIENT: updated (+core/$SM_MEMBERS_ROLE; fullScopeAllowed is false)" \
    "[reconcile] service account $SM_SERVICE_ACCOUNT: $SM_MEMBERS_ROLE granted" \
    "[reconcile] role scope of $SM_SERVICE_CLIENT: updated (+skynotify/$SM_ACCESS_ROLE; fullScopeAllowed is false)" \
    "[reconcile] service account $SM_SERVICE_ACCOUNT: $SM_ACCESS_ROLE granted" \
    "[reconcile] client role $SM_CLUB_ROLE of $SM_SERVICE_CLIENT: created" \
    "[reconcile] service account $SM_SERVICE_ACCOUNT: $SM_CLUB_ROLE granted" \
    "[reconcile] client role $SM_CLUB_ROLE of $SM_SERVICE_CLIENT: grant recorded (skylab.granted-service-accounts=" \
    "[reconcile] client $SM_WORKER_CLIENT: created" \
    "[reconcile] client role $SM_EXCHANGE_ROLE of $SM_CLIENT: created" \
    "[reconcile] role scope of $SM_WORKER_CLIENT: updated (+$SM_CLIENT/$SM_EXCHANGE_ROLE; fullScopeAllowed is false)" \
    "[reconcile] service account $SM_WORKER_ACCOUNT: $SM_EXCHANGE_ROLE granted" \
    "[reconcile] client role $SM_EXCHANGE_ROLE of $SM_CLIENT: grant recorded (skylab.granted-service-accounts=" \
    '[reconcile] applied 13 grant change(s)'
  ! grep -Fq WARNING <<<"$output" || { printf '%s\n' "$output" >&2; fail 'the skymail step warned'; }
  for role in "$(sm_secret "$SM_CLIENT")" "$(sm_secret "$SM_SERVICE_CLIENT")" "$(sm_secret "$SM_WORKER_CLIENT")"; do
    [[ -n $role ]] || fail 'a SkyMail client has no secret after the skymail step'
    ! grep -Fq -- "$role" <<<"$output" || fail 'the skymail step printed a client secret'
  done
  sm_assert_login_client
  sm_assert_service_client
  sm_assert_worker_client
  sm_assert_exchange_role
  [[ $(sm_group_roles /UYELER/YK) == "$SM_YK_ROLES" ]] || fail "the skymail step did not give /UYELER/YK skymail:use, skymail:manage and skymail:addresses"
  [[ $(sm_group_roles /ADMIN) == "$SM_ADMIN_ROLES" ]] || fail "the skymail step did not give /ADMIN skymail:addresses alone"
  [[ $(sm_group_roles /UYELER/DK) == '["skymail:read"]' ]] || fail "the skymail step did not give /UYELER/DK skymail:read alone"
  csr_service_token "$SM_SERVICE_CLIENT"
  json_assert "$CSR_PAYLOAD" '(.resource_access.skynotify.roles | sort) == $n and .resource_access.core.roles == [$m] and .resource_access[$c].roles == [$w]' \
    "the $SM_SERVICE_CLIENT token made by the skymail step lacks $SM_ACCESS_ROLE, $SM_NOTIFY_ROLE, $SM_MEMBERS_ROLE or $SM_CLUB_ROLE" --argjson n "$SM_SKYNOTIFY_ROLES" --arg m "$SM_MEMBERS_ROLE" --arg c "$SM_SERVICE_CLIENT" --arg w "$SM_CLUB_ROLE"
  sm_assert_worker_token
  kcadm delete "groups/$dk_id" -r "$V2_REALM" >/dev/null
  before=$(csr_newest_event)
  output=$(sm_operator) || { printf '%s\n' "$output" >&2; fail 'the second skymail step failed'; }
  csr_expect_lines "$output" 'the second skymail step' '[reconcile] applied 0 grant change(s)' \
    "[reconcile] client $SM_CLIENT: unchanged" "[reconcile] client $SM_SERVICE_CLIENT: unchanged" \
    "[reconcile] client $SM_WORKER_CLIENT: unchanged" \
    "[reconcile] Privileged roles of $SM_CLIENT (4): unchanged" \
    "[reconcile] role scope of $SM_WORKER_CLIENT: unchanged ($SM_CLIENT/$SM_EXCHANGE_ROLE is mapped)" \
    "[reconcile] service account $SM_WORKER_ACCOUNT: $SM_EXCHANGE_ROLE unchanged (held)" \
    "[reconcile] service account service-account-skynotify-backend: $SM_MEMBERS_ROLE unchanged (held)"
  # (NOTEs name the other SkyNotify roles core's service account holds and the other core roles
  # SkyNotify's holds: the step manages only the lines that name skymail-service, their other
  # clients among them, so members:read is "unchanged (held)" for skynotify-backend too.)
  ! grep -Eq 'granted$|grant recorded|WARNING|updated|created|seeded once to' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'the second skymail step changed or reported something'; }
  [[ $(csr_events_since "$before") == 0 ]] || fail 'the second skymail step wrote something'
  output=$(sm_operator -e KEYCLOAK_RECONCILE_CHECK=true) || { printf '%s\n' "$output" >&2; fail 'the dry run after the skymail step failed'; }
  csr_expect_lines "$output" 'the dry run after the skymail step' '[reconcile] check: 0 grant change(s) pending' \
    'SkyMail clients and roles are checked; nothing was written (0 write(s) withheld).'

  CURRENT_STAGE='SkyMail: core-erasure takes skymail:account:erase back on the new skymail client'
  # Deleting skymail above took its erase role (core-erasure-client.sh's fixture) with it; the operator
  # script puts the role, its mapping in account-erase-skymail and the service account's grant back,
  # or the no-op reconciliation below would find core-erasure drifted.
  output=$("${COMPOSE[@]}" run --rm --no-deps \
    -e KEYCLOAK_ADMIN_REALM=master \
    -e KEYCLOAK_REALM="$V2_REALM" \
    -e KEYCLOAK_ERASURE_ADMIN_USERNAME=admin \
    -e KEYCLOAK_ERASURE_ADMIN_PASSWORD=integration-admin-password \
    -e SKY_HARNESS=1 \
    --entrypoint /opt/keycloak/config/create-erasure-client.sh \
    keycloak-config --apply 2>&1) || { printf '%s\n' "$output" >&2; fail 'create-erasure-client.sh failed on the new skymail client'; }
  csr_expect_lines "$output" 'create-erasure-client.sh on the new skymail client' \
    '[erasure-client] create client role skymail:account:erase on skymail' \
    '[erasure-client] map role skymail/skymail:account:erase in scope account-erase-skymail' \
    '[erasure-client] assign role skymail/skymail:account:erase to service-account-core-erasure' \
    '[erasure-client] applied 3 change(s)'
}
