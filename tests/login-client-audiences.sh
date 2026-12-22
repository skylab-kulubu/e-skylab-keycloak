# shellcheck shell=bash
# Sourced by run-integration.sh; uses its kcadm, fail, json_assert, v2_jwt_payload, V2_REALM
# and TEST_STATE_DIR.
#
# Login clients whose access tokens must name the API they call in aud even for a person who
# holds no role of that API: Keycloak's audience-resolve only adds a client whose roles the token
# carries. The scopes are made by hand in production first and adopted by the reconciler:
#   skyforms      -> skyforms-forms-audience     (forms-audience, aud += forms; forms-backend
#                    RequireAudience, members got 401 without it)
#   skyforms      -> skyforms-core-audience      (core-audience, aud += core; forms-frontend calls
#                    core with the person's own token: the person picker, /v1/groups;
#                    ekip-yetkileri ticket 03 §7; made by the reconciler, not by hand)
#   skyapp        -> skyapp-core-audience        (core-audience, aud += core; sky-app calls core with
#                    the person's own token: /v1/users/me, tickets, SkyPass, check-in; skyapp keeps
#                    its full scope, so only a holder of a core role got it; made by the reconciler)
#   frontend-main -> frontend-main-core-audience (core-audience, aud += core; core ADR 0019,
#                    every CMS image upload through the site got 401 without it)
#   frontend-arge -> frontend-arge-core-audience (core-audience, aud += core; arge's CMS
#                    uploads go to core /v1/media with the editor's token after the move to
#                    inscribed, ADR-0056)
#   skynotify     -> skynotify-core-audience     (core-audience, aud += core; the SkyNotify UI's BFF
#                    calls core's GET /v1/users/me/shell with the person's token; made by the
#                    reconciler; skymail gets skymail-core-audience the same way, tests/skymail-client.sh)
# The fixture realm has skyforms but neither site client, like the sandbox realm: the first
# reconciliation must skip both with a warning. skyforms gets the scope the way
# the Admin Console made it in production, so the first reconciliation must adopt it in place.
#
# The sites' scopes come from reconcile_login_clients, which also narrows frontend-main,
# frontend-arge and skynotify (admin-token-authz 16-18): aud skycms from the shared skycms-audience
# scope, no full scope, no role scope mapping, and no groups on SkyNotify. The fixture's skynotify is
# narrowed by the first reconciliation, the sites by the second; a real login of a person holding
# roles of core, admin and skynotify then shows the narrowed tokens. tests/login-clients.sh proves the
# step in depth against production-shaped clients.
#
# skyforms also gets the groups claim from its own scope skyforms-groups (Forms' sidebar label reads
# groups from the access token): full paths in the access token and introspection
# only, the same shape as the sites' groups mapper (config/site-clients.sh).

LCA_USER='audience-fixture'
LCA_PASSWORD='audience-fixture-password-change-me'
LCA_SKYFORMS_SCOPE=skyforms-forms-audience
LCA_SKYFORMS_GROUPS_SCOPE=skyforms-groups
LCA_SKYFORMS_CORE_SCOPE=skyforms-core-audience
LCA_SKYAPP_CORE_SCOPE=skyapp-core-audience
LCA_FRONTEND_MAIN_SCOPE=frontend-main-core-audience
LCA_FRONTEND_ARGE_SCOPE=frontend-arge-core-audience
LCA_SKYFORMS_REDIRECT=https://forms.yildizskylab.com/api/auth/callback/keycloak
LCA_FRONTEND_MAIN_REDIRECT=https://yildizskylab.com/api/auth/callback/keycloak
LCA_FRONTEND_ARGE_REDIRECT=https://arge.yildizskylab.com/api/auth/callback/keycloak
# The reconciliation leaves the SkyNotify UI's notify. address alone (ADR-0090; the fixture starts with
# production's hand-made iletisim.).
LCA_SKYNOTIFY_REDIRECT=https://notify.yildizskylab.com/api/auth/callback/keycloak
# sky-app's public client signs in with its own scheme (fixture realm); the inbox needs aud skynotify (iletisim-servisi 04).
LCA_SKYAPP_REDIRECT=com.yildizskylab.skyapp:/oauth/callback
LCA_HAND_MADE_SCOPE_UUID=''
LCA_HAND_MADE_MAPPER_UUID=''
LCA_ACCESS_TOKEN=''
LCA_ACCESS_PAYLOAD=''
LCA_ID_PAYLOAD=''
LCA_REFRESH_EXPIRES_IN=''

