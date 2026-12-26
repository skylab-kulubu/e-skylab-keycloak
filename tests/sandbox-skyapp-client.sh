#!/usr/bin/env bash
# Real-Keycloak contract for the reconciler's sandbox-skyapp step (reconcile_sandbox_skyapp_client in
# config/reconcile-account-center.sh): SkyApp's login client skyapp in the sandbox realm, for local
# development of the app's web build (flutter run on http://localhost:8080) against the sandbox.
# Stand-alone: starts the stock Keycloak image this repository builds on (the Dockerfile's
# KEYCLOAK_IMAGE) in dev mode with docker run --rm and no volume, copies config/ into it and runs the
# step alone with the harness's kcadm session (KEYCLOAK_RECONCILE_KCADM_CONFIG +
# KEYCLOAK_RECONCILE_ONLY=sandbox-skyapp), the way an operator runs it. Real tokens; the container is
# removed on exit (docker rm -fv).
#
# What it proves:
#   - the step is refused for e-skylab (production's realm name) before anything is read: exit 2,
#     and no skyapp client appears there; without an operator kcadm session it is refused too (the
#     sandbox realm has no reconciler identity);
#   - in e-skylab-sandbox its dry run writes nothing and names the client it would make;
#   - its real run makes skyapp public with the authorization code flow alone and PKCE S256
#     required (no front-channel logout), http://localhost:8080/ as the only redirect URI and post-logout redirect URI,
#     http://localhost:8080 as the only web origin, full scope (as production's skyapp), and the
#     default scopes skynotify-api-audience and skyapp-core-audience; the realm's offline_access stays
#     among its optional scopes. The sandbox has no account-center client, so skyapp-account-center-audience
#     is neither made nor given;
#   - a real login (authorization code, PKCE, no secret, scope with offline_access) returning to
#     http://localhost:8080/ gives azp skyapp, aud core and skynotify (no account-center), and an offline
#     refresh token that refreshes; the token response carries Access-Control-Allow-Origin for
#     http://localhost:8080 and none for another origin;
#   - Keycloak refuses another redirect URI (production's web address among them), a request without
#     PKCE and the password grant;
#   - a second run changes nothing (no admin event); an address added by hand is taken out by the
#     next run;
#   - skyapp-account-center-audience as earlier runs left it (on skyapp, its mapper naming the missing
#     account-center): while another client still uses it, the run takes it off skyapp and keeps it
#     (WARNING naming that client); once no other client does, the dry run names its removal and writes
#     nothing, the run deletes it, and the next run is unchanged;
#   - a sandbox with an account-center client: skyapp gets the scope again and aud account-center.
# Environment: SANDBOX_SKYAPP_TEST_PORT (default 18098), SANDBOX_SKYAPP_TEST_MEMORY (default 1536m).
# The jq programs name jq variables, not shell ones:
# shellcheck disable=SC2016
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=kcadm-jvm.sh
source "$SCRIPT_DIR/kcadm-jvm.sh"
# shellcheck source=kcadm-rest.sh
source "$SCRIPT_DIR/kcadm-rest.sh"
REPOSITORY_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
IMAGE=$(sed -n 's/^ARG KEYCLOAK_IMAGE=//p' "$REPOSITORY_ROOT/Dockerfile")
PORT=${SANDBOX_SKYAPP_TEST_PORT:-18098}
MEMORY=${SANDBOX_SKYAPP_TEST_MEMORY:-1536m}
BASE_URL="http://127.0.0.1:$PORT"
REALM=e-skylab-sandbox
PRODUCTION_REALM=e-skylab
CLIENT=skyapp
ORIGIN=http://localhost:8080
CALLBACK=http://localhost:8080/
CONTAINER="sandbox-skyapp-test-$$"
ADMIN_PASSWORD=harness-admin-password
PERSON_PASSWORD=harness-person-password
PERSON=skyapp-yerel
KCADM_CONFIG=/tmp/harness-kcadm.config
CURRENT_STAGE=startup

fail() {
  printf 'sandbox-skyapp failure during %s: %s\n' "$CURRENT_STAGE" "$1" >&2
  exit 1
}
cleanup() {
  kcadm_rest_cleanup
  docker rm -fv "$CONTAINER" >/dev/null 2>&1 || true
}
trap 'status=$?; trap - EXIT; cleanup; exit "$status"' EXIT
on_error() {
  local status=$?
  printf 'sandbox-skyapp command failed during %s (line %s)\n' "$CURRENT_STAGE" "$1" >&2
  exit "$status"
}
trap 'on_error "$LINENO"' ERR

