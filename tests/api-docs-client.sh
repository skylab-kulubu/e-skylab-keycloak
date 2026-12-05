# shellcheck shell=bash
# Sourced by run-integration.sh; uses its kcadm, fail, json_assert, v2_jwt_payload, V2_REALM,
# COMPOSE, ADMIN_CONFIG and TEST_STATE_DIR, lca_client_uuid, lca_scope_uuids, lca_login, LCA_USER,
# LCA_PASSWORD, LCA_ACCESS_TOKEN, LCA_ACCESS_PAYLOAD and LCA_ID_PAYLOAD from login-client-audiences.sh,
# AP_USER, AP_PASSWORD and ap_effective_roles from admin-panel-client.sh, SR_APPROVE_ROLE from
# skynotify-roles.sh, and csr_newest_event, csr_events_since and csr_expect_lines from
# core-service-roles.sh.
#
# api-docs, the public login client of the API reference page (e-skylab ADR 0102 decision 9; runbook
# §39; reconcile_api_docs_client):
#   - the first reconciliation (the reconciler identity) makes it public with the authorization code
#     flow alone and PKCE S256 required (no implicit flow, no password grant, no service account, no
#     device grant, no CIBA, no token exchange, no front-channel logout, no consent), the page's root
#     as the only redirect URI and post-logout redirect URI, its origin as the only web origin, no
#     full scope and every role of core and skynotify in its role scope (nothing else), its own
#     default scopes api-docs-api-audience (aud core and skynotify) and api-docs-groups (the group
#     overage mapper, threshold 30), basic, roles, profile and email among its default scopes, and
#     neither offline_access nor another scope writing groups (microprofile-jwt) attached; no token
#     lifespan of its own;
#   - a role made on SkyNotify outside the reconciler reaches its role scope with the next run;
#   - a real login (authorization code, PKCE, no client secret) of the YK member gives azp api-docs,
#     aud exactly core and skynotify, resource_access exactly the person's effective core and
#     SkyNotify roles (not SkyMail's or Forms' they also hold), their full group paths, no
#     realm_access, and no groups in the ID token; a person without a role of either API still gets
#     both audiences and no role;
#   - Keycloak refuses what the client must not do: an authorization request without PKCE, another
#     redirect URI, the implicit flow, the scope offline_access, the password grant, client
#     credentials and the device grant;
#   - a person in 30 group paths holding YK's roles gets a token of at most 4096 bytes (ADR 0058) with
#     all 30 paths; in a 31st path the token carries the overage marker (_claim_names.groups) and no
#     groups claim, which core resolves from Keycloak (ADR-0059);
#   - the api-docs operator step (the sandbox path) makes the client from nothing: its dry run writes
#     nothing and names the client it would make, its real run makes it without a WARNING, a second
#     run changes nothing (no admin event) and its dry run withholds nothing.
# The jq programs name jq variables, not shell ones:
# shellcheck disable=SC2016

AD_CLIENT=api-docs
AD_NAME='API belge sayfası'
AD_ORIGIN=https://api.yildizskylab.com
AD_REDIRECT=https://api.yildizskylab.com/
AD_SCOPE=api-docs-api-audience
AD_GROUPS_SCOPE=api-docs-groups
AD_APIS='["core","skynotify"]'
AD_ROLE_SCOPE_LABEL="role scope mappings of $AD_CLIENT (every role of core, skynotify)"
# ADR 0058: 4 KiB, the bound a token was measured against when the admin panel's 3.3 KB token broke.
AD_TOKEN_LIMIT=4096
# The overage threshold (ADR-0059): the most group paths a token carries.
AD_GROUP_LIMIT=30
AD_SIZE_USER=api-docs-size-fixture
AD_SIZE_PASSWORD=api-docs-size-fixture-password-change-me
AD_SIZE_ROOT=APIDOCS-BOYUT
AD_ENDPOINT=''