lca_client_uuid() {
  kcadm get clients -r "$V2_REALM" -q "clientId=$1" -c \
    | jq -r --arg id "$1" '.[] | select(.clientId == $id) | .id'
}

lca_scope_uuids() {
  kcadm get client-scopes -r "$V2_REALM" -c \
    | jq -r --arg name "$1" '.[] | select(.name == $name) | .id'
}

# Before the first reconciliation: production's hand-made skyforms scope, with the attributes and
# mapper config the Admin Console writes (included in the token scope, shown on the consent
# screen, lightweight and introspection flags set).
stage_login_audiences_hand_made() {
  CURRENT_STAGE='login client audiences: hand-made production scope'
  local skyforms_uuid
  [[ -z $(lca_client_uuid frontend-main) && -z $(lca_client_uuid frontend-arge) ]] \
    || fail 'the fixture realm must start without frontend-main and frontend-arge (the sandbox case)'
  skyforms_uuid=$(lca_client_uuid skyforms)
  [[ -n $skyforms_uuid ]] || fail 'the fixture realm lacks the skyforms client'
  LCA_HAND_MADE_SCOPE_UUID=$(kcadm create client-scopes -r "$V2_REALM" -i \
    -b "{\"name\":\"$LCA_SKYFORMS_SCOPE\",\"description\":\"\",\"protocol\":\"openid-connect\",\"attributes\":{\"include.in.token.scope\":\"true\",\"display.on.consent.screen\":\"true\",\"gui.order\":\"\",\"consent.screen.text\":\"\"}}")
  kcadm create "client-scopes/$LCA_HAND_MADE_SCOPE_UUID/protocol-mappers/models" -r "$V2_REALM" \
    -b '{"name":"forms-audience","protocol":"openid-connect","protocolMapper":"oidc-audience-mapper","consentRequired":false,"config":{"included.client.audience":"forms","id.token.claim":"false","access.token.claim":"true","lightweight.claim":"false","introspection.token.claim":"true"}}' >/dev/null
  LCA_HAND_MADE_MAPPER_UUID=$(kcadm get "client-scopes/$LCA_HAND_MADE_SCOPE_UUID/protocol-mappers/models" \
    -r "$V2_REALM" -c | jq -r '.[] | select(.name == "forms-audience") | .id')
  [[ -n $LCA_HAND_MADE_MAPPER_UUID ]] || fail 'the hand-made forms-audience mapper was not created'
  kcadm update "clients/$skyforms_uuid/default-client-scopes/$LCA_HAND_MADE_SCOPE_UUID" \
    -r "$V2_REALM" -n -b '{}' >/dev/null
}