# kcadm "get" reads go to Admin REST from the host (tests/kcadm-rest.sh); writes stay on kcadm.
kcadm_rest_setup "$BASE_URL" "$ADMIN_PASSWORD"

kcadm() {
  local command=$1
  shift
  if kcadm_rest_handles "$command" "$@"; then
    kcadm_rest_get "$@"
    return
  fi
  kcadm_call "$CONTAINER" "$command" --config "$KCADM_CONFIG" "$@" \
    2> >(grep -v -e '^Created new ' -e '^$' >&2 || true)
}

# step REALM [ENV...]: the sandbox-skyapp step alone with the harness's kcadm session (the operator
# path). Prints the output; returns the reconciler's status.
step() {
  local realm=$1
  shift
  docker exec -e KEYCLOAK_ADMIN_URL=http://localhost:8080 -e "KEYCLOAK_REALM=$realm" \
    -e "KEYCLOAK_RECONCILE_KCADM_CONFIG=$KCADM_CONFIG" -e KEYCLOAK_RECONCILE_ONLY=sandbox-skyapp \
    "$@" "$CONTAINER" bash /tmp/config/reconcile-account-center.sh 2>&1
}
# step_expecting STATUS REALM [ENV...]: step for a run that must exit STATUS; prints the output.
step_expecting() {
  local wanted=$1 output status=0
  shift
  trap - ERR
  output=$(step "$@") || status=$?
  trap 'on_error "$LINENO"' ERR
  [[ $status == "$wanted" ]] || { printf '%s\n' "$output" >&2; fail "the step did not exit $wanted (exit $status)"; }
  printf '%s\n' "$output"
}