# The api-docs step alone with the harness administrator's kcadm session (the operator path, as in the
# sandbox realm). Arguments are extra `exec` options (environment).
ad_operator() {
  "${COMPOSE[@]}" exec -T \
    -e "KEYCLOAK_REALM=$V2_REALM" \
    -e "KEYCLOAK_RECONCILE_KCADM_CONFIG=$ADMIN_CONFIG" \
    -e KEYCLOAK_RECONCILE_ONLY=api-docs \
    "$@" \
    keycloak /opt/keycloak/config/reconcile-account-center.sh 2>&1
}

ad_single_scope_uuid() {
  local uuid
  uuid=$(lca_scope_uuids "$1")
  [[ -n $uuid && $uuid != *$'\n'* ]] || fail "client scope $1 is missing or duplicated"
  printf '%s\n' "$uuid"
}

# The client's contract (the first reconciliation's and the api-docs step's). LATER, a JSON object of
# role name lists by client (default {}), names the roles a stage made by hand after the reconciliation
# being checked: they are not in the role scope until the next run.
ad_assert_client() {
  local later=${1:-'{}'} uuid mapped api every scope_uuid
  uuid=$(lca_client_uuid "$AD_CLIENT")
  [[ -n $uuid ]] || fail "the client $AD_CLIENT does not exist"
  json_assert "$(kcadm get "clients/$uuid" -r "$V2_REALM" -c)" \
    '.enabled == true and .name == $name and .publicClient == true and .bearerOnly == false
     and .standardFlowEnabled == true and .implicitFlowEnabled == false and .directAccessGrantsEnabled == false
     and .serviceAccountsEnabled == false and (.authorizationServicesEnabled // false) == false
     and .consentRequired == false and .frontchannelLogout == false and .fullScopeAllowed == false
     and .rootUrl == $o and .baseUrl == $r and .redirectUris == [$r] and .webOrigins == [$o]
     and .attributes["pkce.code.challenge.method"] == "S256" and .attributes["post.logout.redirect.uris"] == $r
     and .attributes["oauth2.device.authorization.grant.enabled"] == "false"
     and .attributes["oidc.ciba.grant.enabled"] == "false"
     and .attributes["standard.token.exchange.enabled"] == "false"
     and ([.attributes | to_entries[] | select((.key | test("lifespan|idle")) and (.value // "") != "")] | length) == 0' \
    "the client $AD_CLIENT is not the public PKCE client of $AD_REDIRECT (flags, addresses or a token lifespan of its own)" \
    --arg name "$AD_NAME" --arg o "$AD_ORIGIN" --arg r "$AD_REDIRECT"
  mapped=$(kcadm get "clients/$uuid/scope-mappings" -r "$V2_REALM" -c)
  json_assert "$mapped" '((.realmMappings // []) | length) == 0 and ((.clientMappings // {}) | keys) == $apis' \
    "the role scope of $AD_CLIENT holds a realm role or another client's roles" --argjson apis "$AD_APIS"
  for api in core skynotify; do
    every=$(kcadm get "clients/$(lca_client_uuid "$api")/roles" -r "$V2_REALM" -c \
      | jq -c --arg a "$api" --argjson later "$later" '[.[].name] - ($later[$a] // []) | sort')
    json_assert "$mapped" '([.clientMappings[$a].mappings[].name] | sort) == $every' \
      "the role scope of $AD_CLIENT does not hold exactly every role of $api" --arg a "$api" --argjson every "$every"
  done
  scope_uuid=$(ad_single_scope_uuid "$AD_SCOPE")
  json_assert "$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c)" \
    'length == 2 and ([.[] | select(.protocolMapper == "oidc-audience-mapper" and .config["access.token.claim"] == "true"
       and .config["id.token.claim"] == "false" and .config["introspection.token.claim"] == "true")
       | .config["included.client.audience"]] | sort) == $apis' \
    "the client scope $AD_SCOPE does not carry exactly the core and skynotify Audience mappers" --argjson apis "$AD_APIS"
  scope_uuid=$(ad_single_scope_uuid "$AD_GROUPS_SCOPE")
  json_assert "$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c)" \
    'length == 1 and .[0].protocolMapper == "sky-group-overage-mapper" and .[0].config["claim.name"] == "groups"
     and .[0].config["full.path"] == "true" and .[0].config["overage.threshold"] == "30"
     and .[0].config["access.token.claim"] == "true" and .[0].config["id.token.claim"] == "false"
     and .[0].config["userinfo.token.claim"] == "false" and .[0].config["introspection.token.claim"] == "true"' \
    "the client scope $AD_GROUPS_SCOPE does not carry exactly the group overage mapper (threshold 30, full paths, access token)"
  json_assert "$(kcadm get "clients/$uuid/default-client-scopes" -r "$V2_REALM" -c)" \
    '[.[].name] as $n | all(["basic", "roles", "profile", "email", $s, $g][]; . as $w | $n | index($w) != null) and ($n | index("offline_access") == null)' \
    "the default scopes of $AD_CLIENT lack basic, roles, profile, email, $AD_SCOPE or $AD_GROUPS_SCOPE, or hold offline_access" \
    --arg s "$AD_SCOPE" --arg g "$AD_GROUPS_SCOPE"
  json_assert "$(kcadm get "clients/$uuid/optional-client-scopes" -r "$V2_REALM" -c)" \
    '[.[].name] | (index("offline_access") == null and index("microprofile-jwt") == null and index($s) == null and index($g) == null)' \
    "the optional scopes of $AD_CLIENT hold offline_access, microprofile-jwt (groups) or one of its own scopes" \
    --arg s "$AD_SCOPE" --arg g "$AD_GROUPS_SCOPE"
  json_assert "$(kcadm get "clients/$uuid/protocol-mappers/models" -r "$V2_REALM" -c 2>/dev/null || printf '[]')" \
    '[.[] | select(.protocolMapper == "oidc-group-membership-mapper" or (.config["claim.name"] // "") == "groups")] | length == 0' \
    "the client $AD_CLIENT has a mapper of its own writing groups"
}

# ad_authorize QUERY...: one authorization request of api-docs (curl --data-urlencode arguments, no
# redirect followed); leaves the status in AD_STATUS and the Location header in AD_LOCATION.
AD_STATUS=''
AD_LOCATION=''
ad_authorize() {
  local headers="$TEST_STATE_DIR/api-docs-authorize.headers" argument arguments=()
  for argument in "$@"; do
    arguments+=(--data-urlencode "$argument")
  done
  AD_STATUS=$(curl --silent --show-error --get --output /dev/null --dump-header "$headers" --write-out '%{http_code}' \
    --data-urlencode "client_id=$AD_CLIENT" "${arguments[@]}" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/auth")
  AD_LOCATION=$(awk 'tolower($1) == "location:" { sub(/^[^:]*:[[:space:]]*/, ""); sub(/\r$/, ""); print }' "$headers")
}

# ad_refused WHAT ERROR: the last ad_authorize was refused: Keycloak's error page (400), or a redirect
# back to the page carrying ERROR; never a login page.
ad_refused() {
  [[ $AD_STATUS == 400 && -z $AD_LOCATION ]] && return 0
  [[ $AD_STATUS == 302 && $AD_LOCATION == "$AD_REDIRECT"* && $AD_LOCATION == *"error=$2"* ]] && return 0
  fail "$1 was not refused (HTTP $AD_STATUS, location ${AD_LOCATION:-none}; expected 400 or a redirect with error=$2)"
}

# ad_token_error FORM...: the "error" of a token endpoint answer to api-docs (no client secret).
ad_token_error() {
  local argument arguments=()
  for argument in "$@"; do
    arguments+=(--data-urlencode "$argument")
  done
  curl --silent --show-error --data-urlencode "client_id=$AD_CLIENT" "${arguments[@]}" "$AD_ENDPOINT" | jq -r '.error // empty'
}

stage_api_docs_after_first_reconciliation() {
  CURRENT_STAGE='API docs: the public api-docs client made by the first reconciliation'
  local log="$TEST_STATE_DIR/reconcile-first.log" line
  for line in \
    "[reconcile] client $AD_CLIENT: created" \
    "[reconcile] client $AD_CLIENT ($AD_REDIRECT): updated (" \
    "[reconcile] client scope $AD_SCOPE: created" \
    "[reconcile] client scope $AD_GROUPS_SCOPE: created" \
    "[reconcile] groups claim of $AD_CLIENT (only $AD_GROUPS_SCOPE): " \
    "[reconcile] $AD_ROLE_SCOPE_LABEL: updated (+core/" \
    "[reconcile] default client scopes of $AD_CLIENT (basic roles profile email): " \
    "[reconcile] client scopes of $AD_CLIENT without offline_access: "; do
    grep -Fq -- "$line" "$log" || { grep -F "$AD_CLIENT" "$log" >&2 || true; fail "the first reconciliation did not log: $line"; }
  done
  # stage_v2_after_first_reconciliation makes skynotify:mails:send by hand after the first run (the
  # mailer script's second pass); stage_api_docs_tokens shows such a role entering with the next run.
  ad_assert_client '{"skynotify":["skynotify:mails:send"]}'
}

# Roles group, after the core-roles operator runs seeded core's, SkyNotify's and SkyMail's roles to YK
# (stage_skymail_roles_seeded_by_operator) and stage_skynotify_roles_seeded_by_operator made
# SR_APPROVE_ROLE by hand.
stage_api_docs_tokens() {
  CURRENT_STAGE='API docs: a role made on SkyNotify outside the reconciler enters the role scope with the next run'
  local output user_id core skynotify groups size root_id paths path n
  AD_ENDPOINT="http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/token"
  output=$(ad_operator) || { printf '%s\n' "$output" >&2; fail 'the api-docs step failed'; }
  csr_expect_lines "$output" 'the api-docs step after a new SkyNotify role' \
    "[reconcile] $AD_ROLE_SCOPE_LABEL: updated (" \
    "+skynotify/$SR_APPROVE_ROLE" \
    'API docs client is reconciled.'
  ad_assert_client

  CURRENT_STAGE='API docs: the YK member'"'"'s token carries their own core and SkyNotify roles and group paths alone'
  lca_login "$AD_CLIENT" "$AD_REDIRECT" '' "$AP_USER" "$AP_PASSWORD" openid
  user_id=$(kcadm get users -r "$V2_REALM" -q "username=$AP_USER" -q exact=true -c | jq -r '.[0].id')
  core=$(ap_effective_roles "$user_id" core)
  skynotify=$(ap_effective_roles "$user_id" skynotify)
  groups=$(kcadm get "users/$user_id/groups" -r "$V2_REALM" -c | jq -c '[.[].path] | sort')
  json_assert "$core" 'length > 0' "the YK member holds no core role (the operator seeding did not run)"
  json_assert "$skynotify" 'length > 0' "the YK member holds no skynotify role (the operator seeding did not run)"
  json_assert "$LCA_ACCESS_PAYLOAD" \
    '.azp == $c and .typ == "Bearer" and ((.aud // []) | if type == "array" then . else [.] end | sort) == $apis
     and ((.resource_access // {}) | keys) == $apis
     and ((.resource_access.core.roles // []) | sort) == $core and ((.resource_access.skynotify.roles // []) | sort) == $skynotify
     and ((.groups // []) | sort) == $groups and (has("realm_access") | not) and (has("_claim_names") | not)' \
    "the YK member's api-docs token is not aud core and skynotify with exactly their own core and SkyNotify roles and group paths" \
    --arg c "$AD_CLIENT" --argjson apis "$AD_APIS" --argjson core "$core" --argjson skynotify "$skynotify" --argjson groups "$groups"
  json_assert "$LCA_ID_PAYLOAD" 'has("groups") | not' 'the api-docs ID token carries groups'
  json_assert "$(ap_effective_roles "$user_id" skymail)" 'length > 0' \
    'the YK member holds no skymail role, so the token proves nothing about other clients'"'"' roles'

  CURRENT_STAGE='API docs: a person without a role of either API gets both audiences and no role'
  user_id=$(kcadm get users -r "$V2_REALM" -q "username=$LCA_USER" -q exact=true -c | jq -r '.[0].id')
  json_assert "[$(ap_effective_roles "$user_id" core),$(ap_effective_roles "$user_id" skynotify)]" '. == [[], []]' \
    "$LCA_USER holds a core or skynotify role; the stage needs a person without one"
  lca_login "$AD_CLIENT" "$AD_REDIRECT" '' "$LCA_USER" "$LCA_PASSWORD" openid
  json_assert "$LCA_ACCESS_PAYLOAD" \
    '((.aud // []) | if type == "array" then . else [.] end | sort) == $apis and ((.resource_access // {}) | length) == 0 and (has("realm_access") | not)' \
    'a person without a core or SkyNotify role did not get aud core and skynotify alone, without roles' --argjson apis "$AD_APIS"

  CURRENT_STAGE='API docs: Keycloak refuses every other flow, address and scope'
  local challenge=api-docs-refusal-challenge-0123456789abcdefghijklmnopqrstu
  # The positive control: the same request with PKCE opens the login page.
  ad_authorize response_type=code scope=openid "redirect_uri=$AD_REDIRECT" state=api-docs-control \
    "code_challenge=$challenge" code_challenge_method=S256
  [[ $AD_STATUS == 200 || ($AD_STATUS == 302 && $AD_LOCATION != "$AD_REDIRECT"*) ]] \
    || fail "a valid authorization request of $AD_CLIENT did not open the login page (HTTP $AD_STATUS, location ${AD_LOCATION:-none})"
  ad_authorize response_type=code scope=openid "redirect_uri=$AD_REDIRECT" state=api-docs-no-pkce
  ad_refused 'an authorization request without PKCE' invalid_request
  ad_authorize response_type=code scope=openid "redirect_uri=${AD_REDIRECT}belge" state=api-docs-other-redirect \
    "code_challenge=$challenge" code_challenge_method=S256
  [[ $AD_STATUS == 400 && -z $AD_LOCATION ]] \
    || fail "an authorization request with another redirect URI was not refused (HTTP $AD_STATUS, location ${AD_LOCATION:-none})"
  ad_authorize response_type=code 'scope=openid offline_access' "redirect_uri=$AD_REDIRECT" state=api-docs-offline \
    "code_challenge=$challenge" code_challenge_method=S256
  ad_refused 'an authorization request for offline_access' invalid_scope
  ad_authorize response_type=token scope=openid "redirect_uri=$AD_REDIRECT" state=api-docs-implicit nonce=api-docs-implicit \
    "code_challenge=$challenge" code_challenge_method=S256
  ad_refused 'an implicit flow request' unauthorized_client
  [[ $(ad_token_error grant_type=password "username=$AP_USER" "password=$AP_PASSWORD" scope=openid) == unauthorized_client ]] \
    || fail 'the password grant was not refused with unauthorized_client'
  [[ $(ad_token_error grant_type=client_credentials) == unauthorized_client ]] \
    || fail 'client credentials were not refused with unauthorized_client'
  AD_ENDPOINT="http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/auth/device"
  [[ $(ad_token_error scope=openid) == unauthorized_client ]] \
    || fail 'the device grant was not refused with unauthorized_client'

  CURRENT_STAGE='API docs: a person in 30 group paths with YK'"'"'s roles gets a token within 4 KiB'
  # 29 team-like paths of production's length under one root, and /UYELER/YK (YK's core, SkyNotify,
  # SkyMail and Forms roles); a 30th team path for the overage step. Made one by one with the admin API,
  # as the other stages make their people (a partial import of the groups and a user created with its
  # groups and password answered unknown_error in CI run 47508633979).
  root_id=$(kcadm create groups -r "$V2_REALM" -i -s "name=$AD_SIZE_ROOT")
  [[ -n $root_id ]] || fail "the group $AD_SIZE_ROOT was not created"
  for n in $(seq -w 1 30); do
    kcadm create "groups/$root_id/children" -r "$V2_REALM" -s "name=EKIP-$n-LIDERLERI" >/dev/null
  done
  paths=$(jq -n -c --arg root "$AD_SIZE_ROOT" '[range(1; 30) | "/\($root)/EKIP-\(if . < 10 then "0" else "" end)\(.)-LIDERLERI"] + ["/UYELER/YK"]')
  user_id=$(kcadm create users -r "$V2_REALM" -i -s "username=$AD_SIZE_USER" -s enabled=true \
    -s "email=$AD_SIZE_USER@example.invalid" -s emailVerified=true -s firstName=Api -s lastName=Belge)
  [[ -n $user_id ]] || fail 'the 30-group person was not created'
  kcadm set-password -r "$V2_REALM" --userid "$user_id" --new-password "$AD_SIZE_PASSWORD" >/dev/null
  # A for loop, not "while read": kcadm runs docker exec, which would read the rest of the list.
  for path in $(jq -r '.[]' <<<"$paths"); do
    kcadm update "users/$user_id/groups/$(kcadm get "group-by-path$path" -r "$V2_REALM" -c | jq -r .id)" \
      -r "$V2_REALM" -n -b '{}' >/dev/null
  done
  groups=$(kcadm get "users/$user_id/groups" -r "$V2_REALM" -q max=100 -c | jq -c '[.[].path] | sort')
  json_assert "$groups" 'length == $n' "the size fixture person is not in $AD_GROUP_LIMIT groups: $groups" --argjson n "$AD_GROUP_LIMIT"
  lca_login "$AD_CLIENT" "$AD_REDIRECT" '' "$AD_SIZE_USER" "$AD_SIZE_PASSWORD" openid
  json_assert "$LCA_ACCESS_PAYLOAD" '((.groups // []) | sort) == $g and (has("_claim_names") | not)' \
    "the token of a person in $AD_GROUP_LIMIT groups does not carry every path" --argjson g "$groups"
  size=${#LCA_ACCESS_TOKEN}
  printf '    api-docs access token: %s bytes for %s group paths, %s core and %s SkyNotify role(s) (limit %s, ADR 0058)\n' \
    "$size" "$AD_GROUP_LIMIT" "$(jq '.resource_access.core.roles // [] | length' <<<"$LCA_ACCESS_PAYLOAD")" \
    "$(jq '.resource_access.skynotify.roles // [] | length' <<<"$LCA_ACCESS_PAYLOAD")" "$AD_TOKEN_LIMIT"
  ((size <= AD_TOKEN_LIMIT)) || fail "the api-docs token of a person in $AD_GROUP_LIMIT groups is $size bytes, over $AD_TOKEN_LIMIT (ADR 0058)"

  CURRENT_STAGE='API docs: in a 31st group path the token carries the overage marker instead of groups'
  root_id=$(kcadm get "group-by-path/$AD_SIZE_ROOT/EKIP-30-LIDERLERI" -r "$V2_REALM" -c | jq -r .id)
  kcadm update "users/$user_id/groups/$root_id" -r "$V2_REALM" -n -b '{}' >/dev/null
  lca_login "$AD_CLIENT" "$AD_REDIRECT" '' "$AD_SIZE_USER" "$AD_SIZE_PASSWORD" openid
  json_assert "$LCA_ACCESS_PAYLOAD" '(has("groups") | not) and (._claim_names.groups != null)' \
    'the token of a person in 31 groups does not carry the overage marker instead of the groups claim'
  printf '    api-docs access token: %s bytes for %s group paths (overage marker)\n' "${#LCA_ACCESS_TOKEN}" "$((AD_GROUP_LIMIT + 1))"
  kcadm delete "users/$user_id" -r "$V2_REALM" >/dev/null
  kcadm delete "groups/$(kcadm get "group-by-path/$AD_SIZE_ROOT" -r "$V2_REALM" -c | jq -r .id)" -r "$V2_REALM" >/dev/null
}

# Roles-noop group, before the no-op reconciliation (which then proves the full run leaves the
# client as the step made it).
stage_api_docs_operator_step() {
  CURRENT_STAGE='API docs: the api-docs operator step makes the client from nothing (the sandbox path)'
  local output before
  kcadm delete "clients/$(lca_client_uuid "$AD_CLIENT")" -r "$V2_REALM" >/dev/null
  before=$(csr_newest_event)
  output=$(ad_operator -e KEYCLOAK_RECONCILE_CHECK=true) || { printf '%s\n' "$output" >&2; fail 'the dry run of the api-docs step failed'; }
  csr_expect_lines "$output" 'the dry run of the api-docs step' \
    '[reconcile] CHECK: a dry run' \
    '[reconcile] would kcadm create clients (-s clientId=api-docs -s enabled=true -s protocol=openid-connect -s publicClient=true ' \
    "[reconcile] client $AD_CLIENT: created" \
    "[reconcile] client $AD_CLIENT ($AD_REDIRECT): updated (" \
    "[reconcile] $AD_ROLE_SCOPE_LABEL: updated (+core/" \
    'API docs client is checked; nothing was written ('
  [[ $(csr_events_since "$before") == 0 ]] || fail 'the dry run of the api-docs step wrote something'
  [[ -z $(lca_client_uuid "$AD_CLIENT") ]] || fail 'the dry run of the api-docs step made the client'
  output=$(ad_operator) || { printf '%s\n' "$output" >&2; fail 'the api-docs step failed'; }
  csr_expect_lines "$output" 'the api-docs step' \
    "[reconcile] client $AD_CLIENT: created" \
    "[reconcile] $AD_ROLE_SCOPE_LABEL: updated (+core/" \
    "[reconcile] client scopes of $AD_CLIENT without offline_access: updated (-optional:offline_access)" \
    'API docs client is reconciled.'
  ! grep -Fq WARNING <<<"$output" || { printf '%s\n' "$output" >&2; fail 'the api-docs step warned'; }
  ad_assert_client
  before=$(csr_newest_event)
  output=$(ad_operator) || { printf '%s\n' "$output" >&2; fail 'the second api-docs step failed'; }
  csr_expect_lines "$output" 'the second api-docs step' \
    "[reconcile] client $AD_CLIENT ($AD_REDIRECT): unchanged" \
    "[reconcile] $AD_ROLE_SCOPE_LABEL: unchanged" \
    "[reconcile] groups claim of $AD_CLIENT (only $AD_GROUPS_SCOPE): unchanged" \
    'API docs client is reconciled.'
  ! grep -E '^\[reconcile\] ' <<<"$output" | grep -Eq 'updated|created|attached|detached|pruned|WARNING|would' \
    || { printf '%s\n' "$output" >&2; fail 'the second api-docs step changed or reported something'; }
  [[ $(csr_events_since "$before") == 0 ]] || fail 'the second api-docs step wrote something'
  output=$(ad_operator -e KEYCLOAK_RECONCILE_CHECK=true) || { printf '%s\n' "$output" >&2; fail 'the dry run after the api-docs step failed'; }
  csr_expect_lines "$output" 'the dry run after the api-docs step' \
    'API docs client is checked; nothing was written (0 write(s) withheld).'
}