# After the first reconciliation: the missing client is skipped, the hand-made scope is adopted
# (same scope and mapper ids, one scope of that name, attributes brought to the reconciled
# shape). Then the site's client appears and the skyforms scope drifts before the second pass.
stage_login_audiences_after_first_reconciliation() {
  CURRENT_STAGE='login client audiences: skip a missing client, adopt the hand-made scope'
  local log="$TEST_STATE_DIR/reconcile-first.log" skyforms_uuid scope mappers
  grep -Fq "[reconcile] WARNING: client frontend-main does not exist in realm $V2_REALM; skipped client scope $LCA_FRONTEND_MAIN_SCOPE, skycms-audience and its token narrowing" "$log" \
    || fail 'the first reconciliation did not report skipping the missing frontend-main client'
  [[ -z $(lca_scope_uuids skycms-audience) ]] \
    || fail 'the reconciler created skycms-audience although no site client exists'
  grep -Fq '[reconcile] client skynotify (no full scope): updated (fullScopeAllowed)' "$log" \
    || fail 'the first reconciliation did not narrow the skynotify client'
  grep -Fq '[reconcile] client scope skynotify-api-audience: created' "$log" \
    || fail 'the first reconciliation did not make the SkyNotify audience scope'
  grep -Fq '[reconcile] client scope skynotify-core-audience: created' "$log" \
    || fail 'the first reconciliation did not make the SkyNotify core audience scope'
  grep -Fq "[reconcile] client scope $LCA_SKYFORMS_CORE_SCOPE: created" "$log" \
    || fail 'the first reconciliation did not make the skyforms core audience scope'
  grep -Fq "[reconcile] client scope $LCA_SKYAPP_CORE_SCOPE: created" "$log" \
    || fail 'the first reconciliation did not make the skyapp core audience scope'
  [[ -z $(lca_scope_uuids "$LCA_FRONTEND_MAIN_SCOPE") ]] \
    || fail 'the reconciler created a scope for a client that does not exist'
  grep -Fq "[reconcile] WARNING: client frontend-arge does not exist in realm $V2_REALM; skipped client scope $LCA_FRONTEND_ARGE_SCOPE, skycms-audience and its token narrowing" "$log" \
    || fail 'the first reconciliation did not report skipping the missing frontend-arge client'
  [[ -z $(lca_scope_uuids "$LCA_FRONTEND_ARGE_SCOPE") ]] \
    || fail 'the reconciler created the frontend-arge scope for a client that does not exist'
  [[ $(lca_scope_uuids "$LCA_SKYFORMS_SCOPE") == "$LCA_HAND_MADE_SCOPE_UUID" ]] \
    || fail 'the hand-made skyforms scope was not adopted in place (recreated or duplicated)'
  if grep -Fq "client scope $LCA_SKYFORMS_SCOPE: created" "$log"; then
    fail 'the reconciler reported creating the hand-made skyforms scope'
  fi
  scope=$(kcadm get "client-scopes/$LCA_HAND_MADE_SCOPE_UUID" -r "$V2_REALM" -c)
  json_assert "$scope" \
    '.protocol == "openid-connect" and .attributes["include.in.token.scope"] == "false" and .attributes["display.on.consent.screen"] == "false"' \
    'the adopted skyforms scope attributes were not brought to the reconciled shape'
  mappers=$(kcadm get "client-scopes/$LCA_HAND_MADE_SCOPE_UUID/protocol-mappers/models" -r "$V2_REALM" -c)
  json_assert "$mappers" 'length == 1 and .[0].id == $id and .[0].name == "forms-audience"' \
    'the hand-made forms-audience mapper was not kept in place' --arg id "$LCA_HAND_MADE_MAPPER_UUID"
  skyforms_uuid=$(lca_client_uuid skyforms)
  json_assert "$(kcadm get "clients/$skyforms_uuid/default-client-scopes" -r "$V2_REALM" -c)" \
    '[.[] | select(.name == $name)] | length == 1' \
    'the adopted scope is not a default scope of skyforms exactly once' --arg name "$LCA_SKYFORMS_SCOPE"

  # The sites' login clients, signing in the way the harness can drive: public, authorization
  # code with S256 PKCE (the audience scope does not depend on the client's authentication).
  kcadm create clients -r "$V2_REALM" \
    -s clientId=frontend-main -s 'name=SKY LAB site (fixture)' -s enabled=true \
    -s protocol=openid-connect -s publicClient=true -s standardFlowEnabled=true \
    -s directAccessGrantsEnabled=false -s rootUrl=https://yildizskylab.com \
    -s "redirectUris=[\"$LCA_FRONTEND_MAIN_REDIRECT\"]" \
    -s 'attributes."pkce.code.challenge.method"=S256' >/dev/null
  kcadm create clients -r "$V2_REALM" \
    -s clientId=frontend-arge -s 'name=SKY LAB arge (fixture)' -s enabled=true \
    -s protocol=openid-connect -s publicClient=true -s standardFlowEnabled=true \
    -s directAccessGrantsEnabled=false -s rootUrl=https://arge.yildizskylab.com \
    -s "redirectUris=[\"$LCA_FRONTEND_ARGE_REDIRECT\"]" \
    -s 'attributes."pkce.code.challenge.method"=S256' >/dev/null

  # Drift on the adopted scope: moved among the optional scopes (the token would carry forms
  # only when asked for), the audience added to the ID token, a foreign mapper.
  kcadm delete "clients/$skyforms_uuid/default-client-scopes/$LCA_HAND_MADE_SCOPE_UUID" \
    -r "$V2_REALM" >/dev/null
  kcadm update "clients/$skyforms_uuid/optional-client-scopes/$LCA_HAND_MADE_SCOPE_UUID" \
    -r "$V2_REALM" -n -b '{}' >/dev/null
  kcadm update "client-scopes/$LCA_HAND_MADE_SCOPE_UUID/protocol-mappers/models/$LCA_HAND_MADE_MAPPER_UUID" \
    -r "$V2_REALM" -s 'config."id.token.claim"=true' >/dev/null
  kcadm create "client-scopes/$LCA_HAND_MADE_SCOPE_UUID/protocol-mappers/models" -r "$V2_REALM" \
    -b '{"name":"unexpected-forms-mapper","protocol":"openid-connect","protocolMapper":"oidc-audience-mapper","config":{"included.custom.audience":"unexpected","access.token.claim":"true"}}' >/dev/null
}