expect_line() {
  grep -Fq -- "$2" <<<"$1" || { printf '%s\n' "$1" >&2; fail "$3: $2"; }
}
reject_line() {
  if grep -Fq -- "$2" <<<"$1"; then printf '%s\n' "$1" >&2; fail "$3: $2"; fi
}
json_assert() {
  local json=$1 expression=$2 message=$3
  shift 3
  jq -e "$@" "$expression" <<<"$json" >/dev/null || { printf '%s\n' "$json" >&2; fail "$message"; }
}
client_uuid() { # client_uuid CLIENT [REALM]
  kcadm get clients -r "${2:-$REALM}" -q "clientId=$1" | jq -r --arg id "$1" '.[] | select(.clientId == $id) | .id'
}
account_center_scope() {
  kcadm get client-scopes -r "$REALM" | jq -r '.[] | select(.name == "skyapp-account-center-audience") | .id'
}
newest_admin_event() {
  kcadm get admin-events -r "$REALM" -q max=1 | jq -r '.[0].time // 0'
}
jwt_payload() {
  local segment
  segment=$(cut -d. -f2 <<<"$1" | tr '_-' '/+')
  case $(( ${#segment} % 4 )) in 2) segment+='==' ;; 3) segment+='=' ;; esac
  base64 -d <<<"$segment"
}
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# authorize_status CALLBACK [PKCE]: the HTTP status of the authorization endpoint for skyapp and that
# redirect URI (200: the login form; 400: refused). PKCE=no leaves the code challenge out.
authorize_status() {
  local pkce=()
  if [[ ${2:-yes} == yes ]]; then
    pkce=(--data-urlencode "code_challenge=$(openssl rand -hex 32 | openssl dgst -sha256 -binary | b64url)"
      --data-urlencode code_challenge_method=S256)
  fi
  curl -sS -o /dev/null -w '%{http_code}' -G "$BASE_URL/realms/$REALM/protocol/openid-connect/auth" \
    --data-urlencode "client_id=$CLIENT" --data-urlencode response_type=code \
    --data-urlencode 'scope=openid profile email offline_access' --data-urlencode "redirect_uri=$1" \
    --data-urlencode state=harness-state "${pkce[@]}"
}

# login: the token response of a real browser login through Keycloak's own form, as the app's web
# build asks for it (authorization code, PKCE S256, scope openid profile email offline_access, no
# secret). The token request carries Origin: http://localhost:8080; its response headers go to the file
# LOGIN_HEADERS, which the caller makes (login runs in a command substitution, a subshell).
LOGIN_HEADERS=''
login() {
  local jar page action headers location code verifier challenge
  verifier=$(openssl rand -hex 32)
  challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | b64url)
  jar=$(mktemp "${TMPDIR:-/tmp}/sandbox-skyapp-jar.XXXXXX")
  page=$(curl -fsS -c "$jar" -b "$jar" -G "$BASE_URL/realms/$REALM/protocol/openid-connect/auth" \
    --data-urlencode "client_id=$CLIENT" --data-urlencode response_type=code \
    --data-urlencode 'scope=openid profile email offline_access' --data-urlencode "redirect_uri=$CALLBACK" \
    --data-urlencode state=harness-state --data-urlencode "code_challenge=$challenge" \
    --data-urlencode code_challenge_method=S256)
  action=$(sed -n 's/.*id="kc-form-login"[^>]*action="\([^"]*\)".*/\1/p' <<<"$page" | head -n 1 | sed 's/&amp;/\&/g')
  [[ -n $action ]] || { rm -f "$jar"; fail "no login form on $CLIENT"; }
  headers=$(curl -sS -c "$jar" -b "$jar" -o /dev/null -D - \
    --data-urlencode "username=$PERSON" --data-urlencode "password=$PERSON_PASSWORD" "$action")
  rm -f "$jar"
  location=$(tr -d '\r' <<<"$headers" | sed -n 's/^[Ll]ocation: //p' | head -n 1)
  [[ $location == "$CALLBACK?"* ]] || fail "the login did not return to $CALLBACK ($location)"
  code=$(sed -n 's/.*[?&]code=\([^&]*\).*/\1/p' <<<"$location")
  [[ -n $code ]] || fail 'no authorization code'
  curl -fsS -D "$LOGIN_HEADERS" -H "Origin: $ORIGIN" "$BASE_URL/realms/$REALM/protocol/openid-connect/token" \
    --data-urlencode grant_type=authorization_code --data-urlencode "code=$code" \
    --data-urlencode "redirect_uri=$CALLBACK" --data-urlencode "client_id=$CLIENT" \
    --data-urlencode "code_verifier=$verifier"
}
# allow_origin ORIGIN REFRESH_TOKEN: the Access-Control-Allow-Origin of a refresh sent from ORIGIN.
allow_origin() {
  curl -sS -o /dev/null -D - -H "Origin: $1" "$BASE_URL/realms/$REALM/protocol/openid-connect/token" \
    --data-urlencode grant_type=refresh_token --data-urlencode "client_id=$CLIENT" --data-urlencode "refresh_token=$2" \
    | tr -d '\r' | sed -n 's/^[Aa]ccess-[Cc]ontrol-[Aa]llow-[Oo]rigin: //p'
}

# assert_client: the contract of skyapp in the sandbox realm.
assert_client() {
  local uuid
  uuid=$(client_uuid "$CLIENT")
  [[ -n $uuid ]] || fail "the client $CLIENT does not exist"
  json_assert "$(kcadm get "clients/$uuid" -r "$REALM" -c)" \
    '.enabled == true and .publicClient == true and .bearerOnly == false
     and .standardFlowEnabled == true and .implicitFlowEnabled == false and .directAccessGrantsEnabled == false
     and .serviceAccountsEnabled == false and (.authorizationServicesEnabled // false) == false
     and .consentRequired == false and .frontchannelLogout == false and .fullScopeAllowed == true
     and .rootUrl == $o and .baseUrl == $r and .redirectUris == [$r] and .webOrigins == [$o]
     and .attributes["pkce.code.challenge.method"] == "S256" and .attributes["post.logout.redirect.uris"] == $r
     and .attributes["oauth2.device.authorization.grant.enabled"] == "false"
     and .attributes["oidc.ciba.grant.enabled"] == "false"
     and .attributes["standard.token.exchange.enabled"] == "false"' \
    "the client $CLIENT is not the public PKCE client of $CALLBACK" --arg o "$ORIGIN" --arg r "$CALLBACK"
  json_assert "$(kcadm get "clients/$uuid/default-client-scopes" -r "$REALM" -c)" \
    '[.[].name] as $n | all(["skynotify-api-audience", "skyapp-core-audience"][]; . as $w | $n | index($w) != null)
     and ($n | index("skyapp-account-center-audience") == null)' \
    "the default scopes of $CLIENT lack an audience scope or name account-center"
  [[ -z $(account_center_scope) ]] || fail 'the realm has the client scope skyapp-account-center-audience'
  json_assert "$(kcadm get "clients/$uuid/optional-client-scopes" -r "$REALM" -c)" \
    '[.[].name] | index("offline_access") != null' "offline_access is not among the optional scopes of $CLIENT"
}

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='Keycloak start'
[[ -n $IMAGE ]] || fail 'Dockerfile has no ARG KEYCLOAK_IMAGE'
for tool in jq curl openssl; do command -v "$tool" >/dev/null || fail "$tool is required"; done
docker run --rm -d --name "$CONTAINER" --memory "$MEMORY" -p "127.0.0.1:$PORT:8080" \
  -e KC_OPTS="$KCADM_JVM_STANDALONE_OPTS" -e KEYCLOAK_RECONCILE_SESSION=required \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PASSWORD" \
  "$IMAGE" start-dev >/dev/null
for _ in $(seq 1 90); do
  curl -fsS "$BASE_URL/realms/master" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "$BASE_URL/realms/master" >/dev/null || fail "Keycloak did not start ($IMAGE)"
docker exec "$CONTAINER" /opt/keycloak/bin/kcadm.sh config credentials --config "$KCADM_CONFIG" \
  --server http://localhost:8080 --realm master --user admin --password "$ADMIN_PASSWORD" >/dev/null 2>&1 \
  || fail 'kcadm login failed'
kcadm_jvm_dump "$CONTAINER" "$KCADM_CONFIG"
kcadm_resident_start "$CONTAINER"
docker cp "$REPOSITORY_ROOT/config/." "$CONTAINER:/tmp/config" >/dev/null

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='fixture realms'
for realm in "$REALM" "$PRODUCTION_REALM"; do
  kcadm create realms -s realm="$realm" -s enabled=true -s adminEventsEnabled=true >/dev/null
done
# The APIs whose audience skyapp's token names (resource clients, no login); the sandbox has no
# account-center (the last stage adds it).
for api in core skynotify; do
  kcadm create clients -r "$REALM" -s "clientId=$api" -s publicClient=false -s standardFlowEnabled=false >/dev/null
done
person_uuid=$(kcadm create users -r "$REALM" -i -s "username=$PERSON" -s enabled=true \
  -s "email=$PERSON@example.invalid" -s emailVerified=true -s firstName=Harness -s lastName=Yerel)
kcadm set-password -r "$REALM" --userid "$person_uuid" --new-password "$PERSON_PASSWORD" >/dev/null

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='production realm refused'
output=$(step_expecting 2 "$PRODUCTION_REALM")
expect_line "$output" "KEYCLOAK_RECONCILE_ONLY=sandbox-skyapp is refused for $PRODUCTION_REALM" 'the step ran outside the sandbox realm'
expect_line "$output" 'nothing was read or changed' 'the refusal does not say that nothing was touched'
[[ -z $(client_uuid "$CLIENT" "$PRODUCTION_REALM") ]] || fail "the step made $CLIENT in $PRODUCTION_REALM"
output=$(step_expecting 2 "$PRODUCTION_REALM" -e KEYCLOAK_RECONCILE_CHECK=true)
expect_line "$output" "is refused for $PRODUCTION_REALM" 'the dry run ran outside the sandbox realm'

CURRENT_STAGE='operator session required'
status=0
output=$(docker exec -e KEYCLOAK_ADMIN_URL=http://localhost:8080 -e "KEYCLOAK_REALM=$REALM" \
  -e KEYCLOAK_RECONCILE_ONLY=sandbox-skyapp "$CONTAINER" bash /tmp/config/reconcile-account-center.sh 2>&1) || status=$?
[[ $status == 2 ]] || { printf '%s\n' "$output" >&2; fail "the step without an operator session exited $status, not 2"; }
expect_line "$output" 'is an operator step: set KEYCLOAK_RECONCILE_KCADM_CONFIG' 'the step ran without an operator session'
[[ -z $(client_uuid "$CLIENT") ]] || fail "the step made $CLIENT without an operator session"

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='dry run'
output=$(step_expecting 0 "$REALM" -e KEYCLOAK_RECONCILE_CHECK=true)
expect_line "$output" 'would kcadm create clients' 'the dry run does not name the client it would make'
expect_line "$output" 'SkyApp local development client is checked; nothing was written' 'the dry run did not end as one'
[[ -z $(client_uuid "$CLIENT") ]] || fail "the dry run made $CLIENT"

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='first run'
output=$(step_expecting 0 "$REALM")
expect_line "$output" "client $CLIENT: created" 'the step did not make the client'
expect_line "$output" 'SkyApp local development client is reconciled.' 'the step did not end as reconciled'
reject_line "$output" 'WARNING' 'the first run warned'
assert_client

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='login from localhost'
LOGIN_HEADERS=$(mktemp "${TMPDIR:-/tmp}/sandbox-skyapp-headers.XXXXXX")
response=$(login)
access=$(jwt_payload "$(jq -r .access_token <<<"$response")")
json_assert "$access" '.azp == "skyapp" and ((.aud // []) | if type == "array" then . else [.] end
    | (index("core") != null and index("skynotify") != null and index("account-center") == null))' \
  'the access token lacks azp skyapp or aud core and skynotify, or names account-center'
json_assert "$(jwt_payload "$(jq -r .refresh_token <<<"$response")")" '.typ == "Offline"' \
  'the app asked for offline_access but got no offline refresh token'
acao=$(tr -d '\r' <"$LOGIN_HEADERS" | sed -n 's/^[Aa]ccess-[Cc]ontrol-[Aa]llow-[Oo]rigin: //p')
rm -f "$LOGIN_HEADERS"
[[ $acao == "$ORIGIN" ]] || fail "the token response allows origin '$acao', not $ORIGIN"
refresh_token=$(jq -r .refresh_token <<<"$response")
[[ $(allow_origin "$ORIGIN" "$refresh_token") == "$ORIGIN" ]] || fail "a refresh from $ORIGIN is not allowed"
[[ -z $(allow_origin https://evil.example "$refresh_token") ]] || fail 'a refresh from another origin is allowed'

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='refused requests'
[[ $(authorize_status "$CALLBACK") == 200 ]] || fail "the login form does not open for $CALLBACK"
for other in https://app.yildizskylab.com/ http://localhost:8081/ http://127.0.0.1:8080/ "$ORIGIN/elsewhere"; do
  [[ $(authorize_status "$other") == 400 ]] || fail "Keycloak accepts the redirect URI $other"
done
status=$(authorize_status "$CALLBACK" no)
# Without PKCE Keycloak answers with the error page (400) or redirects back with an error.
[[ $status == 400 || $status == 302 ]] || fail "an authorization request without PKCE got HTTP $status"
if [[ $status == 302 ]]; then
  location=$(curl -sS -o /dev/null -D - -G "$BASE_URL/realms/$REALM/protocol/openid-connect/auth" \
    --data-urlencode "client_id=$CLIENT" --data-urlencode response_type=code --data-urlencode scope=openid \
    --data-urlencode "redirect_uri=$CALLBACK" | tr -d '\r' | sed -n 's/^[Ll]ocation: //p')
  [[ $location == *error=* ]] || fail "an authorization request without PKCE was not refused ($location)"
fi
password_status=$(curl -sS -o /dev/null -w '%{http_code}' "$BASE_URL/realms/$REALM/protocol/openid-connect/token" \
  --data-urlencode grant_type=password --data-urlencode "client_id=$CLIENT" \
  --data-urlencode "username=$PERSON" --data-urlencode "password=$PERSON_PASSWORD")
[[ $password_status == 400 || $password_status == 401 ]] || fail "the password grant got HTTP $password_status"

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='second run'
before=$(newest_admin_event)
sleep 1
output=$(step_expecting 0 "$REALM")
reject_line "$output" 'created' 'the second run made something'
reject_line "$output" 'updated' 'the second run changed something'
json_assert "$(kcadm get admin-events -r "$REALM" -q max=1000)" '[.[] | select(.time > $t)] | length == 0' \
  'the second run wrote (an admin event after the first run)' --argjson t "$before"

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='drift put back'
uuid=$(client_uuid "$CLIENT")
kcadm update "clients/$uuid" -r "$REALM" -s 'redirectUris=["http://localhost:8080/","https://app.yildizskylab.com/*"]' \
  -s 'webOrigins=["*"]' >/dev/null
output=$(step_expecting 0 "$REALM")
expect_line "$output" "client $CLIENT ($ORIGIN/, local development): updated" 'the step did not put the addresses back'
assert_client

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='account-center audience left by earlier runs'
# As earlier runs of the step left the sandbox: the scope with its mapper to account-center, a default
# scope of skyapp; another client (core, optional) uses it too.
scope_id=$(kcadm create client-scopes -r "$REALM" -i -s name=skyapp-account-center-audience -s protocol=openid-connect)
kcadm create "client-scopes/$scope_id/protocol-mappers/models" -r "$REALM" -f - >/dev/null \
  <<<"$(jq -c '.[0]' "$REPOSITORY_ROOT/config/skyapp-account-center-audience-mappers.json")"
kcadm update "clients/$uuid/default-client-scopes/$scope_id" -r "$REALM" -n -b '{}' >/dev/null
core_uuid=$(client_uuid core)
kcadm update "clients/$core_uuid/optional-client-scopes/$scope_id" -r "$REALM" -n -b '{}' >/dev/null
output=$(step_expecting 0 "$REALM")
expect_line "$output" 'client scopes of skyapp without skyapp-account-center-audience: updated (-default:skyapp-account-center-audience)' \
  'the step did not take the scope off skyapp'
expect_line "$output" "WARNING: client scope skyapp-account-center-audience names account-center, which is not in realm $REALM, but is still used by: core; kept" \
  'the step did not name the other client that uses the scope'
[[ $(account_center_scope) == "$scope_id" ]] || fail 'the step deleted a scope another client uses'
kcadm delete "clients/$core_uuid/optional-client-scopes/$scope_id" -r "$REALM" >/dev/null
kcadm update "clients/$uuid/default-client-scopes/$scope_id" -r "$REALM" -n -b '{}' >/dev/null
before=$(newest_admin_event)
sleep 1
output=$(step_expecting 0 "$REALM" -e KEYCLOAK_RECONCILE_CHECK=true)
expect_line "$output" "would kcadm delete clients/$uuid/default-client-scopes/$scope_id" 'the dry run does not name the scope taken off skyapp'
expect_line "$output" "would kcadm delete client-scopes/$scope_id" 'the dry run does not name the scope it would delete'
expect_line "$output" 'nothing was written (2 write(s) withheld)' 'the dry run withheld other writes than the two'
json_assert "$(kcadm get admin-events -r "$REALM" -q max=1000)" '[.[] | select(.time > $t)] | length == 0' \
  'the dry run wrote' --argjson t "$before"
output=$(step_expecting 0 "$REALM")
expect_line "$output" 'client scope skyapp-account-center-audience: updated (deleted; the realm has no account-center client and no other client uses it)' \
  'the step did not delete the unused scope'
reject_line "$output" 'WARNING' 'the clean-up warned'
assert_client
output=$(step_expecting 0 "$REALM")
reject_line "$output" 'updated' 'the run after the clean-up changed something'
expect_line "$output" 'client scope skyapp-account-center-audience: unchanged (absent; the realm has no account-center client)' \
  'the run after the clean-up did not find the scope gone'

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='a sandbox with an Account Center'
kcadm create clients -r "$REALM" -s clientId=account-center -s publicClient=false -s standardFlowEnabled=false >/dev/null
output=$(step_expecting 0 "$REALM")
expect_line "$output" 'client scope skyapp-account-center-audience: created' 'the step did not make the scope for an account-center client'
json_assert "$(kcadm get "clients/$uuid/default-client-scopes" -r "$REALM" -c)" \
  '[.[].name] | index("skyapp-account-center-audience") != null' 'skyapp did not get the account-center audience scope'
LOGIN_HEADERS=$(mktemp "${TMPDIR:-/tmp}/sandbox-skyapp-headers.XXXXXX")
response=$(login)
rm -f "$LOGIN_HEADERS"
json_assert "$(jwt_payload "$(jq -r .access_token <<<"$response")")" \
  '(.aud // []) | if type == "array" then . else [.] end | index("account-center") != null' \
  'the access token lacks aud account-center once the realm has that client'

printf 'sandbox-skyapp: all checks passed\n'