# Authorization code with PKCE and Keycloak's own login form, like v2_login_account_center but
# without PAR; leaves the access token in LCA_ACCESS_TOKEN, both token payloads in
# LCA_ACCESS_PAYLOAD and LCA_ID_PAYLOAD and the refresh token's lifetime in LCA_REFRESH_EXPIRES_IN.
# A public client and the audience fixture person unless the optional arguments name a client
# secret, another person, the requested scope and "Remember me" (on; off by default).
lca_login() {
  local client_id=$1 redirect_uri=$2 client_secret=${3:-} username=${4:-$LCA_USER}
  local password=${5:-$LCA_PASSWORD} scope=${6:-openid} remember=${7:-off}
  local verifier challenge page login_action status location code response token
  local client_auth=() remember_form=()
  local cookies="$TEST_STATE_DIR/lca-$client_id.cookies" headers="$TEST_STATE_DIR/lca-$client_id.headers"
  [[ -z $client_secret ]] || client_auth=(--user "$client_id:$client_secret")
  [[ $remember != on ]] || remember_form=(--data-urlencode rememberMe=on)
  # A fresh browser every time: a leftover Keycloak session cookie would skip the login form.
  rm -f "$cookies"
  verifier="lca-$client_id-verifier-0123456789abcdefghijklmnopqrstuvwxyz"
  challenge=$(printf '%s' "$verifier" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  page=$(curl --fail --silent --show-error --location \
    --cookie-jar "$cookies" --cookie "$cookies" \
    --get \
    --data-urlencode "client_id=$client_id" \
    --data-urlencode response_type=code \
    --data-urlencode "scope=$scope" \
    --data-urlencode "redirect_uri=$redirect_uri" \
    --data-urlencode "code_challenge=$challenge" \
    --data-urlencode code_challenge_method=S256 \
    --data-urlencode "state=lca-$client_id" \
    --data-urlencode "nonce=lca-$client_id-nonce" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/auth")
  login_action=$(grep -Eo '"loginAction"[[:space:]]*:[[:space:]]*"[^"]*"' <<<"$page" \
    | head -n 1 | sed -E 's/^"loginAction"[[:space:]]*:[[:space:]]*//' | jq -r . || true)
  [[ -n $login_action ]] || fail "$client_id login: the login page exposed no login action"
  status=$(curl --silent --show-error \
    --output /dev/null \
    --dump-header "$headers" \
    --write-out '%{http_code}' \
    --cookie-jar "$cookies" --cookie "$cookies" \
    --data-urlencode "username=$username" \
    --data-urlencode "password=$password" \
    --data-urlencode credentialId= \
    ${remember_form[@]+"${remember_form[@]}"} \
    "$login_action")
  [[ $status == 302 ]] || fail "$client_id login: credential submission did not redirect (HTTP $status)"
  location=$(awk '
    tolower($1) == "location:" {
      sub(/^[^:]*:[[:space:]]*/, "")
      sub(/\r$/, "")
      print
    }
  ' "$headers")
  code=$(sed -n 's/.*[?&]code=\([^&]*\).*/\1/p' <<<"$location")
  [[ -n $code ]] || fail "$client_id login: the authorization redirect lacks a code"
  response=$(curl --fail --silent --show-error \
    ${client_auth[@]+"${client_auth[@]}"} \
    --data-urlencode grant_type=authorization_code \
    --data-urlencode "client_id=$client_id" \
    --data-urlencode "code=$code" \
    --data-urlencode "redirect_uri=$redirect_uri" \
    --data-urlencode "code_verifier=$verifier" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/token")
  LCA_ACCESS_TOKEN=$(jq -r .access_token <<<"$response")
  [[ -n $LCA_ACCESS_TOKEN && $LCA_ACCESS_TOKEN != null ]] || fail "$client_id login: no access token was issued"
  LCA_ACCESS_PAYLOAD=$(v2_jwt_payload "$LCA_ACCESS_TOKEN")
  LCA_REFRESH_EXPIRES_IN=$(jq -r .refresh_expires_in <<<"$response")
  LCA_REFRESH_TOKEN=$(jq -r '.refresh_token // empty' <<<"$response")
  token=$(jq -r .id_token <<<"$response")
  [[ -n $token && $token != null ]] || fail "$client_id login: no ID token was issued"
  LCA_ID_PAYLOAD=$(v2_jwt_payload "$token")
}

# One login client after the second reconciliation: the reconciled scope, its one mapper, the
# default attachment, then a real login of a person without any role of the API.
lca_assert_client() {
  local client_id=$1 scope_name=$2 mapper_name=$3 audience=$4 redirect_uri=$5
  local client_uuid scope_uuid scope mappers
  client_uuid=$(lca_client_uuid "$client_id")
  scope_uuid=$(lca_scope_uuids "$scope_name")
  [[ -n $scope_uuid && $scope_uuid != *$'\n'* ]] || fail "client scope $scope_name is missing or duplicated"
  scope=$(kcadm get "client-scopes/$scope_uuid" -r "$V2_REALM" -c)
  json_assert "$scope" '.protocol == "openid-connect" and .attributes["include.in.token.scope"] == "false"' \
    "client scope $scope_name differs"
  mappers=$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c)
  json_assert "$mappers" \
    'length == 1 and .[0].name == $name and .[0].protocolMapper == "oidc-audience-mapper" and .[0].config["included.client.audience"] == $aud and .[0].config["access.token.claim"] == "true" and .[0].config["id.token.claim"] == "false" and .[0].config["introspection.token.claim"] == "true"' \
    "the mapper of $scope_name differs or a foreign mapper remains" --arg name "$mapper_name" --arg aud "$audience"
  json_assert "$(kcadm get "clients/$client_uuid/default-client-scopes" -r "$V2_REALM" -c)" \
    '[.[] | select(.id == $id)] | length == 1' \
    "$scope_name is not a default scope of $client_id" --arg id "$scope_uuid"
  json_assert "$(kcadm get "clients/$client_uuid/optional-client-scopes" -r "$V2_REALM" -c)" \
    '[.[] | select(.id == $id)] | length == 0' \
    "$scope_name is still an optional scope of $client_id" --arg id "$scope_uuid"

  lca_login "$client_id" "$redirect_uri"
  json_assert "$LCA_ACCESS_PAYLOAD" \
    '.azp == $client and ((.aud | if type == "array" then . else [.] end) | index($aud)) != null' \
    "the $client_id access token lacks aud $audience" --arg client "$client_id" --arg aud "$audience"
  # The person holds no role of the API: the audience comes from the scope, not audience-resolve.
  json_assert "$LCA_ACCESS_PAYLOAD" '(.resource_access // {}) | has($aud) | not' \
    "the audience fixture person unexpectedly holds a role of $audience" --arg aud "$audience"
  json_assert "$LCA_ID_PAYLOAD" \
    '((.aud | if type == "array" then . else [.] end) | index($aud)) == null' \
    "the $client_id ID token carries aud $audience" --arg aud "$audience"
}

# skyforms' groups scope: one Group Membership mapper (full path, access token and introspection,
# not the ID token or userinfo), a default scope of skyforms, and a real login of a person in
# /UYELER/YK whose access token carries the full path once.
lca_assert_skyforms_groups() {
  local client_uuid scope_uuid mappers
  client_uuid=$(lca_client_uuid skyforms)
  scope_uuid=$(lca_scope_uuids "$LCA_SKYFORMS_GROUPS_SCOPE")
  [[ -n $scope_uuid && $scope_uuid != *$'\n'* ]] || fail "client scope $LCA_SKYFORMS_GROUPS_SCOPE is missing or duplicated"
  mappers=$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c)
  json_assert "$mappers" \
    'length == 1 and .[0].name == "groups" and .[0].protocolMapper == "oidc-group-membership-mapper" and .[0].config["claim.name"] == "groups" and .[0].config["full.path"] == "true" and .[0].config["access.token.claim"] == "true" and .[0].config["id.token.claim"] == "false" and .[0].config["userinfo.token.claim"] == "false" and .[0].config["introspection.token.claim"] == "true"' \
    "the mapper of $LCA_SKYFORMS_GROUPS_SCOPE differs or a foreign mapper remains"
  json_assert "$(kcadm get "clients/$client_uuid/default-client-scopes" -r "$V2_REALM" -c)" \
    '[.[] | select(.id == $id)] | length == 1' \
    "$LCA_SKYFORMS_GROUPS_SCOPE is not a default scope of skyforms" --arg id "$scope_uuid"
  lca_login skyforms "$LCA_SKYFORMS_REDIRECT" '' "$AP_USER" "$AP_PASSWORD" 'openid email profile'
  json_assert "$LCA_ACCESS_PAYLOAD" \
    '(.groups | type) == "array" and (.groups | index("/UYELER/YK")) != null and (.groups | length) == (.groups | unique | length) and all(.groups[]; startswith("/"))' \
    'the skyforms access token lacks the full-path groups of the person (or repeats one)'
  json_assert "$LCA_ID_PAYLOAD" 'has("groups") | not' 'the skyforms ID token carries groups'
}

# Keycloak 26.8 puts a client into aud only while that client exists and is enabled (upgrading guide
# 26.8.0, "Disabled clients are no longer added to the token audience"): an audience mapper naming a
# missing client adds nothing. In production the APIs forms and skycms are clients; in this run
# core-erasure-client.sh makes them later, after it proves its refusal while they are missing. So the
# stage below gives each missing one a bearer-only stand-in (no secret, flow, role or mapper) for its
# token assertions and deletes it again before it ends; LCA_STAND_INS lists the ones it made.
LCA_STAND_INS=()
lca_make_api_stand_ins() {
  local client_id
  for client_id in forms skycms; do
    [[ -z $(lca_client_uuid "$client_id") ]] || continue
    kcadm create clients -r "$V2_REALM" -s "clientId=$client_id" -s "name=$client_id (audience stand-in)" \
      -s protocol=openid-connect -s publicClient=false -s bearerOnly=true -s standardFlowEnabled=false \
      -s directAccessGrantsEnabled=false >/dev/null
    LCA_STAND_INS+=("$client_id")
  done
}

lca_delete_api_stand_ins() {
  local client_id
  for client_id in ${LCA_STAND_INS[@]+"${LCA_STAND_INS[@]}"}; do
    kcadm delete "clients/$(lca_client_uuid "$client_id")" -r "$V2_REALM" >/dev/null
  done
  LCA_STAND_INS=()
}

stage_login_audiences_after_second_reconciliation() {
  CURRENT_STAGE='login client audiences: reconciled scopes and tokens'
  local log="$TEST_STATE_DIR/reconcile-second.log"
  grep -Fq "[reconcile] client scope $LCA_FRONTEND_MAIN_SCOPE: created" "$log" \
    || fail 'the second reconciliation did not create the scope of the new frontend-main client'
  grep -Fq "[reconcile] client scope $LCA_FRONTEND_ARGE_SCOPE: created" "$log" \
    || fail 'the second reconciliation did not create the scope of the new frontend-arge client'
  grep -Eq "^\[reconcile\] protocol mappers of scope $LCA_HAND_MADE_SCOPE_UUID: updated \(.*~forms-audience" "$log" \
    || fail 'the second reconciliation did not repair the drifted forms-audience mapper'
  grep -Fq "[reconcile] client skyforms: detached optional scope $LCA_SKYFORMS_SCOPE" "$log" \
    || fail 'the second reconciliation did not take the skyforms scope out of the optional scopes'
  [[ $(lca_scope_uuids "$LCA_SKYFORMS_SCOPE") == "$LCA_HAND_MADE_SCOPE_UUID" ]] \
    || fail 'repairing the skyforms scope replaced it instead of repairing it in place'
  lca_make_api_stand_ins
  lca_assert_client skyforms "$LCA_SKYFORMS_SCOPE" forms-audience forms "$LCA_SKYFORMS_REDIRECT"
  lca_assert_client skyforms "$LCA_SKYFORMS_CORE_SCOPE" core-audience core "$LCA_SKYFORMS_REDIRECT"
  lca_assert_client skyapp "$LCA_SKYAPP_CORE_SCOPE" core-audience core "$LCA_SKYAPP_REDIRECT"
  lca_assert_skyforms_groups
  lca_assert_client frontend-main "$LCA_FRONTEND_MAIN_SCOPE" core-audience core "$LCA_FRONTEND_MAIN_REDIRECT"
  lca_assert_client frontend-arge "$LCA_FRONTEND_ARGE_SCOPE" core-audience core "$LCA_FRONTEND_ARGE_REDIRECT"

  # The narrowed login clients (reconcile_login_clients): the admin panel's fixture person holds
  # roles of core, admin and skynotify and the group /UYELER/YK.
  local client redirect
  grep -Fq '[reconcile] client scope skycms-audience: created' "$log" \
    || fail 'the second reconciliation did not make the shared skycms-audience scope'
  for client in frontend-main frontend-arge; do
    grep -Fq "[reconcile] client $client (no full scope): updated (fullScopeAllowed)" "$log" \
      || fail "the second reconciliation did not narrow the new $client client"
    redirect=$LCA_FRONTEND_MAIN_REDIRECT
    [[ $client == frontend-main ]] || redirect=$LCA_FRONTEND_ARGE_REDIRECT
    lca_login "$client" "$redirect" '' "$AP_USER" "$AP_PASSWORD" 'openid email profile'
    json_assert "$LCA_ACCESS_PAYLOAD" \
      '((.aud | if type == "array" then . else [.] end) | sort) == ["core", "skycms"] and (has("realm_access") | not) and ((.resource_access // {}) | length) == 0' \
      "the $client token is not narrowed to aud core and skycms without other clients' or realm roles"
  done
  lca_login skynotify "$LCA_SKYNOTIFY_REDIRECT" '' "$AP_USER" "$AP_PASSWORD" 'openid email profile'
  json_assert "$LCA_ACCESS_PAYLOAD" \
    '((.aud | if type == "array" then . else [.] end) | sort) == ["core", "skynotify"] and .resource_access == {"skynotify": {"roles": ["skynotify:access"]}} and (has("realm_access") | not) and (has("groups") | not)' \
    'the skynotify token is not narrowed to aud skynotify and core (GET /v1/users/me/shell) and its own roles without groups'
  json_assert "$LCA_ID_PAYLOAD" '((.aud | if type == "array" then . else [.] end) | index("core")) == null' \
    'the skynotify ID token names core'

  # The in-app inbox (iletisim-servisi 04 and 08): a person's sky-app access token names skynotify beside
  # account-center (skynotify-api-audience, a default scope of skyapp), carries no client_id (SkyNotify's person
  # endpoints refuse a token with one: 403 auth.person_required), and the ID token does not name skynotify. The
  # audience fixture person holds no skynotify role: the audience comes from the scope, not audience-resolve.
  lca_login skyapp "$LCA_SKYAPP_REDIRECT"
  json_assert "$LCA_ACCESS_PAYLOAD" \
    '.azp == "skyapp" and ((.aud | if type == "array" then . else [.] end) | (index("skynotify") != null and index("account-center") != null)) and (has("client_id") | not)' \
    'the skyapp access token does not name skynotify and account-center, or carries client_id'
  json_assert "$LCA_ID_PAYLOAD" '((.aud | if type == "array" then . else [.] end) | index("skynotify")) == null' \
    'the skyapp ID token names skynotify'
  # Another login client's person token does not get it: frontend-main's is exactly core and skycms (above),
  # and with the audience fixture person (no skynotify role) neither does skyforms'.
  lca_login skyforms "$LCA_SKYFORMS_REDIRECT"
  json_assert "$LCA_ACCESS_PAYLOAD" '((.aud | if type == "array" then . else [.] end) | index("skynotify")) == null' \
    'the skyforms access token names skynotify'
  lca_delete_api_stand_ins
}

# Part of v2_state_snapshot: what the no-op reconciliation must leave byte for byte.
lca_state_snapshot() {
  local client_id scope_name client_uuid scope_uuid
  for client_id in skyforms skyapp frontend-main frontend-arge skynotify; do
    client_uuid=$(lca_client_uuid "$client_id")
    # Keycloak lists a client's scopes in hash-map order; compare them as sets.
    kcadm get "clients/$client_uuid/default-client-scopes" -r "$V2_REALM" -c | jq -c 'sort_by(.id)'
    kcadm get "clients/$client_uuid/optional-client-scopes" -r "$V2_REALM" -c | jq -c 'sort_by(.id)'
  done
  for client_id in frontend-main frontend-arge skynotify; do
    client_uuid=$(lca_client_uuid "$client_id")
    kcadm get "clients/$client_uuid" -r "$V2_REALM" -c
    kcadm get "clients/$client_uuid/scope-mappings" -r "$V2_REALM" -c | jq -c '{realmMappings: ((.realmMappings // []) | sort_by(.id)), clientMappings: ((.clientMappings // {}) | map_values(.mappings | sort_by(.id)))}'
    kcadm get "clients/$client_uuid/protocol-mappers/models" -r "$V2_REALM" -c | jq -c 'sort_by(.id)'
  done
  for scope_name in "$LCA_SKYFORMS_SCOPE" "$LCA_SKYFORMS_GROUPS_SCOPE" "$LCA_SKYFORMS_CORE_SCOPE" "$LCA_SKYAPP_CORE_SCOPE" "$LCA_FRONTEND_MAIN_SCOPE" "$LCA_FRONTEND_ARGE_SCOPE" skycms-audience skynotify-api-audience; do
    scope_uuid=$(lca_scope_uuids "$scope_name")
    kcadm get "client-scopes/$scope_uuid" -r "$V2_REALM" -c
    kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c
  done
}
