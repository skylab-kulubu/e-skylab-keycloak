#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TEST_IMAGE=${KEYCLOAK_TEST_IMAGE:?set KEYCLOAK_TEST_IMAGE to the already-built candidate image}
COMPOSE_FILE="$SCRIPT_DIR/docker-compose.integration.yml"
COMPOSE=(docker compose -f "$COMPOSE_FILE")
# INTEGRATION_NODES=2 (.github/workflows/cluster.yml; group spi): two Keycloak nodes in one cluster
# behind a front that sends each request to the other node, then a start-first deploy
# (tests/node-handover.sh). The RabbitMQ provider contract of the group's end is one node's.
INTEGRATION_NODES=${INTEGRATION_NODES:-1}
case "$INTEGRATION_NODES/${INTEGRATION_GROUP:-all}" in
  1/*) FIRST_SERVICES=(postgres rabbitmq keycloak) ;;
  2/spi)
    COMPOSE+=(-f "$SCRIPT_DIR/docker-compose.cluster.yml")
    FIRST_SERVICES=(--scale keycloak=1 postgres rabbitmq keycloak front)
    ;;
  *) printf 'INTEGRATION_NODES must be 1, or 2 with INTEGRATION_GROUP=spi (got %s)\n' "$INTEGRATION_NODES" >&2; exit 2 ;;
esac
KCADM=("${COMPOSE[@]}" exec -T keycloak /opt/keycloak/bin/kcadm.sh)
ADMIN_CONFIG=/tmp/integration-kcadm.config

# INTEGRATION_GROUP runs one of the groups CI and the release run as parallel jobs
# (.github/workflows/ci.yml integration-group, release.yml keycloak-integration); the default, all,
# runs every stage in one Keycloak.
# Every group starts its own Keycloak with the fixture realm and runs the shared realm prefix
# (bootstrap, first reconciliation, drift, second reconciliation and their assertions); the stages
# after it are split as below. A group that runs later stages without an earlier group's stages
# first gets the state those stages leave (their writes, not their assertions), so it finds the
# realm as the full run does. The order inside a group is the order of the full run. The prefix
# ends with the mailer flag drift stage, which leaves the realm as it found it; only erasure runs it.
# So does the injected reconciler read failure before the second reconciliation; only roles runs it.
#   erasure         mailer flag drift, core-erasure client contract, legacy personal e-mail
#                   adoption, erasure event PII
#   roles           (core-erasure fixture) admin panel tokens, core resource roles, SkyNotify
#                   Privileged roles, group overage mapper
#   roles-noop      (core-erasure fixture, operator state without core's service roles) core
#                   service roles, exchange claims, no-op reconciliation, identity guardrails, the
#                   whole reconciliation's dry run
#   login           (core-erasure fixture, operator state) the reconciliation session's byte
#                   equality, its dry-run half; OIDC/PAR basics, K4 sign-in by e-mail, the K4
#                   reconciler's refusal and interrupted swap, re-authentication forwarded to
#                   Microsoft (PR #89)
#   login-rollback  (core-erasure fixture, operator state, the K4 person) the reconciliation
#                   session's byte equality, its real-run half; OIDC/PAR basics, the K4 and K4b
#                   reconciler rollback, forward again and no-op
#   spi             (core-erasure fixture, operator state) OIDC/PAR basics, web handoff, browser
#                   login and token contracts, Chromium, passkey cleanup, K5, K4b, Club e-mail,
#                   the sky-club-email provider, sky-account SPI, passkey ceremonies
# The session's byte equality is a roles-noop stage in the full run; its runs with a JVM per call
# take about 5.5 minutes each, so CI makes one half in each of the two shortest groups (balance:
# roles-noop took 23 of a full run's critical 27 minutes with them, login 9).
# Every group ends with the RabbitMQ provider contract (roles, the shortest, also with the provider's
# behaviour without a broker and with an outbox that takes no row). tests/check-fresh-runner.sh keeps this
# list and the CI matrix equal; release.yml reads its matrix from this line, and its package job
# requires a passed run of every group listed here.
INTEGRATION_GROUPS=(erasure roles roles-noop login login-rollback spi)
INTEGRATION_GROUP=${INTEGRATION_GROUP:-all}
if [[ $INTEGRATION_GROUP != all && " ${INTEGRATION_GROUPS[*]} " != *" $INTEGRATION_GROUP "* ]]; then
  printf 'INTEGRATION_GROUP must be all or one of: %s (got %s)\n' "${INTEGRATION_GROUPS[*]}" "$INTEGRATION_GROUP" >&2
  exit 2
fi

# group_runs GROUP...: true when the selected group is all or one of GROUP.
group_runs() {
  local group
  [[ $INTEGRATION_GROUP == all ]] && return 0
  for group in "$@"; do
    [[ $INTEGRATION_GROUP == "$group" ]] && return 0
  done
  return 1
}

TEST_STATE_DIR=$(mktemp -d)
# The second Keycloak of the login groups (start_session_parity_on_copy).
PARITY_CONTAINER=e-skylab-keycloak-integration-parity
PARITY_PID=''
CURRENT_STAGE=startup
export TEST_STATE_DIR

# Every stage change of this shell is logged with the time since start, so the CI log shows where
# a group spends its time (the basis of the split and its timeouts). Subshells stay silent:
# command substitutions capture their output (BASHPID tells them apart; bash 4 and later).
HARNESS_PID=${BASHPID:-}
HARNESS_STAGE_LOGGED=''
harness_stage_clock() {
  [[ $BASHPID == "$HARNESS_PID" && $CURRENT_STAGE != "$HARNESS_STAGE_LOGGED" ]] || return 0
  HARNESS_STAGE_LOGGED=$CURRENT_STAGE
  printf '[harness %s +%dm%02ds] %s\n' "$INTEGRATION_GROUP" $((SECONDS / 60)) $((SECONDS % 60)) "$CURRENT_STAGE" >&2
}
if [[ -n $HARNESS_PID ]]; then
  set -o functrace
  trap harness_stage_clock DEBUG
fi

cleanup() {
  [[ -z ${PARITY_PID:-} ]] || kill "$PARITY_PID" 2>/dev/null || true
  docker rm -f -v "$PARITY_CONTAINER" >/dev/null 2>&1 || true
  "${COMPOSE[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$TEST_STATE_DIR"
}
trap 'exit_code=$?; trap - EXIT; cleanup; exit "$exit_code"' EXIT

docker image inspect "$TEST_IMAGE" >/dev/null 2>&1 || {
  printf 'integration candidate image is not built locally: %s\n' "$TEST_IMAGE" >&2
  exit 1
}

trap 'status=$?; printf "integration command failed during %s (line %s)\n" "$CURRENT_STAGE" "$LINENO" >&2; exit "$status"' ERR

CURRENT_STAGE='SkyNotify sender secret mount setup'
# The skynotify sender validates its secret file when Keycloak starts, but the
# keycloak-mailer secret only exists once the operator script has run. The mount starts
# with a placeholder and the K5 stage writes the real secret into it; the provider reads
# the file on every token request, which is also how an operator rotates it.
skynotify_dir="$TEST_STATE_DIR/skynotify"
mkdir -p "$skynotify_dir"
chmod 0755 "$skynotify_dir"
printf 'placeholder-until-the-operator-script-runs\n' >"$skynotify_dir/client.secret"
chmod 0644 "$skynotify_dir/client.secret"

# kcadm's JVM options and AppCDS archive (tests/kcadm-jvm.sh): the keycloak service writes the
# archive into this directory once Keycloak is up (its user is not the runner's, hence 0777, as the
# state directory is the run's own); keycloak-config and keycloak-bootstrap mount it read-only.
# shellcheck source=kcadm-jvm.sh
source "$SCRIPT_DIR/kcadm-jvm.sh"
mkdir -p "$TEST_STATE_DIR/kcadm-cds"
chmod 0777 "$TEST_STATE_DIR/kcadm-cds"
KCADM_COMPOSE_KC_OPTS=$(kcadm_jvm_archive_options use)
export KCADM_COMPOSE_KC_OPTS

# INTEGRATION_PINS_CHECKED=1: ci.yml's integration jobs ran these two in the step before.
if [[ ${INTEGRATION_PINS_CHECKED:-} != 1 ]]; then
  "$SCRIPT_DIR/check-version-consistency.sh"
  "$SCRIPT_DIR/check-fresh-runner.sh"
fi
"$SCRIPT_DIR/check-production-preflight.sh"
"$SCRIPT_DIR/check-account-center-origin.sh"
"$SCRIPT_DIR/check-operator-login-prompts.sh"
"$SCRIPT_DIR/check-site-editor-grants-team.sh"

fail() {
  printf 'integration failure: %s\n' "$1" >&2
  exit 1
}

wait_for_url() {
  local url=$1
  local attempt
  for attempt in $(seq 1 90); do
    if curl --fail --silent --show-error "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  fail "timed out waiting for $url"
}

json_assert() {
  local json=$1
  local expression=$2
  local message=$3
  shift 3
  jq -e "$@" "$expression" <<<"$json" >/dev/null || fail "$message"
}

# The audience scopes of the skyforms and frontend-main login clients; stages called below.
# shellcheck source=login-client-audiences.sh
source "$SCRIPT_DIR/login-client-audiences.sh"
# The admin panel's narrowed token and Standard Token Exchange (ADR-0058); stages called below.
# shellcheck source=admin-panel-client.sh
source "$SCRIPT_DIR/admin-panel-client.sh"
# Group overage: the SPI's sky-group-overage-mapper (ADR-0059); stage called below.
# shellcheck source=group-overage-mapper.sh
source "$SCRIPT_DIR/group-overage-mapper.sh"
# core's per-resource client roles and their one-time seeding (ADR-0059); stages called below.
# shellcheck source=core-roles.sh
source "$SCRIPT_DIR/core-roles.sh"
# SkyNotify's Privileged role skynotify:system-mails:read, seeded by the same operator step; stages
# called below.
# shellcheck source=skynotify-roles.sh
source "$SCRIPT_DIR/skynotify-roles.sh"
# core's service roles (media:attach, ticket:forms, url:forms, users:read, consent:record) on the
# forms service account, SkyNotify's and core's service roles; stages called below.
# shellcheck source=core-service-roles.sh
source "$SCRIPT_DIR/core-service-roles.sh"
# SkyMail's login client, its Privileged roles, its service client and its operator step (e-skylab
# ADR 0100); stages called below.
# shellcheck source=skymail-client.sh
source "$SCRIPT_DIR/skymail-client.sh"
# The API reference page's public client api-docs (ADR 0102); stages called below.
# shellcheck source=api-docs-client.sh
source "$SCRIPT_DIR/api-docs-client.sh"
# Keycloak 26.8.2's Admin REST API audience (kc-admin-api) and its operator step admin-api after the
# upgrade; stage called below.
# shellcheck source=admin-api-audience.sh
source "$SCRIPT_DIR/admin-api-audience.sh"
# The realm's user and admin event retention (account erasure ticket 09); stages called below.
# shellcheck source=event-retention.sh
source "$SCRIPT_DIR/event-retention.sh"
# K4: sign-in by username, Primary, School or Personal e-mail and the password form swap;
# stages called below.
# shellcheck source=login-by-either-email.sh
source "$SCRIPT_DIR/login-by-either-email.sh"
# K4b: reset password by the same identifiers and the choose-user step swap; stages called below.
# shellcheck source=reset-by-either-email.sh
source "$SCRIPT_DIR/reset-by-either-email.sh"
# The Club e-mail (ortak-kutu 29): nobody edits it, it signs in, reset and identity; stage called below.
# shellcheck source=club-email-write.sh
source "$SCRIPT_DIR/club-email-write.sh"
# shellcheck source=club-email.sh
source "$SCRIPT_DIR/club-email.sh"
# shellcheck source=sky-club-email-contract.sh
source "$SCRIPT_DIR/sky-club-email-contract.sh"
# Two nodes and the deploy that replaces one with the other (INTEGRATION_NODES=2).
# shellcheck source=node-handover.sh
source "$SCRIPT_DIR/node-handover.sh"

# ---------------------------------------------------------------------------
# v2 identity reconcile stages (passkey relying party id, realm login and brute
# force settings, User Profile, account-center scope, keycloak-mailer client,
# no-op proof and legacy passkey cleanup). Each stage is one function so the
# assertions stay separable from the v1 contract above and below.
# ---------------------------------------------------------------------------
V2_REALM=e-skylab-test
V2_FIXTURE_USER_UUID=11111111-1111-4111-8111-111111111111
V2_SWITCH_ATTRIBUTE=skylab.passkeyRpIdSwitchedAt
V2_ISO_UTC='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
V2_SWITCHED_AT_FIRST=''
V2_ACCESS_TOKEN=''
V2_ACCESS_PAYLOAD=''
V2_ID_PAYLOAD=''
v2_cleanup_run_options=()

v2_client_uuid() {
  kcadm get clients -r "$V2_REALM" -q "clientId=$1" -c \
    | jq -r --arg id "$1" '.[] | select(.clientId == $id) | .id'
}

v2_scope_uuid() {
  kcadm get client-scopes -r "$V2_REALM" -c \
    | jq -r --arg name "$1" '.[] | select(.name == $name) | .id'
}

v2_role_body() {
  kcadm get "clients/$1/roles" -r "$V2_REALM" -c \
    | jq -c --arg name "$2" '[.[] | select(.name == $name) | {id, name}]'
}

v2_switch_attribute() {
  kcadm get "realms/$V2_REALM" -c | jq -r --arg key "$V2_SWITCH_ATTRIBUTE" '.attributes[$key] // ""'
}

v2_fixture_passkey_ids() {
  kcadm get "users/$V2_FIXTURE_USER_UUID/credentials" -r "$V2_REALM" -c \
    | jq -r '.[] | select(.type == "webauthn-passwordless") | .id' | sort
}

v2_jwt_payload() {
  local segment
  segment=$(cut -d. -f2 <<<"$1")
  case $((${#segment} % 4)) in
    2) segment="${segment}==" ;;
    3) segment="${segment}=" ;;
  esac
  tr '_-' '/+' <<<"$segment" | base64 --decode
}

# PAR, Keycloak's own login form and the code exchange with curl, the way the browser stage
# below does it; leaves the access token in V2_ACCESS_TOKEN, its payload in V2_ACCESS_PAYLOAD
# and the ID token payload in V2_ID_PAYLOAD. The person is account-fixture unless a fourth
# argument names another username.
v2_login_account_center() {
  local label=$1 password=$2 client_secret=$3 username=${4:-account-fixture}
  local verifier challenge par request_uri_query page login_action status location code response id_token
  local cookies="$TEST_STATE_DIR/v2-login-$label.cookies" headers="$TEST_STATE_DIR/v2-login-$label.headers"
  verifier="v2-$label-verifier-0123456789abcdefghijklmnopqrstuvwxyz"
  challenge=$(printf '%s' "$verifier" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  par=$(curl --fail --silent --show-error \
    --user "account-center:$client_secret" \
    --data-urlencode client_id=account-center \
    --data-urlencode response_type=code \
    --data-urlencode scope=openid \
    --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
    --data-urlencode "code_challenge=$challenge" \
    --data-urlencode code_challenge_method=S256 \
    --data-urlencode "state=v2-$label" \
    --data-urlencode "nonce=v2-$label-nonce" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/ext/par/request")
  request_uri_query=$(jq -r '.request_uri | @uri' <<<"$par")
  page=$(curl --fail --silent --show-error --location \
    --cookie-jar "$cookies" --cookie "$cookies" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/auth?client_id=account-center&request_uri=$request_uri_query")
  login_action=$(grep -Eo '"loginAction"[[:space:]]*:[[:space:]]*"[^"]*"' <<<"$page" \
    | head -n 1 | sed -E 's/^"loginAction"[[:space:]]*:[[:space:]]*//' | jq -r . || true)
  [[ -n $login_action ]] || fail "v2 login $label: the login page exposed no login action"
  status=$(curl --silent --show-error \
    --output /dev/null \
    --dump-header "$headers" \
    --write-out '%{http_code}' \
    --cookie-jar "$cookies" --cookie "$cookies" \
    --data-urlencode "username=$username" \
    --data-urlencode "password=$password" \
    --data-urlencode credentialId= \
    "$login_action")
  [[ $status == 302 ]] || fail "v2 login $label: credential submission did not redirect (HTTP $status)"
  location=$(awk '
    tolower($1) == "location:" {
      sub(/^[^:]*:[[:space:]]*/, "")
      sub(/\r$/, "")
      print
    }
  ' "$headers")
  code=$(sed -n 's/.*[?&]code=\([^&]*\).*/\1/p' <<<"$location")
  [[ -n $code ]] || fail "v2 login $label: the authorization redirect lacks a code"
  response=$(curl --fail --silent --show-error \
    --user "account-center:$client_secret" \
    --data-urlencode grant_type=authorization_code \
    --data-urlencode client_id=account-center \
    --data-urlencode "code=$code" \
    --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
    --data-urlencode "code_verifier=$verifier" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/token")
  V2_ACCESS_TOKEN=$(jq -r .access_token <<<"$response")
  [[ -n $V2_ACCESS_TOKEN && $V2_ACCESS_TOKEN != null ]] || fail "v2 login $label: no access token was issued"
  V2_ACCESS_PAYLOAD=$(v2_jwt_payload "$V2_ACCESS_TOKEN")
  id_token=$(jq -r .id_token <<<"$response")
  [[ -n $id_token && $id_token != null ]] || fail "v2 login $label: no ID token was issued"
  V2_ID_PAYLOAD=$(v2_jwt_payload "$id_token")
}

v2_admin_rest_status() {
  curl --silent --show-error \
    --output /dev/null \
    --write-out '%{http_code}' \
    -H "Authorization: Bearer $1" \
    "http://localhost:18080/admin/realms/$V2_REALM/$2"
}

v2_reconcile_log_must_be_quiet() {
  local log_file=$1
  grep -Fq 'Account Center Keycloak configuration is reconciled.' "$log_file" \
    || fail 'reconciliation did not report completion'
  # The reconciler identity has no user permissions, so the service-account roles of
  # keycloak-mailer and core-erasure are never readable from a reconcile run; those warnings
  # are the expected steady state.
  if grep -E '^\[reconcile\] ' "$log_file" \
    | grep -Ev 'unchanged|asserted|verified|WARNING: service-account roles of (keycloak-mailer|core-erasure) are not readable' >/dev/null; then
    grep -E '^\[reconcile\] ' "$log_file" \
      | grep -Ev 'unchanged|asserted|verified|WARNING: service-account roles of (keycloak-mailer|core-erasure) are not readable' >&2 || true
    fail 'a no-op reconciliation reported a change'
  fi
}

# The operator-run mailer provisioning script, non-interactive here because the fixture
# administrator password is known; the script accepts it only with SKY_HARNESS=1, in
# production kcadm prompts for it.
v2_create_mailer_client() {
  "${COMPOSE[@]}" run --rm --no-deps \
    -e KEYCLOAK_ADMIN_REALM=master \
    -e KEYCLOAK_MAILER_ADMIN_USERNAME=admin \
    -e KEYCLOAK_MAILER_ADMIN_PASSWORD=integration-admin-password \
    -e SKY_HARNESS=1 \
    --entrypoint /opt/keycloak/config/create-mailer-client.sh \
    keycloak-config "$@" 2>&1
}

# The legacy passkey cleanup, with the same harness-only password path. Extra compose run
# options (an injected kcadm, for example) come from v2_cleanup_run_options.
v2_cleanup_legacy_passkeys() {
  "${COMPOSE[@]}" run --rm --no-deps \
    -e KEYCLOAK_ADMIN_REALM=master \
    -e KEYCLOAK_CLEANUP_ADMIN_USERNAME=admin \
    -e KEYCLOAK_CLEANUP_ADMIN_PASSWORD=integration-admin-password \
    -e SKY_HARNESS=1 \
    ${v2_cleanup_run_options[@]+"${v2_cleanup_run_options[@]}"} \
    --entrypoint /opt/keycloak/config/cleanup-legacy-passkeys.sh \
    keycloak-config "$@" 2>&1
}

# The operator-run identity guardrails, with the same harness-only password path.
v2_identity_guardrails() {
  "${COMPOSE[@]}" run --rm --no-deps \
    -e KEYCLOAK_ADMIN_REALM=master \
    -e KEYCLOAK_GUARDRAILS_ADMIN_USERNAME=admin \
    -e KEYCLOAK_GUARDRAILS_ADMIN_PASSWORD=integration-admin-password \
    -e SKY_HARNESS=1 \
    --entrypoint /opt/keycloak/config/identity-guardrails.sh \
    keycloak-config "$@" 2>&1
}

# Runs after the first reconciliation. The reconciler must not create the
# keycloak-mailer client (it has no user permissions to assign its roles); it
# warns with the operator command instead. The harness then runs that script:
# dry run first, then apply. The fixture SkyNotify client lacks skynotify:mails:send
# (the role SkyNotify creates in M1), which the script must report without creating
# it; the harness creates the role afterwards so the second pass proves the
# assignment.
stage_v2_after_first_reconciliation() {
  CURRENT_STAGE='v2 relying party id switch record and mailer client provisioning by the operator script'
  local skynotify_uuid mailer_uuid service_user roles output
  # The fixture realm starts without a passwordless relying party id; the first run is the
  # switch production will see and must record its moment for the legacy passkey cleanup.
  grep -Fq "passkey relying party id switches from '(empty)' to 'localhost': realm attribute $V2_SWITCH_ATTRIBUTE=" \
    "$TEST_STATE_DIR/reconcile-first.log" \
    || fail 'first reconciliation did not report the relying party id switch'
  V2_SWITCHED_AT_FIRST=$(v2_switch_attribute)
  [[ $V2_SWITCHED_AT_FIRST =~ $V2_ISO_UTC ]] \
    || fail "realm attribute $V2_SWITCH_ATTRIBUTE was not recorded as an ISO-8601 UTC timestamp: '$V2_SWITCHED_AT_FIRST'"
  grep -Fq 'WARNING: client keycloak-mailer does not exist; run: docker compose -f docker-compose.yml run --rm --no-deps -it --entrypoint /opt/keycloak/config/create-mailer-client.sh keycloak-config --admin-user <admin> --apply' \
    "$TEST_STATE_DIR/reconcile-first.log" \
    || fail 'reconciler did not point at create-mailer-client.sh for the missing mailer client'
  [[ -z $(v2_client_uuid keycloak-mailer) ]] \
    || fail 'reconciler created the keycloak-mailer client on its own'
  # Outside the harness the administrator password never travels through the environment
  # (kcadm would receive it in argv); the script must refuse it without SKY_HARNESS=1.
  if "${COMPOSE[@]}" run --rm --no-deps \
    -e KEYCLOAK_ADMIN_REALM=master \
    -e KEYCLOAK_MAILER_ADMIN_USERNAME=admin \
    -e KEYCLOAK_MAILER_ADMIN_PASSWORD=integration-admin-password \
    --entrypoint /opt/keycloak/config/create-mailer-client.sh \
    keycloak-config >"$TEST_STATE_DIR/create-mailer-refused.log" 2>&1; then
    cat "$TEST_STATE_DIR/create-mailer-refused.log" >&2
    fail 'create-mailer-client.sh accepted an environment password without SKY_HARNESS=1'
  fi
  grep -Fq 'KEYCLOAK_MAILER_ADMIN_PASSWORD is accepted only by the test harness (SKY_HARNESS=1)' \
    "$TEST_STATE_DIR/create-mailer-refused.log" \
    || { cat "$TEST_STATE_DIR/create-mailer-refused.log" >&2; fail 'create-mailer-client.sh did not explain the refused environment password'; }
  [[ -z $(v2_client_uuid keycloak-mailer) ]] \
    || fail 'the refused mailer run created the client'
  # The dry run of a missing client plans the whole provisioning: client, roles scope, the
  # existing skynotify:access assignment and scope mapping; skynotify:mails:send is reported.
  output=$(v2_create_mailer_client)
  grep -Fq 'would create confidential service-account client keycloak-mailer' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer dry run did not plan the client creation'; }
  grep -Fq 'would attach the roles default scope to keycloak-mailer' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer dry run did not plan the roles default scope'; }
  grep -Fq 'would assign role skynotify:access to the keycloak-mailer service account' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer dry run did not plan the skynotify:access assignment'; }
  grep -Fq 'would add scope mapping skynotify:access to keycloak-mailer' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer dry run did not plan the skynotify:access scope mapping'; }
  grep -Fq 'WARNING: client skynotify lacks the roles skynotify:mails:send' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer dry run did not report the missing skynotify:mails:send role'; }
  grep -Fq 'dry run: 4 change(s) pending' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer dry run did not count the client, scope and role steps'; }
  [[ -z $(v2_client_uuid keycloak-mailer) ]] \
    || fail 'mailer dry run created the client'
  output=$(v2_create_mailer_client --apply)
  printf '%s\n' "$output" >"$TEST_STATE_DIR/create-mailer-apply-1.log"
  grep -Fq 'client keycloak-mailer: created' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer script did not create the client'; }
  grep -Fq 'WARNING: client skynotify lacks the roles skynotify:mails:send' <<<"$output" \
    || fail 'mailer script did not warn about the missing skynotify:mails:send role'
  skynotify_uuid=$(v2_client_uuid skynotify)
  [[ $(kcadm get "clients/$skynotify_uuid/roles" -r "$V2_REALM" -c \
    | jq '[.[] | select(.name == "skynotify:mails:send")] | length') == 0 ]] \
    || fail 'mailer script created a SkyNotify client role on its own'
  mailer_uuid=$(v2_client_uuid keycloak-mailer)
  [[ -n $mailer_uuid ]] || fail 'keycloak-mailer client was not created'
  service_user=$(kcadm get "clients/$mailer_uuid/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  roles=$(kcadm get "users/$service_user/role-mappings/clients/$skynotify_uuid" -r "$V2_REALM" -c)
  json_assert "$roles" '[.[].name] == ["skynotify:access"]' \
    'keycloak-mailer service account did not receive the existing skynotify:access role'
  output=$(v2_create_mailer_client)
  grep -Fq 'dry run: 0 change(s) pending' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer script is not idempotent after apply'; }
  kcadm create "clients/$skynotify_uuid/roles" -r "$V2_REALM" -s name=skynotify:mails:send >/dev/null
}

# Drift injected before the second reconciliation, covering every v2 resource.
stage_v2_inject_drift() {
  CURRENT_STAGE='v2 drift injection'
  local scope_uuid core_mapper_uuid sky_mapper_uuid client_uuid account_uuid
  local mailer_uuid skynotify_uuid service_user
  # A foreign realm attribute must survive the reconciler's own attribute write (Keycloak
  # drops every attribute a PUT with "attributes" leaves out).
  kcadm update "realms/$V2_REALM" \
    -s webAuthnPolicyPasswordlessRpId=drift.invalid \
    -s 'webAuthnPolicyPasswordlessExtraOrigins=["https://drift.invalid"]' \
    -s 'attributes."harness.keep"=kept' \
    -s bruteForceProtected=false \
    -s failureFactor=30 \
    -s permanentLockout=true \
    -s 'passwordPolicy=length(4)' >/dev/null
  kcadm get users/profile -r "$V2_REALM" -c \
    | jq '.unmanagedAttributePolicy = "ENABLED"
      | .attributes |= map(
          if .name == "email" then .permissions.edit = ["admin", "user"]
          elif .name == "schoolEmail" then .displayName = "Okul e-postası (özel)"
          elif .name == "lastName" then .permissions.edit = ["admin", "user"]
          elif .name == "clubEmail" then .permissions.edit = ["admin", "user"]
          else . end)
      | .attributes |= map(select(.name != "personalEmail"))
      | .attributes += [{"name": "legacyExtra", "displayName": "Legacy extra", "permissions": {"view": ["admin"], "edit": ["admin"]}, "multivalued": false}]' \
    | kcadm update users/profile -r "$V2_REALM" -n -f - >/dev/null
  scope_uuid=$(v2_scope_uuid account-center-account-api)
  core_mapper_uuid=$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c \
    | jq -r '.[] | select(.name == "account-api-core-audience") | .id')
  sky_mapper_uuid=$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c \
    | jq -r '.[] | select(.name == "account-api-sky-authorization") | .id')
  kcadm update "client-scopes/$scope_uuid/protocol-mappers/models/$core_mapper_uuid" \
    -r "$V2_REALM" -s 'config."included.client.audience"=drift-audience' >/dev/null
  kcadm delete "client-scopes/$scope_uuid/protocol-mappers/models/$sky_mapper_uuid" \
    -r "$V2_REALM" >/dev/null
  client_uuid=$(v2_client_uuid account-center)
  account_uuid=$(v2_client_uuid account)
  kcadm delete "clients/$client_uuid/scope-mappings/clients/$account_uuid" \
    -r "$V2_REALM" -b "$(v2_role_body "$account_uuid" manage-account-links)" >/dev/null
  kcadm update "clients/$client_uuid" -r "$V2_REALM" -s fullScopeAllowed=true >/dev/null
  # Mailer drift is repaired by the operator script (the reconciler only verifies);
  # the second reconciliation then has to report the repaired client as verified.
  mailer_uuid=$(v2_client_uuid keycloak-mailer)
  kcadm update "clients/$mailer_uuid" -r "$V2_REALM" \
    -s standardFlowEnabled=true -s directAccessGrantsEnabled=true -s fullScopeAllowed=true >/dev/null
  skynotify_uuid=$(v2_client_uuid skynotify)
  service_user=$(kcadm get "clients/$mailer_uuid/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  kcadm delete "users/$service_user/role-mappings/clients/$skynotify_uuid" \
    -r "$V2_REALM" -b "$(v2_role_body "$skynotify_uuid" skynotify:access)" >/dev/null
  local output
  output=$(v2_create_mailer_client --apply)
  printf '%s\n' "$output" >"$TEST_STATE_DIR/create-mailer-apply-2.log"
  grep -Fq 'update client keycloak-mailer flags' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer script did not repair the drifted flags'; }
  grep -Fq 'assign role skynotify:access' <<<"$output" \
    || fail 'mailer script did not re-assign skynotify:access'
  grep -Fq 'assign role skynotify:mails:send' <<<"$output" \
    || fail 'mailer script did not assign the newly created skynotify:mails:send'
  if grep -Fq 'WARNING: client skynotify lacks' <<<"$output"; then
    fail 'mailer script still warns about SkyNotify roles after they were created'
  fi
}

# The image's common-password denylist (password-blacklists/) is live: Keycloak refuses a listed
# password whatever its letter case (an NCSC entry and one of ours), and the same shape off the
# list is accepted, so the refusal is the denylist's and not another rule's.
stage_v2_password_denylist() {
  local user_uuid output status refused
  user_uuid=$(kcadm create users -r "$V2_REALM" -i \
    -s username=denylist-probe -s enabled=true -s emailVerified=true \
    -s firstName=Denylist -s lastName=Probe -s email=denylist-probe@example.invalid)
  for refused in Password123 YildizSkylab2025; do
    status=0
    output=$(kcadm set-password -r "$V2_REALM" --userid "$user_uuid" \
      --new-password "$refused" --temporary=false 2>&1) || status=$?
    [[ $status != 0 ]] && grep -qi 'blacklist' <<<"$output" \
      || fail "the realm accepted the listed password $refused or refused it for another reason: $output"
  done
  kcadm set-password -r "$V2_REALM" --userid "$user_uuid" \
    --new-password 'Ka9-liste-disi-Qm7' --temporary=false >/dev/null \
    || fail 'the realm refused a password that is not on the denylist'
  kcadm delete "users/$user_uuid" -r "$V2_REALM" >/dev/null
}

stage_v2_assert_realm_identity() {
  CURRENT_STAGE='v2 passkey policy, login settings, brute force and password policy'
  local realm
  realm=$(kcadm get "realms/$V2_REALM" -c)
  json_assert "$realm" \
    '.webAuthnPolicyPasswordlessRpId == "localhost" and .webAuthnPolicyPasswordlessExtraOrigins == ["http://localhost:18080"]' \
    'passwordless relying party id or extra origins differ from the harness values'
  json_assert "$realm" \
    '.webAuthnPolicyPasswordlessRpEntityName == "SKY LAB" and (.webAuthnPolicyPasswordlessSignatureAlgorithms | sort) == ["ES256", "RS256"] and .webAuthnPolicyPasswordlessResidentKey == "required" and .webAuthnPolicyPasswordlessUserVerificationRequirement == "required" and .webAuthnPolicyPasswordlessPasskeysEnabled == true and .webAuthnPolicyPasswordlessMediation == "conditional" and .webAuthnPolicyPasswordlessAttestationConveyancePreference == "not specified" and .webAuthnPolicyPasswordlessAuthenticatorAttachment == "not specified" and .webAuthnPolicyPasswordlessCreateTimeout == 0 and .webAuthnPolicyPasswordlessAvoidSameAuthenticatorRegister == false and .webAuthnPolicyPasswordlessAcceptableAaguids == []' \
    'the rest of the passwordless policy was not preserved next to the relying party id'
  json_assert "$realm" \
    '.loginWithEmailAllowed == true and .duplicateEmailsAllowed == false and .editUsernameAllowed == false' \
    'realm login settings differ'
  json_assert "$realm" \
    '.bruteForceProtected == true and .permanentLockout == false and .failureFactor == 10 and .waitIncrementSeconds == 60 and .maxFailureWaitSeconds == 900 and .maxDeltaTimeSeconds == 43200 and .quickLoginCheckMilliSeconds == 1000 and .minimumQuickLoginWaitSeconds == 60' \
    'brute force protection differs'
  json_assert "$realm" '.passwordPolicy == "length(8) and notUsername and notEmail and passwordBlacklist(skylab-yaygin-parolalar.txt)"' \
    'password policy differs'
  stage_v2_password_denylist
  # Repairing the drifted relying party id is a switch: recorded again, later than the first
  # one, next to the foreign attribute that must not be dropped.
  json_assert "$realm" \
    '(.attributes[$key] | test($iso)) and .attributes["harness.keep"] == "kept"' \
    "realm attribute $V2_SWITCH_ATTRIBUTE is missing or the foreign realm attribute was dropped" \
    --arg key "$V2_SWITCH_ATTRIBUTE" --arg iso "$V2_ISO_UTC"
  [[ $(jq -r --arg key "$V2_SWITCH_ATTRIBUTE" '.attributes[$key]' <<<"$realm") > "$V2_SWITCHED_AT_FIRST" ]] \
    || fail "repairing the drifted relying party id did not advance $V2_SWITCH_ATTRIBUTE"
  grep -Fq "passkey relying party id switches from 'drift.invalid' to 'localhost'" \
    "$TEST_STATE_DIR/reconcile-second.log" \
    || fail 'second reconciliation did not report the relying party id repair as a switch'
}

stage_v2_assert_user_profile() {
  CURRENT_STAGE='v2 User Profile configuration'
  local profile attribute
  profile=$(kcadm get users/profile -r "$V2_REALM" -c)
  json_assert "$profile" '.unmanagedAttributePolicy == "ADMIN_VIEW"' \
    'unmanagedAttributePolicy is not ADMIN_VIEW'
  for attribute in firstName lastName email; do
    json_assert "$profile" \
      '[.attributes[] | select(.name == $name and (.permissions.edit | sort) == ["admin"] and (.permissions.view | sort) == ["admin", "user"])] | length == 1' \
      "$attribute is not user:view-only" --arg name "$attribute"
  done
  json_assert "$profile" \
    '[.attributes[] | select(.name == "username" and (.permissions.edit | sort) == ["admin", "user"])] | length == 1' \
    'username permissions were changed'
  for attribute in schoolEmail personalEmail personalEmailVerifiedAt skyNumber department university skyMail usernameChangedAt personalEmailOfferSkippedAt; do
    json_assert "$profile" \
      '[.attributes[] | select(.name == $name and (.permissions.view | sort) == ["admin", "user"] and (.permissions.edit | sort) == ["admin"] and (.displayName | length) > 0 and .group == "user-metadata")] | length == 1' \
      "SKY LAB attribute $attribute is missing or has wrong permissions" --arg name "$attribute"
  done
  json_assert "$profile" \
    '([.attributes[] | select((.name == "schoolEmail" or .name == "personalEmail") and (.validations | has("email")))] | length) == 2 and ([.attributes[] | select((.name == "usernameChangedAt" or .name == "personalEmailVerifiedAt" or .name == "personalEmailOfferSkippedAt") and (.validations.pattern.pattern | length) > 0)] | length) == 3' \
    'e-mail or timestamp validators are missing'
  # The Club e-mail: the person and administrators see it, nobody edits it (only the SPI writes it,
  # ADR-0100's addendum of 2026-12-03); the drift opened it to both and the reconciler closed it.
  json_assert "$profile" \
    '[.attributes[] | select(.name == "clubEmail" and (.permissions.view | sort) == ["admin", "user"] and (.permissions.edit // []) == [] and .displayName == "Kulüp e-postası" and .group == "user-metadata" and (.validations | has("email")) and (.validations.pattern.pattern == "^[a-z0-9._+-]{1,64}@yildizskylab\\.com$"))] | length == 1' \
    'clubEmail is missing, editable or without its e-mail and club domain validators'
  json_assert "$profile" \
    '[.attributes[] | select(.name == "schoolEmail" and .displayName == "Okul e-postası (özel)")] | length == 1' \
    'an existing display name was overwritten instead of preserved'
  json_assert "$profile" \
    '([.attributes[] | select(.name == "legacyExtra")] | length) == 1 and ([.groups[] | select(.name == "user-metadata")] | length) == 1' \
    'an attribute or group outside the specification was dropped'
  json_assert "$profile" \
    '[.attributes[] | select(.name == "personalEmail" and .displayName == "Kişisel e-posta")] | length == 1' \
    'a missing attribute was not recreated with its Turkish display name'
}

stage_v2_assert_account_api_scope() {
  CURRENT_STAGE='v2 account-center-account-api scope and scope mappings'
  local scope_uuid mappers client client_uuid account_uuid account_roles
  scope_uuid=$(v2_scope_uuid account-center-account-api)
  mappers=$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c)
  json_assert "$mappers" \
    '[.[] | select(.name == "account-api-core-audience" and .protocolMapper == "oidc-audience-mapper" and .config["included.client.audience"] == "core" and .config["access.token.claim"] == "true" and .config["id.token.claim"] == "false")] | length == 1' \
    'core audience mapper differs'
  # The person's own SkyNotify endpoints (the in-app inbox, iletisim-servisi 04 and 07): aud skynotify in
  # the access token and introspection, not the ID token or userinfo.
  json_assert "$mappers" \
    '[.[] | select(.name == "account-api-skynotify-audience" and .protocolMapper == "oidc-audience-mapper" and .config["included.client.audience"] == "skynotify" and .config["access.token.claim"] == "true" and .config["id.token.claim"] == "false" and .config["userinfo.token.claim"] == "false" and .config["introspection.token.claim"] == "true")] | length == 1' \
    'skynotify audience mapper differs'
  json_assert "$mappers" \
    '[.[] | select(.name == "account-api-manage-account-links" and .protocolMapper == "oidc-hardcoded-role-mapper" and .config.role == "account.manage-account-links")] | length == 1' \
    'manage-account-links role mapper differs'
  json_assert "$mappers" \
    '[.[] | select(.name == "account-api-sky-authorization" and .protocolMapper == "sky-authorization-mapper" and .config["access.token.claim"] == "true" and .config["id.token.claim"] == "false" and .config["userinfo.token.claim"] == "false" and .config["introspection.token.claim"] == "true")] | length == 1' \
    'sky_authorization SPI mapper differs'
  json_assert "$mappers" \
    '[.[] | select(.protocolMapper == "oidc-usermodel-client-role-mapper" and .name != "account-api-roles")] | length == 0' \
    'a client role mapper other than account-api-roles remains (it would need full scope)'
  json_assert "$mappers" \
    '[.[] | select(.protocolMapper == "oidc-audience-resolve-mapper")] | length == 0' \
    'an audience-resolve mapper was added'
  client_uuid=$(v2_client_uuid account-center)
  client=$(kcadm get "clients/$client_uuid" -r "$V2_REALM" -c)
  json_assert "$client" '.fullScopeAllowed == false' \
    'account-center must not have full scope: Admin REST would accept its tokens for realm-management role holders'
  account_uuid=$(v2_client_uuid account)
  account_roles=$(kcadm get "clients/$client_uuid/scope-mappings/clients/$account_uuid" -r "$V2_REALM" -c)
  json_assert "$account_roles" \
    '([.[].name] | sort) == ["manage-account", "manage-account-links", "view-profile"]' \
    'account client scope mappings differ from the allowlist'
}

stage_v2_assert_mailer_client() {
  CURRENT_STAGE='v2 keycloak-mailer service account'
  local mailer_uuid mailer skynotify_uuid service_user roles scope_roles secret token payload
  mailer_uuid=$(v2_client_uuid keycloak-mailer)
  mailer=$(kcadm get "clients/$mailer_uuid" -r "$V2_REALM" -c)
  json_assert "$mailer" \
    '.publicClient == false and .serviceAccountsEnabled == true and .standardFlowEnabled == false and .directAccessGrantsEnabled == false and .implicitFlowEnabled == false and .fullScopeAllowed == false and .clientAuthenticatorType == "client-secret"' \
    'keycloak-mailer client contract differs'
  skynotify_uuid=$(v2_client_uuid skynotify)
  service_user=$(kcadm get "clients/$mailer_uuid/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  [[ -n $service_user && $service_user != null ]] || fail 'keycloak-mailer service-account user is missing'
  roles=$(kcadm get "users/$service_user/role-mappings/clients/$skynotify_uuid" -r "$V2_REALM" -c)
  json_assert "$roles" '([.[].name] | sort) == ["skynotify:access", "skynotify:mails:send"]' \
    'keycloak-mailer service account roles differ'
  scope_roles=$(kcadm get "clients/$mailer_uuid/scope-mappings/clients/$skynotify_uuid" -r "$V2_REALM" -c)
  json_assert "$scope_roles" '([.[].name] | sort) == ["skynotify:access", "skynotify:mails:send"]' \
    'keycloak-mailer scope mappings differ'
  grep -Fq 'client keycloak-mailer: verified' "$TEST_STATE_DIR/reconcile-second.log" \
    || fail 'reconciler did not verify the provisioned mailer client'
  if grep -Fq 'scope mappings of keycloak-mailer are' "$TEST_STATE_DIR/reconcile-second.log"; then
    fail 'reconciler reports drifted mailer scope mappings after the operator script ran'
  fi
  grep -Fq 'WARNING: service-account roles of keycloak-mailer are not readable with the reconciler identity' \
    "$TEST_STATE_DIR/reconcile-second.log" \
    || fail 'reconciler identity unexpectedly reads user role mappings'
  secret=$(kcadm get "clients/$mailer_uuid/client-secret" -r "$V2_REALM" -c | jq -r .value)
  [[ -n $secret && $secret != null ]] || fail 'keycloak-mailer secret was not generated'
  for log_file in "$TEST_STATE_DIR"/reconcile-*.log "$TEST_STATE_DIR"/create-mailer-*.log; do
    [[ $(cat "$log_file") != *"$secret"* ]] || fail 'keycloak-mailer secret leaked into a log'
  done
  token=$(curl --fail --silent --show-error \
    --user "keycloak-mailer:$secret" \
    --data-urlencode grant_type=client_credentials \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/token" | jq -r .access_token)
  [[ -n $token && $token != null ]] || fail 'keycloak-mailer client credentials grant failed'
  payload=$(cut -d. -f2 <<<"$token")
  case $((${#payload} % 4)) in
    2) payload="${payload}==" ;;
    3) payload="${payload}=" ;;
  esac
  payload=$(tr '_-' '/+' <<<"$payload" | base64 --decode)
  json_assert "$payload" \
    '.azp == "keycloak-mailer" and (.resource_access.skynotify.roles | sort) == ["skynotify:access", "skynotify:mails:send"] and (.resource_access | keys) == ["skynotify"]' \
    'keycloak-mailer token does not carry exactly the SkyNotify roles'
}

# Wrong mailer flags are a security drift the reconciler cannot repair itself; it must
# fail and name the operator command, and the operator script must repair it.
stage_v2_mailer_drift_is_reported() {
  CURRENT_STAGE='v2 mailer flag drift detection'
  local mailer_uuid output
  mailer_uuid=$(v2_client_uuid keycloak-mailer)
  kcadm update "clients/$mailer_uuid" -r "$V2_REALM" -s directAccessGrantsEnabled=true >/dev/null
  if "${COMPOSE[@]}" run --rm --no-deps keycloak-config >"$TEST_STATE_DIR/reconcile-mailer-drift.log" 2>&1; then
    fail 'reconciliation succeeded although the mailer client allows direct grants'
  fi
  grep -Fq 'Client keycloak-mailer drifted' "$TEST_STATE_DIR/reconcile-mailer-drift.log" \
    || fail 'reconciler did not name the drifted mailer client'
  grep -Fq 'create-mailer-client.sh keycloak-config --admin-user <admin> --apply' \
    "$TEST_STATE_DIR/reconcile-mailer-drift.log" \
    || fail 'reconciler did not name the operator command for the mailer drift'
  output=$(v2_create_mailer_client --apply)
  printf '%s\n' "$output" >"$TEST_STATE_DIR/create-mailer-apply-3.log"
  grep -Fq 'applied 1 change(s)' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'mailer script did not repair exactly the drifted flag'; }
}

# The operator script for what the reconciler identity may not do (no user or identity
# provider permissions). The fixture reproduces production: core's service account holds
# realm-management manage-clients next to the roles core needs, core has one of its four
# certificate roles, and OBS (created here, like the sky-account contract does, so the login
# page stays without an identity provider button) has the department mapper on INHERIT next
# to two FORCE mappers that must not change. Dry run, apply, then a second run that writes
# nothing; core's own token then reads its roles and role holders but cannot create a role.
stage_v2_identity_guardrails() {
  CURRENT_STAGE='identity guardrails operator script (core certificate roles, OBS department sync, core least privilege)'
  local core_uuid realm_management_uuid service_user roles_before roles_after department_id output
  local other_mappers_before other_mappers_after idp_before idp_after newest_before new_events
  local core_secret core_token status
  core_uuid=$(v2_client_uuid core)
  realm_management_uuid=$(v2_client_uuid realm-management)
  service_user=$(kcadm get "clients/$core_uuid/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  [[ -n $service_user && $service_user != null ]] || fail 'the core fixture has no service account'
  roles_before=$(kcadm get "users/$service_user/role-mappings/clients/$realm_management_uuid" -r "$V2_REALM" -c \
    | jq -c '[.[].name] | sort')
  # view-events: granted by the service-roles step (core-service-roles.sh) earlier in this group.
  json_assert "$roles_before" '. == ["manage-clients","manage-users","query-clients","query-groups","query-users","view-clients","view-events","view-users"]' \
    'the core service account fixture does not start with production realm-management roles'

  kcadm delete identity-provider/instances/OBS -r "$V2_REALM" >/dev/null 2>&1 || true
  kcadm create identity-provider/instances -r "$V2_REALM" \
    -s alias=OBS -s providerId=microsoft -s enabled=true -s config.syncMode=LEGACY \
    -s 'config.clientId=integration-client' -s 'config.clientSecret=integration-secret' >/dev/null
  kcadm create identity-provider/instances/OBS/mappers -r "$V2_REALM" \
    -b '{"name":"department mapper","identityProviderAlias":"OBS","identityProviderMapper":"microsoft-department-mapper","config":{"syncMode":"INHERIT"}}' >/dev/null
  kcadm create identity-provider/instances/OBS/mappers -r "$V2_REALM" \
    -b '{"name":"school-email-importer","identityProviderAlias":"OBS","identityProviderMapper":"microsoft-user-attribute-mapper","config":{"syncMode":"FORCE","jsonField":"userPrincipalName","userAttribute":"schoolEmail"}}' >/dev/null
  kcadm create identity-provider/instances/OBS/mappers -r "$V2_REALM" \
    -b '{"name":"university","identityProviderAlias":"OBS","identityProviderMapper":"hardcoded-attribute-idp-mapper","config":{"syncMode":"FORCE","attribute":"university","attribute.value":"YTU"}}' >/dev/null
  department_id=$(kcadm get identity-provider/instances/OBS/mappers -r "$V2_REALM" -c \
    | jq -r '.[] | select(.name == "department mapper") | .id')
  other_mappers_before=$(kcadm get identity-provider/instances/OBS/mappers -r "$V2_REALM" -c \
    | jq -S -c '[.[] | select(.name != "department mapper")] | sort_by(.name)')
  idp_before=$(kcadm get identity-provider/instances/OBS -r "$V2_REALM" -c | jq -S -c '.')

  # Outside the harness the administrator password never travels through the environment.
  if "${COMPOSE[@]}" run --rm --no-deps \
    -e KEYCLOAK_ADMIN_REALM=master \
    -e KEYCLOAK_GUARDRAILS_ADMIN_USERNAME=admin \
    -e KEYCLOAK_GUARDRAILS_ADMIN_PASSWORD=integration-admin-password \
    --entrypoint /opt/keycloak/config/identity-guardrails.sh \
    keycloak-config >"$TEST_STATE_DIR/identity-guardrails-refused.log" 2>&1; then
    cat "$TEST_STATE_DIR/identity-guardrails-refused.log" >&2
    fail 'identity-guardrails.sh accepted an environment password without SKY_HARNESS=1'
  fi
  grep -Fq 'KEYCLOAK_GUARDRAILS_ADMIN_PASSWORD is accepted only by the test harness (SKY_HARNESS=1)' \
    "$TEST_STATE_DIR/identity-guardrails-refused.log" \
    || { cat "$TEST_STATE_DIR/identity-guardrails-refused.log" >&2; fail 'identity-guardrails.sh did not explain the refused environment password'; }

  output=$(v2_identity_guardrails)
  printf '%s\n' "$output" >"$TEST_STATE_DIR/identity-guardrails-dry-run.log"
  local expected
  for expected in \
    'would create client role certificate:template:manage on core' \
    'would create client role certificate:binding:manage on core' \
    'would create client role certificate:revoke on core' \
    "would set sync mode of identity provider OBS mapper 'department mapper' from INHERIT to FORCE" \
    'would remove realm-management role manage-clients from service-account-core once the certificate roles above exist' \
    'service-account-core keeps its other realm-management roles: ' \
    'dry run: 5 change(s) pending'; do
    grep -Fq -- "$expected" <<<"$output" \
      || { printf '%s\n' "$output" >&2; fail "identity guardrails dry run did not print: $expected"; }
  done
  if grep -Fq 'would create client role certificate:issue' <<<"$output"; then
    fail 'identity guardrails dry run planned an existing certificate role'
  fi
  # certificate:manage is core's resource role (tests/core-roles.sh), not one of the guardrails' four.
  [[ $(kcadm get "clients/$core_uuid/roles" -r "$V2_REALM" -c | jq '[.[] | select((.name | startswith("certificate:")) and .name != "certificate:manage")] | length') == 1 ]] \
    || fail 'identity guardrails dry run created a role'
  [[ $(kcadm get "identity-provider/instances/OBS/mappers/$department_id" -r "$V2_REALM" -c | jq -r .config.syncMode) == INHERIT ]] \
    || fail 'identity guardrails dry run changed the department mapper'
  [[ $(kcadm get "users/$service_user/role-mappings/clients/$realm_management_uuid" -r "$V2_REALM" -c | jq -c '[.[].name] | sort') == "$roles_before" ]] \
    || fail 'identity guardrails dry run changed the core service account roles'

  output=$(v2_identity_guardrails --apply)
  printf '%s\n' "$output" >"$TEST_STATE_DIR/identity-guardrails-apply.log"
  grep -Fq 'applied 5 change(s)' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'identity guardrails apply did not perform the five planned changes'; }
  json_assert "$(kcadm get "clients/$core_uuid/roles" -r "$V2_REALM" -c)" \
    '[.[] | select((.name | startswith("certificate:")) and .name != "certificate:manage")] as $team | ([$team[].name] | sort) == ["certificate:binding:manage","certificate:issue","certificate:revoke","certificate:template:manage"] and ([$team[].description // ""] | unique) == [""]' \
    'core does not hold exactly the four certificate roles without descriptions, the way core created them'
  json_assert "$(kcadm get "identity-provider/instances/OBS/mappers/$department_id" -r "$V2_REALM" -c)" \
    '.name == "department mapper" and .identityProviderMapper == "microsoft-department-mapper" and .config == {"syncMode": "FORCE"}' \
    'the OBS department mapper is not exactly the same mapper on sync mode FORCE'
  other_mappers_after=$(kcadm get identity-provider/instances/OBS/mappers -r "$V2_REALM" -c \
    | jq -S -c '[.[] | select(.name != "department mapper")] | sort_by(.name)')
  [[ $other_mappers_after == "$other_mappers_before" ]] || fail 'identity guardrails changed another OBS mapper'
  idp_after=$(kcadm get identity-provider/instances/OBS -r "$V2_REALM" -c | jq -S -c '.')
  [[ $idp_after == "$idp_before" ]] || fail 'identity guardrails changed the OBS identity provider itself'
  roles_after=$(kcadm get "users/$service_user/role-mappings/clients/$realm_management_uuid" -r "$V2_REALM" -c \
    | jq -c '[.[].name] | sort')
  json_assert "$roles_after" '. == ["manage-users","query-clients","query-groups","query-users","view-clients","view-events","view-users"]' \
    'the core service account did not lose exactly manage-clients (it must keep view-clients and query-clients)'
  json_assert "$(kcadm get "users/$service_user/role-mappings/clients/$realm_management_uuid/composite" -r "$V2_REALM" -c)" \
    '([.[].name] | index("manage-clients")) == null' \
    'the core service account still holds manage-clients effectively'

  # core's own token: what core does at startup and for certificates still works, a client
  # write does not.
  kcadm create "clients/$core_uuid/client-secret" -r "$V2_REALM" >/dev/null 2>&1
  core_secret=$(kcadm get "clients/$core_uuid/client-secret" -r "$V2_REALM" -c | jq -r .value)
  core_token=$(curl --fail --silent --show-error \
    --user "core:$core_secret" \
    -d grant_type=client_credentials \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/token" | jq -r .access_token)
  [[ -n $core_token && $core_token != null ]] || fail 'core client credentials grant failed'
  for expected in "clients?clientId=core" "clients/$core_uuid/roles" \
    "clients/$core_uuid/roles/certificate:issue/users" "clients/$core_uuid/roles/certificate:issue/groups"; do
    status=$(v2_admin_rest_status "$core_token" "$expected")
    [[ $status == 200 ]] || fail "core lost read access to $expected (HTTP $status)"
  done
  status=$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
    -X POST -H "Authorization: Bearer $core_token" -H 'Content-Type: application/json' \
    -d '{"name":"certificate:probe"}' \
    "http://localhost:18080/admin/realms/$V2_REALM/clients/$core_uuid/roles")
  [[ $status == 403 ]] || fail "core can still create client roles without manage-clients (HTTP $status)"

  newest_before=$(kcadm get admin-events -r "$V2_REALM" -q max=1 -c | jq -r '.[0].time // 0')
  output=$(v2_identity_guardrails)
  grep -Fq 'dry run: 0 change(s) pending' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'identity guardrails are not idempotent after apply'; }
  output=$(v2_identity_guardrails --apply)
  printf '%s\n' "$output" >"$TEST_STATE_DIR/identity-guardrails-noop.log"
  grep -Fq 'applied 0 change(s)' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'a second identity guardrails apply changed something'; }
  new_events=$(kcadm get admin-events -r "$V2_REALM" -q max=200 -c \
    | jq --argjson since "$newest_before" '[.[] | select(.time > $since)] | length')
  [[ $new_events == 0 ]] || fail "a no-op identity guardrails run produced $new_events admin event(s)"

  kcadm delete identity-provider/instances/OBS -r "$V2_REALM" >/dev/null
  output=$(v2_identity_guardrails)
  grep -Fq 'identity provider OBS does not exist in realm e-skylab-test; department mapper sync mode skipped' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'identity guardrails did not report the missing OBS identity provider'; }
  grep -Fq 'dry run: 0 change(s) pending' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'identity guardrails planned a change without the OBS identity provider'; }
}

# A further reconciliation of an already reconciled realm must write nothing:
# no admin event, no "updated" log line, identical state.
stage_v2_reconcile_noop() {
  CURRENT_STAGE='v2 no-op reconciliation'
  local newest_before snapshot_before snapshot_after new_events
  newest_before=$(kcadm get admin-events -r "$V2_REALM" -q max=1 -c | jq -r '.[0].time // 0')
  snapshot_before=$(v2_state_snapshot)
  "${COMPOSE[@]}" run --rm --no-deps keycloak-config >"$TEST_STATE_DIR/reconcile-noop.log" 2>&1
  v2_reconcile_log_must_be_quiet "$TEST_STATE_DIR/reconcile-noop.log"
  snapshot_after=$(v2_state_snapshot)
  [[ $snapshot_after == "$snapshot_before" ]] \
    || fail 'a no-op reconciliation changed the realm state'
  new_events=$(kcadm get admin-events -r "$V2_REALM" -q max=200 -c \
    | jq --argjson since "$newest_before" '[.[] | select(.time > $since)] | length')
  [[ $new_events == 0 ]] \
    || fail "a no-op reconciliation produced $new_events admin event(s)"
}

# The whole reconciliation's dry run (KEYCLOAK_RECONCILE_CHECK=true, ekip-yetkileri ticket 03: the
# release wizard compares it with its plan before the real run). Right after the no-op run the realm
# is reconciled; with one drift injected, the dry run withholds exactly that one write ("would kcadm
# ..."), logs the line a real run would, ends as a dry run, writes nothing (no admin event, the drift
# stays). One run (a full reconciliation takes minutes here); the drift is then repaired by hand.
stage_v2_reconcile_check() {
  CURRENT_STAGE='v2 dry run of the whole reconciliation: one drift is named, nothing is written'
  local log="$TEST_STATE_DIR/reconcile-check.log" newest_before scope_uuid new_events
  scope_uuid=$(v2_scope_uuid account-center-account-api)
  kcadm update "client-scopes/$scope_uuid" -r "$V2_REALM" -s 'attributes."include.in.token.scope"=true' >/dev/null
  newest_before=$(kcadm get admin-events -r "$V2_REALM" -q max=1 -c | jq -r '.[0].time // 0')
  "${COMPOSE[@]}" run --rm --no-deps -e KEYCLOAK_RECONCILE_CHECK=true keycloak-config >"$log" 2>&1 \
    || { cat "$log" >&2; fail 'the dry run of the drifted realm failed'; }
  grep -Fq '[reconcile] CHECK: a dry run' "$log" || fail 'the dry run did not say it is one'
  grep -Fq "[reconcile] would kcadm update client-scopes/$scope_uuid" "$log" \
    || { cat "$log" >&2; fail 'the dry run did not name the withheld write'; }
  [[ $(grep -Ec '^\[reconcile\] would kcadm ' "$log") == 1 ]] \
    || { cat "$log" >&2; fail 'the dry run of a reconciled realm with one drift withheld more than that one write'; }
  grep -Fq '[reconcile] client scope account-center-account-api: updated (attributes)' "$log" \
    || { cat "$log" >&2; fail 'the dry run did not log what the real run would'; }
  grep -Fq 'Account Center Keycloak configuration is checked; nothing was written (1 write(s) withheld).' "$log" \
    || { cat "$log" >&2; fail 'the dry run did not count the one withheld write'; }
  [[ $(kcadm get "client-scopes/$scope_uuid" -r "$V2_REALM" -c | jq -r '.attributes["include.in.token.scope"]') == true ]] \
    || fail 'the dry run repaired the drift'
  new_events=$(kcadm get admin-events -r "$V2_REALM" -q max=200 -c \
    | jq --argjson since "$newest_before" '[.[] | select(.time > $since)] | length')
  [[ $new_events == 0 ]] || fail "the dry run produced $new_events admin event(s)"
  kcadm update "client-scopes/$scope_uuid" -r "$V2_REALM" -s 'attributes."include.in.token.scope"=false' >/dev/null
}

# The reconciliation session (KEYCLOAK_RECONCILE_SESSION, config/ReconcileSession.java) runs every
# kcadm call (reads and writes) and every ReconcileJson call of a run in one JVM; it must not change one
# byte of what a run prints (the release wizards read these lines) nor its status, nor what a run
# writes. On a reconciled realm with four drifts (a realm setting, a client scope attribute, a missing
# protocol mapper, an extra one: an update, a create and a delete to repair them) the whole dry run
# prints the same bytes with a JVM per call (off) and with the session (required); so does the real
# run that repairs them, each from the same drifts, and the two real runs leave the same realm (ids
# aside). Every other reconciliation of the harness runs with the session too (the compose default,
# required). The times are the before and after of the change.
# PART... is check (the dry runs), apply (the real runs, the realm they leave, the lost session) or
# both: the full run makes both on one realm, CI one half a group (check, then a reconciliation that
# repairs the drifts the dry runs leave, so the group's later stages find a reconciled realm).
stage_reconcile_session_parity() {
  CURRENT_STAGE="reconciliation session: the same bytes, status and writes as a JVM per call ($*)"
  local dir="$TEST_STATE_DIR/session-parity" check parts=" $* "
  mkdir -p "$dir"
  reconcile_session_parity_drift
  for check in true false; do
    if [[ $check == true ]]; then
      [[ $parts == *' check '* ]] || continue
    else
      [[ $parts == *' apply '* ]] || continue
    fi
    reconcile_session_run off "$check" "$dir/check-$check-off.log"
    # The dry runs leave the drifts; the real run with a JVM per call repaired them.
    if [[ $check == false ]]; then
      reconcile_session_parity_state >"$dir/state-off.json"
      reconcile_session_parity_drift
    fi
    reconcile_session_run required "$check" "$dir/check-$check-session.log"
    if ! cmp -s "$dir/check-$check-off.log" "$dir/check-$check-session.log"; then
      diff "$dir/check-$check-off.log" "$dir/check-$check-session.log" >&2 || true
      fail "the reconciliation (KEYCLOAK_RECONCILE_CHECK=$check) printed other bytes with the session than with a JVM per call"
    fi
    [[ $(tail -n 1 "$dir/check-$check-off.log") == 'exit 0' ]] \
      || { cat "$dir/check-$check-off.log" >&2; fail "the reconciliation (KEYCLOAK_RECONCILE_CHECK=$check) of the drifted realm failed"; }
  done
  # The dry run named the drifts and the real run repaired them, so the runs compared are whole ones.
  if [[ $parts == *' check '* ]]; then
    [[ $(grep -Ec '^\[reconcile\] would kcadm ' "$dir/check-true-off.log") -ge 4 ]] \
      || { cat "$dir/check-true-off.log" >&2; fail 'the dry run of the drifted realm did not withhold the four repairs'; }
  fi
  if [[ $parts != *' apply '* ]]; then
    reconcile_session_run required false "$dir/repair.log"
    [[ $(tail -n 1 "$dir/repair.log") == 'exit 0' ]] \
      || { cat "$dir/repair.log" >&2; fail 'the reconciliation after the dry runs did not repair their drifts'; }
    reconcile_session_parity_repaired || { cat "$dir/repair.log" >&2; fail 'the reconciliation after the dry runs left a drift'; }
    return 0
  fi
  grep -Fq '[reconcile] realm session, login and theme settings: updated (ssoSessionIdleTimeout)' "$dir/check-false-off.log" \
    || { cat "$dir/check-false-off.log" >&2; fail 'the real run did not repair the realm setting'; }
  grep -Eq '^\[reconcile\] pruned protocol mappers from scope [0-9a-f-]+: harness-extra$' "$dir/check-false-off.log" \
    || { cat "$dir/check-false-off.log" >&2; fail 'the real run did not delete the extra protocol mapper'; }
  [[ $(kcadm get "realms/$V2_REALM" -c | jq -r .ssoSessionIdleTimeout) == 1800 ]] \
    || fail 'the real run with the session left the realm setting drifted'
  reconcile_session_parity_state >"$dir/state-session.json"
  if ! cmp -s "$dir/state-off.json" "$dir/state-session.json"; then
    diff <(jq . "$dir/state-off.json") <(jq . "$dir/state-session.json") >&2 || true
    fail 'the real run with the session left another realm than the one with a JVM per call'
  fi
  # A session lost during a write (KEYCLOAK_RECONCILE_SESSION_TEST_KILL_ON_WRITE, config/reconcile-session.sh:
  # the session JVM is killed as soon as the first write is sent): the run stops with exit 1 and says
  # why, whether or not that write reached Keycloak; the same run again finishes the work and leaves the
  # realm the runs above left.
  reconcile_session_parity_drift
  reconcile_session_run required false "$dir/lost.log" KEYCLOAK_RECONCILE_SESSION_TEST_KILL_ON_WRITE=1
  [[ $(tail -n 1 "$dir/lost.log") == 'exit 1' ]] \
    && grep -Eq '^The reconciliation session stopped during a kcadm or ReconcileJson call \(the session JVM (exited during the call|is gone)\); the run stops here\.' "$dir/lost.log" \
    || { cat "$dir/lost.log" >&2; fail 'a session lost during a write did not stop the run with its reason'; }
  ! grep -Fq 'Account Center Keycloak configuration is reconciled.' "$dir/lost.log" \
    || fail 'the run that lost its session said it was reconciled'
  reconcile_session_run required false "$dir/after-lost.log"
  [[ $(tail -n 1 "$dir/after-lost.log") == 'exit 0' ]] || { cat "$dir/after-lost.log" >&2; fail 'the run after a lost session failed'; }
  reconcile_session_parity_state >"$dir/state-after-lost.json"
  if ! cmp -s "$dir/state-off.json" "$dir/state-after-lost.json"; then
    diff <(jq . "$dir/state-off.json") <(jq . "$dir/state-after-lost.json") >&2 || true
    fail 'the run after a session lost during a write did not finish the work'
  fi
}

# start_session_parity_on_copy PART: stage_reconcile_session_parity PART in the background, against a
# second Keycloak (the same image) on a copy of the realm's database as it is now, while the group's
# own stages go on. The run with a JVM per call takes minutes and compares two runs with each other, so
# nothing else may write to the realm they read; on a copy only this comparison does. The copy starts
# without the first server's cluster address (jgroups_ping), so the two never form a cluster, and
# without a broker, so its events reach neither the RabbitMQ contract's queues nor its connection count.
# finish_session_parity_on_copy waits for it and fails when it failed.
RECONCILE_SESSION_TARGET=()
start_session_parity_on_copy() {
  CURRENT_STAGE='reconciliation session: a second Keycloak on a copy of the database (group setup, no contract)'
  "${COMPOSE[@]}" exec -T postgres sh -ec '
    createdb -U keycloak keycloak_parity
    pg_dump -U keycloak -f /tmp/keycloak.sql keycloak
    psql -U keycloak -d keycloak_parity -q -v ON_ERROR_STOP=1 -f /tmp/keycloak.sql >/dev/null
    psql -U keycloak -d keycloak_parity -q -v ON_ERROR_STOP=1 -c "TRUNCATE jgroups_ping"
    rm /tmp/keycloak.sql'
  "${COMPOSE[@]}" run -d --no-deps --name "$PARITY_CONTAINER" -p 127.0.0.1:18090:8080 -p 127.0.0.1:19090:9000 \
    -e KC_DB_URL=jdbc:postgresql://postgres:5432/keycloak_parity -e KK_TO_RMQ_URL=no-broker.invalid \
    keycloak >/dev/null
  (
    wait_for_url http://localhost:19090/health/ready
    docker exec "$PARITY_CONTAINER" /opt/keycloak/bin/kcadm.sh config credentials --config "$ADMIN_CONFIG" \
      --server http://localhost:8080 --realm master --user admin --password integration-admin-password >/dev/null
    kcadm_rest_setup http://localhost:18090 integration-admin-password "$TEST_STATE_DIR/parity-copy"
    KCADM_CONTAINER=$PARITY_CONTAINER
    kcadm_resident_start "$KCADM_CONTAINER"
    RECONCILE_SESSION_TARGET=(-e "KEYCLOAK_ADMIN_URL=http://$PARITY_CONTAINER:8080")
    stage_reconcile_session_parity "$@"
    printf '[harness %s +%dm%02ds] %s: held (on the copy)\n' \
      "$INTEGRATION_GROUP" $((SECONDS / 60)) $((SECONDS % 60)) "$CURRENT_STAGE" >&2
  ) &
  PARITY_PID=$!
}

finish_session_parity_on_copy() {
  [[ -n $PARITY_PID ]] || return 0
  CURRENT_STAGE='reconciliation session: the comparison on the copy ends'
  wait "$PARITY_PID" || {
    docker logs --tail 40 "$PARITY_CONTAINER" >&2 || true
    fail 'the reconciliation session comparison on the copy of the realm failed (its lines are above)'
  }
  PARITY_PID=''
  docker rm -f -v "$PARITY_CONTAINER" >/dev/null
}

# The four drifts of stage_reconcile_session_parity.
reconcile_session_parity_drift() {
  local scope_uuid mapper_uuid
  kcadm update "realms/$V2_REALM" -s ssoSessionIdleTimeout=7200 >/dev/null
  scope_uuid=$(v2_scope_uuid account-center-account-api)
  kcadm update "client-scopes/$scope_uuid" -r "$V2_REALM" -s 'attributes."include.in.token.scope"=true' >/dev/null
  kcadm create "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" \
    -b '{"name":"harness-extra","protocol":"openid-connect","protocolMapper":"oidc-hardcoded-claim-mapper","config":{"claim.name":"harness_extra","claim.value":"x","jsonType.label":"String","access.token.claim":"false","id.token.claim":"false","userinfo.token.claim":"false"}}' \
    >/dev/null
  scope_uuid=$(v2_scope_uuid account-center-core-claims)
  mapper_uuid=$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c \
    | jq -r '.[] | select(.name == "sky_embed") | .id')
  [[ -n $mapper_uuid ]] || fail 'the sky_embed mapper of account-center-core-claims is missing before the drift'
  kcadm delete "client-scopes/$scope_uuid/protocol-mappers/models/$mapper_uuid" -r "$V2_REALM" >/dev/null
}

# The four drifts are gone (the check half's repair, which has no run with a JVM per call to compare
# with): the realm setting, the scope attribute, the extra mapper and the deleted one.
reconcile_session_parity_repaired() {
  local scope_uuid=""
  [[ $(kcadm get "realms/$V2_REALM" -c | jq -r .ssoSessionIdleTimeout) == 1800 ]] || return 1
  scope_uuid=$(v2_scope_uuid account-center-account-api)
  kcadm get "client-scopes/$scope_uuid" -r "$V2_REALM" -c \
    | jq -e '.attributes."include.in.token.scope" == "false"' >/dev/null || return 1
  kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c \
    | jq -e 'all(.[]; .name != "harness-extra")' >/dev/null || return 1
  scope_uuid=$(v2_scope_uuid account-center-core-claims)
  kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c \
    | jq -e 'any(.[]; .name == "sky_embed")' >/dev/null
}

# What the drifts touch after a real run, ids aside (the run creates sky_embed anew): the realm and
# the two client scopes with their mappers, sorted.
reconcile_session_parity_state() {
  local scope_uuid
  {
    kcadm get "realms/$V2_REALM" -c
    for scope_uuid in $(v2_scope_uuid account-center-account-api) $(v2_scope_uuid account-center-core-claims); do
      kcadm get "client-scopes/$scope_uuid" -r "$V2_REALM" -c | jq -c 'del(.protocolMappers)'
      kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c | jq -c 'sort_by(.name)'
    done
  } | jq -S -c 'walk(if type == "object" then del(.id) else . end)'
}

# reconcile_session_run MODE CHECK LOG [ENV=VALUE ...]: one whole reconciliation with
# KEYCLOAK_RECONCILE_SESSION=MODE and KEYCLOAK_RECONCILE_CHECK=CHECK. LOG gets what it printed (stdout
# and stderr in one stream, in the order written) and a last line "exit STATUS"; Compose's own
# messages go elsewhere. Logs the time it took.
reconcile_session_run() {
  local mode=$1 check=$2 log=$3 started=$SECONDS assignment environment=()
  shift 3
  for assignment in "$@"; do
    environment+=(-e "$assignment")
  done
  "${COMPOSE[@]}" run --rm --no-deps -T ${RECONCILE_SESSION_TARGET[@]+"${RECONCILE_SESSION_TARGET[@]}"} \
    -e "KEYCLOAK_RECONCILE_SESSION=$mode" -e "KEYCLOAK_RECONCILE_CHECK=$check" ${environment[@]+"${environment[@]}"} \
    --entrypoint bash keycloak-config \
    -c '/opt/keycloak/config/reconcile-account-center.sh 2>&1; printf "exit %s\n" "$?"' \
    >"$log" 2>"$log.compose"
  printf '[harness %s +%dm%02ds] reconciliation KEYCLOAK_RECONCILE_SESSION=%s KEYCLOAK_RECONCILE_CHECK=%s: %ds, %s\n' \
    "$INTEGRATION_GROUP" $((SECONDS / 60)) $((SECONDS % 60)) "$mode" "$check" $((SECONDS - started)) \
    "$(tail -n 1 "$log")" >&2
}

v2_state_snapshot() {
  local client_uuid mailer_uuid account_uuid skynotify_uuid service_user scope_uuid
  client_uuid=$(v2_client_uuid account-center)
  mailer_uuid=$(v2_client_uuid keycloak-mailer)
  account_uuid=$(v2_client_uuid account)
  skynotify_uuid=$(v2_client_uuid skynotify)
  service_user=$(kcadm get "clients/$mailer_uuid/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  {
    kcadm get "realms/$V2_REALM" -c
    kcadm get users/profile -r "$V2_REALM" -c
    kcadm get authentication/required-actions -r "$V2_REALM" -c
    kcadm get "clients/$client_uuid" -r "$V2_REALM" -c
    kcadm get "clients/$mailer_uuid" -r "$V2_REALM" -c
    kcadm get "clients/$client_uuid/default-client-scopes" -r "$V2_REALM" -c
    kcadm get "clients/$client_uuid/scope-mappings/clients/$account_uuid" -r "$V2_REALM" -c
    kcadm get "users/$service_user/role-mappings/clients/$skynotify_uuid" -r "$V2_REALM" -c
    kcadm get "clients/$mailer_uuid/scope-mappings/clients/$skynotify_uuid" -r "$V2_REALM" -c
    for scope_uuid in $(v2_scope_uuid account-center-account-api) $(v2_scope_uuid account-center-core-claims) $(v2_scope_uuid skyapp-account-center-audience); do
      kcadm get "client-scopes/$scope_uuid" -r "$V2_REALM" -c
      kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r "$V2_REALM" -c
    done
    lca_state_snapshot
    ap_state_snapshot
    cr_state_snapshot
    sr_state_snapshot
    csr_state_snapshot
    kcadm get authentication/flows -r "$V2_REALM" -c
  } | jq -S -c '.'
}

stage_v2_assert_token_contract() {
  CURRENT_STAGE='v2 access token audience and sky_authorization contract'
  local payload=$1
  json_assert "$payload" \
    '((.aud | if type == "array" then . else [.] end) | sort) == ["account", "core", "skynotify"]' \
    'access token audience is not exactly account, core and skynotify'
  json_assert "$payload" \
    '.sky_authorization.core.roles == ["url:create"]' \
    'sky_authorization does not carry the fixture client role'
  json_assert "$payload" \
    '(.resource_access.core == null) and ((.resource_access | keys) == ["account"]) and (.realm_access == null)' \
    'access token leaks core roles or realm roles'
  json_assert "$payload" \
    '((.resource_access.account.roles | index("manage-account")) != null) and ((.resource_access.account.roles | index("view-profile")) != null) and ((.resource_access.account.roles | index("manage-account-links")) != null)' \
    'access token lacks the account roles'
  # SkyNotify's person endpoints refuse a token carrying client_id (a service account's, azp =
  # client_id: 403 auth.person_required); a person's token must not carry one.
  json_assert "$payload" 'has("client_id") | not' 'the person access token carries client_id'
}

# fullScopeAllowed=false is what keeps a my. token out of Keycloak Admin REST: AdminAuth
# authorizes with user.hasRole(role) && client.hasScope(role), and client.hasScope is true
# for every role once full scope is on. The fixture person receives view-users; the positive
# control shows that a full-scope token would open Admin REST, the reconciled client's token
# is refused and its sky_authorization view still names no management client.
# Keycloak 26.8.2 also refuses (401) a token without the client scope kc-admin-api (its Admin API
# audience and scope name), which account-center never has. To test the role scope on its own, the
# positive control and the first refusal run with kc-admin-api lent to account-center as a default
# scope (removed again before the contract token below): full scope opens Admin REST (200), the
# reconciled role scope refuses it (403). The reconciled client's own token gets 401.
stage_v2_admin_rest_is_not_reachable_with_account_center_tokens() {
  CURRENT_STAGE='v2 Admin REST refuses account-center tokens of a realm-management role holder'
  local client_secret=$1
  local client_uuid realm_management_uuid role_body status admin_api_scope
  client_uuid=$(v2_client_uuid account-center)
  realm_management_uuid=$(v2_client_uuid realm-management)
  role_body=$(v2_role_body "$realm_management_uuid" view-users)
  [[ $(jq length <<<"$role_body") == 1 ]] || fail 'realm-management view-users role is missing'
  admin_api_scope=$(v2_scope_uuid kc-admin-api)
  [[ -n $admin_api_scope && $admin_api_scope != *$'\n'* ]] \
    || fail 'the realm has no single kc-admin-api client scope'
  kcadm get "clients/$client_uuid/default-client-scopes" -r "$V2_REALM" -c \
    | jq -e --arg id "$admin_api_scope" 'all(.[]; .id != $id)' >/dev/null \
    || fail 'account-center already has the kc-admin-api client scope'
  kcadm create "users/$V2_FIXTURE_USER_UUID/role-mappings/clients/$realm_management_uuid" \
    -r "$V2_REALM" -b "$role_body" >/dev/null

  kcadm update "clients/$client_uuid/default-client-scopes/$admin_api_scope" -r "$V2_REALM" -n -b '{}' >/dev/null
  kcadm update "clients/$client_uuid" -r "$V2_REALM" -s fullScopeAllowed=true >/dev/null
  v2_login_account_center full-scope fixture-password-change-me "$client_secret"
  status=$(v2_admin_rest_status "$V2_ACCESS_TOKEN" 'users?max=1')
  kcadm update "clients/$client_uuid" -r "$V2_REALM" -s fullScopeAllowed=false >/dev/null
  [[ $status == 200 ]] \
    || fail "positive control: a full-scope account-center token did not open Admin REST (HTTP $status)"

  v2_login_account_center reconciled-admin-api fixture-password-change-me "$client_secret"
  kcadm delete "clients/$client_uuid/default-client-scopes/$admin_api_scope" -r "$V2_REALM" >/dev/null
  kcadm get "clients/$client_uuid/default-client-scopes" -r "$V2_REALM" -c \
    | jq -e --arg id "$admin_api_scope" 'all(.[]; .id != $id)' >/dev/null \
    || fail 'the kc-admin-api client scope lent to account-center was not removed'
  status=$(v2_admin_rest_status "$V2_ACCESS_TOKEN" 'users?max=1')
  [[ $status == 403 ]] \
    || fail "Admin REST accepted an account-center token of a view-users holder (HTTP $status)"
  status=$(v2_admin_rest_status "$V2_ACCESS_TOKEN" 'users/count')
  [[ $status == 403 ]] \
    || fail "Admin REST user count accepted an account-center token of a view-users holder (HTTP $status)"

  v2_login_account_center reconciled fixture-password-change-me "$client_secret"
  status=$(v2_admin_rest_status "$V2_ACCESS_TOKEN" 'users?max=1')
  [[ $status == 401 ]] \
    || fail "Admin REST took an account-center token without kc-admin-api (HTTP $status, want 401)"
  json_assert "$V2_ACCESS_PAYLOAD" \
    '.sky_authorization == {"core": {"roles": ["url:create"]}} and (.sky_authorization | has("realm-management") | not)' \
    'sky_authorization must list the core roles and never the realm-management client'
  json_assert "$V2_ACCESS_PAYLOAD" \
    '((.aud | if type == "array" then . else [.] end) | sort) == ["account", "core", "skynotify"] and (.resource_access | keys) == ["account"] and .realm_access == null' \
    'the view-users holder token widened its audience or roles'
  kcadm delete "users/$V2_FIXTURE_USER_UUID/role-mappings/clients/$realm_management_uuid" \
    -r "$V2_REALM" -b "$role_body" >/dev/null
  [[ $(kcadm get "users/$V2_FIXTURE_USER_UUID/role-mappings/clients/$realm_management_uuid" \
    -r "$V2_REALM" -c | jq length) == 0 ]] \
    || fail 'view-users was not removed from the fixture person'
}

# sky_authorization is an access token claim: absent from the ID token and userinfo, present
# in the introspection response the resource servers read. Keycloak 26.7 answers introspection
# only to a client in the token audience, so the core resource server introspects with its own
# secret; account-center itself (not an audience) must keep getting active=false.
stage_v2_assert_claim_surfaces() {
  CURRENT_STAGE='v2 sky_authorization claim surfaces'
  local access_token=$1 id_payload=$2 client_secret=$3 userinfo introspection core_uuid core_secret
  json_assert "$id_payload" '.sky_authorization == null' 'sky_authorization leaked into the ID token'
  userinfo=$(curl --fail --silent --show-error \
    -H "Authorization: Bearer $access_token" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/userinfo")
  json_assert "$userinfo" '.sub == $sub and .sky_authorization == null' \
    'sky_authorization leaked into userinfo' --arg sub "$V2_FIXTURE_USER_UUID"
  core_uuid=$(v2_client_uuid core)
  kcadm create "clients/$core_uuid/client-secret" -r "$V2_REALM" >/dev/null 2>&1
  core_secret=$(kcadm get "clients/$core_uuid/client-secret" -r "$V2_REALM" -c | jq -r .value)
  [[ -n $core_secret && $core_secret != null ]] || fail 'the core fixture client has no secret to introspect with'
  introspection=$(curl --fail --silent --show-error \
    --user "core:$core_secret" \
    --data-urlencode "token=$access_token" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/token/introspect")
  json_assert "$introspection" \
    '.active == true and .sky_authorization == {"core": {"roles": ["url:create"]}}' \
    'introspection by the core resource server does not carry sky_authorization'
  introspection=$(curl --fail --silent --show-error \
    --user "account-center:$client_secret" \
    --data-urlencode "token=$access_token" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/token/introspect")
  json_assert "$introspection" '.active == false and .sky_authorization == null' \
    'introspection answered a client outside the token audience'
}

# core keeps a person's university, department and faculty in step with the YTÜ login from
# any token that carries the university and department claims (C2). Account Center's own
# access token carries them through the account-center-core-claims scope, from the user
# attributes, as plain strings like the realm's department_ve_university_to_jwt scope: in the
# access token and in core's introspection answer, never in the ID token or userinfo. A person
# without the attributes gets neither claim, so core never reads an empty value as a change.
stage_v2_assert_ytu_claims() {
  CURRENT_STAGE='v2 university and department claims of account-center tokens'
  local client_secret=$1
  local university='Yıldız Teknik Üniversitesi' department='Bilgisayar Mühendisliği'
  local stale_user user_uuid password userinfo core_uuid core_secret introspection
  v2_login_account_center ytu-absent fixture-password-change-me "$client_secret"
  json_assert "$V2_ACCESS_PAYLOAD" '(has("university") or has("department")) | not' \
    'the access token of a person without YTÜ attributes carries university or department'

  while IFS= read -r stale_user; do
    [[ -n $stale_user ]] || continue
    kcadm delete "users/$stale_user" -r "$V2_REALM" >/dev/null
  done < <(kcadm get users -r "$V2_REALM" -c -q username=ytu-claims-fixture -q exact=true | jq -r '.[].id')
  password=$(openssl rand -base64 24 | tr -d '\n')
  user_uuid=$(jq -n \
    --arg password "$password" --arg university "$university" --arg department "$department" \
    '{username: "ytu-claims-fixture", enabled: true, emailVerified: true,
      firstName: "Ytu", lastName: "Fixture", email: "ytu-claims-fixture@example.invalid",
      attributes: {university: [$university], department: [$department]},
      credentials: [{type: "password", value: $password, temporary: false}]}' \
    | kcadm create users -r "$V2_REALM" -i -f -)
  [[ -n $user_uuid ]] || fail 'the YTÜ claims fixture person was not created'
  json_assert "$(kcadm get "users/$user_uuid" -r "$V2_REALM" -c)" \
    '.attributes.university == [$university] and .attributes.department == [$department]' \
    'the YTÜ claims fixture person does not hold the university and department attributes' \
    --arg university "$university" --arg department "$department"

  v2_login_account_center ytu-present "$password" "$client_secret" ytu-claims-fixture
  json_assert "$V2_ACCESS_PAYLOAD" \
    '.university == $university and .department == $department' \
    'the account-center access token does not carry university and department as plain strings' \
    --arg university "$university" --arg department "$department"
  json_assert "$V2_ID_PAYLOAD" '(has("university") or has("department")) | not' \
    'university or department leaked into the account-center ID token'
  userinfo=$(curl --fail --silent --show-error \
    -H "Authorization: Bearer $V2_ACCESS_TOKEN" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/userinfo")
  json_assert "$userinfo" '.sub == $sub and ((has("university") or has("department")) | not)' \
    'university or department leaked into userinfo' --arg sub "$user_uuid"
  core_uuid=$(v2_client_uuid core)
  core_secret=$(kcadm get "clients/$core_uuid/client-secret" -r "$V2_REALM" -c | jq -r .value)
  [[ -n $core_secret && $core_secret != null ]] || fail 'the core fixture client has no secret to introspect with'
  introspection=$(curl --fail --silent --show-error \
    --user "core:$core_secret" \
    --data-urlencode "token=$V2_ACCESS_TOKEN" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/token/introspect")
  json_assert "$introspection" \
    '.active == true and .university == $university and .department == $department' \
    'introspection by the core resource server does not carry university and department' \
    --arg university "$university" --arg department "$department"
  kcadm delete "users/$user_uuid" -r "$V2_REALM" >/dev/null
}

# One passkey registered through Keycloak's own login page with a Chromium virtual
# authenticator, after the relying party id switched back to the harness value.
v2_register_passkey_after_switch() {
  local client_secret=$1 config_file="$TEST_STATE_DIR/passkey-register.json"
  jq -n \
    --arg baseUrl 'http://localhost:18080' \
    --arg realm "$V2_REALM" \
    --arg callbackUrl 'https://my.yildizskylab.com/api/auth/callback' \
    --arg clientId 'account-center' \
    --arg clientSecret "$client_secret" \
    --arg username 'account-fixture' \
    --arg password 'fixture-password-change-me' \
    '{baseUrl: $baseUrl, realm: $realm, callbackUrl: $callbackUrl, clientId: $clientId, clientSecret: $clientSecret, username: $username, password: $password}' \
    >"$config_file"
  chmod 0600 "$config_file"
  (
    cd "$SCRIPT_DIR/../theme"
    PASSKEY_REGISTER_CONFIG="$config_file" \
      npx --no-install playwright test \
        --config=playwright.integration.config.ts \
        tests/integration/passkey-register.spec.ts
  )
}

# The Chromium stage registered a passkey under the current relying party id. The realm then
# switches its relying party id away and back through the reconciler (each switch is recorded,
# the latest wins), a second passkey is registered after the last switch, and the cleanup must
# delete exactly the passkeys registered before that switch: never with a later cutover, never
# silently when a deletion fails.
# ---------------------------------------------------------------------------
# K5 (ADR-0045): Keycloak's system mails are templated in SkyNotify and sent by it,
# with the realm's own SMTP as the fallback. The fixture `skynotify` service is both
# the SkyNotify single-mail task API and the SMTP sink the fallback delivers to, so
# one stage proves the whole path: the real keycloak-mailer service account obtains
# a real client-credentials token against this Keycloak, the sender posts the mapped
# template key with every variable, and a refused mail still reaches the recipient.
# ---------------------------------------------------------------------------
skynotify_fixture_records() {
  "${COMPOSE[@]}" logs --no-color --no-log-prefix skynotify 2>/dev/null \
    | sed -n 's/^SKYNOTIFY_FIXTURE //p'
}

# Prints the last fixture record of $1 for recipient $2, waiting for it to arrive.
skynotify_await_record() {
  local event=$1 recipient=$2 attempt record
  for attempt in $(seq 1 45); do
    record=$(skynotify_fixture_records \
      | jq -c --arg event "$event" --arg recipient "$recipient" \
        'select(.event == $event and ((.recipient_email // (.recipients // [])[0]) == $recipient))' \
      | tail -n 1)
    if [[ -n $record ]]; then
      printf '%s\n' "$record"
      return 0
    fi
    sleep 1
  done
  return 1
}

skynotify_send_verify_email() {
  local user_uuid=$1
  kcadm update "users/$user_uuid/send-verify-email" -r "$V2_REALM" -n -b '{}' >/dev/null
}

skynotify_create_user() {
  local username=$1 address=$2
  kcadm create users -r "$V2_REALM" -i \
    -s "username=$username" -s enabled=true -s emailVerified=false \
    -s firstName=Sky -s lastName=Notify -s "email=$address"
}

stage_k5_system_mail_through_skynotify() {
  CURRENT_STAGE='K5 Keycloak system mail through SkyNotify'
  local mailer_uuid secret realm_display sent_uuid missing_uuid fallback_uuid
  local task keycloak_log smtp_record posted user_uuid

  mailer_uuid=$(v2_client_uuid keycloak-mailer)
  secret=$(kcadm get "clients/$mailer_uuid/client-secret" -r "$V2_REALM" -c | jq -r .value)
  [[ -n $secret && $secret != null ]] \
    || fail 'keycloak-mailer secret is not readable for the SkyNotify sender'
  printf '%s\n' "$secret" >"$skynotify_dir/client.secret"
  chmod 0644 "$skynotify_dir/client.secret"

  realm_display=$(kcadm get "realms/$V2_REALM" -c | jq -r '.displayName // ""')
  [[ -n $realm_display ]] || fail 'the fixture realm has no display name to send to SkyNotify'
  # The fallback must genuinely deliver, so the realm points at the fixture SMTP sink.
  kcadm update "realms/$V2_REALM" \
    -s smtpServer.host=skynotify \
    -s smtpServer.port=1025 \
    -s smtpServer.from=noreply@yildizskylab.com \
    -s 'smtpServer.fromDisplayName=SKY LAB' \
    -s smtpServer.ssl=false \
    -s smtpServer.starttls=false \
    -s smtpServer.auth=false >/dev/null

  # --- the mapped mail leaves through SkyNotify -------------------------------------------
  sent_uuid=$(skynotify_create_user skynotify-fixture skynotify-fixture@example.invalid)
  skynotify_send_verify_email "$sent_uuid"
  task=$(skynotify_await_record mail_task skynotify-fixture@example.invalid) \
    || fail 'SkyNotify fixture did not receive the verify-email mail task'
  json_assert "$task" '.template_key == "keycloak.verify-email"' \
    'the verify-email mail did not carry the mapped SkyNotify template key'
  json_assert "$task" '.recipient_full_name == "Sky Notify"' \
    'the mail task did not name the recipient'
  json_assert "$task" '.missing_variables == []' \
    'SkyNotify would render <no value>: a body variable was omitted'
  json_assert "$task" \
    '(.body_variables | keys | sort) == ["code","codeExpirationMinutes","firstName","link","linkExpirationMinutes","purpose","realmDisplayName","subjectKey","username"]' \
    'the mail task did not carry exactly the nine agreed body variables'
  json_assert "$task" '.body_variables.code == "" and .body_variables.codeExpirationMinutes == "" and .body_variables.purpose == ""' \
    'a link mail must send the code variables empty'
  json_assert "$task" \
    '.body_variables.subjectKey == "emailVerificationSubject" and .body_variables.firstName == "Sky" and .body_variables.username == "skynotify-fixture"' \
    'the mail task body variables differ from the Keycloak mail'
  json_assert "$task" '.body_variables.realmDisplayName == $display' \
    'the mail task did not carry the realm display name' --arg display "$realm_display"
  json_assert "$task" \
    '(.body_variables.link | contains("/realms/e-skylab-test/login-actions/action-token")) and (.body_variables.linkExpirationMinutes | test("^[0-9]+$"))' \
    'the mail task did not carry the action link and its expiration'
  json_assert "$task" \
    '.azp == "keycloak-mailer" and (.roles | sort) == ["skynotify:access", "skynotify:mails:send"]' \
    'the mail task was not authorized by the keycloak-mailer service account'
  posted=$(skynotify_fixture_records | jq -c 'select(.event == "mail_task")' | wc -l | tr -d ' ')
  [[ $posted == 1 ]] || fail "the verify-email mail reached SkyNotify $posted times instead of once"
  [[ -z $(skynotify_fixture_records | jq -c 'select(.event == "smtp_message")') ]] \
    || fail 'an accepted mail was also delivered over SMTP'

  # --- an archived or unknown template key falls back, it does not vanish ---------------
  missing_uuid=$(skynotify_create_user skynotify-missing-fixture skynotify-missing@example.invalid)
  skynotify_send_verify_email "$missing_uuid"
  skynotify_await_record smtp_message skynotify-missing@example.invalid >/dev/null \
    || fail 'a mail SkyNotify answered 404 for never reached the recipient'

  # --- an unavailable SkyNotify falls back ------------------------------------------------
  fallback_uuid=$(skynotify_create_user skynotify-fallback-fixture skynotify-fallback@example.invalid)
  skynotify_send_verify_email "$fallback_uuid"
  smtp_record=$(skynotify_await_record smtp_message skynotify-fallback@example.invalid) \
    || fail 'the SMTP fallback did not deliver the mail SkyNotify refused'
  json_assert "$smtp_record" '.bytes > 0' 'the fallback delivered an empty message'

  keycloak_log=$("${COMPOSE[@]}" logs --no-color --no-log-prefix keycloak 2>/dev/null \
    | grep -F 'skynotify_' || true)
  grep -Fq 'skynotify_fallback reason=template_missing template=keycloak.verify-email' \
    <<<"$keycloak_log" \
    || { printf '%s\n' "$keycloak_log" >&2; fail 'the 404 fallback did not record its own reason'; }
  grep -Fq 'skynotify_fallback reason=unavailable template=keycloak.verify-email' \
    <<<"$keycloak_log" \
    || { printf '%s\n' "$keycloak_log" >&2; fail 'the 500 fallback did not record its own reason'; }
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    [[ $line != *"@example.invalid"* ]] || fail 'a skynotify log line carried a recipient address'
    [[ $line != *"login-actions/action-token"* ]] || fail 'a skynotify log line carried an action link'
    [[ $line != *"$secret"* ]] || fail 'a skynotify log line carried the client secret'
  done <<<"$keycloak_log"
  [[ $(skynotify_fixture_records | jq -c 'select(.event == "mail_task")' | wc -l | tr -d ' ') == 3 ]] \
    || fail 'SkyNotify did not receive exactly the three triggered mails'

  # Leave the realm and its users exactly as this stage found them.
  for user_uuid in "$sent_uuid" "$missing_uuid" "$fallback_uuid"; do
    kcadm delete "users/$user_uuid" -r "$V2_REALM" >/dev/null
  done
  kcadm update "realms/$V2_REALM" -s 'smtpServer={}' >/dev/null
  unset secret
}

stage_v2_passkey_cleanup() {
  CURRENT_STAGE='v2 legacy passkey cleanup around a relying party id switch'
  local client_secret=$1
  local legacy_ids legacy_count switched_before switched_away switched_back output all_ids survivor_ids
  legacy_ids=$(v2_fixture_passkey_ids)
  legacy_count=$(grep -c . <<<"$legacy_ids" || true)
  [[ $legacy_count -ge 1 ]] || fail 'the Chromium stage left no passwordless credential to clean up'
  switched_before=$(v2_switch_attribute)
  [[ $switched_before =~ $V2_ISO_UTC ]] \
    || fail "realm attribute $V2_SWITCH_ATTRIBUTE is missing or malformed: '$switched_before'"

  # A cutover later than the recorded switch would delete valid passkeys: refused, even dry.
  sleep 2
  if v2_cleanup_legacy_passkeys --cutover "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$TEST_STATE_DIR/cleanup-late-cutover.log"; then
    cat "$TEST_STATE_DIR/cleanup-late-cutover.log" >&2
    fail 'cleanup accepted a --cutover later than the recorded relying party id switch'
  fi
  grep -Fq "is later than the recorded relying party id switch $switched_before (realm attribute $V2_SWITCH_ATTRIBUTE)" \
    "$TEST_STATE_DIR/cleanup-late-cutover.log" \
    || { cat "$TEST_STATE_DIR/cleanup-late-cutover.log" >&2; fail 'cleanup did not explain the refused late cutover'; }

  "${COMPOSE[@]}" run --rm --no-deps \
    -e KEYCLOAK_PASSKEY_RP_ID=switch.invalid \
    -e KEYCLOAK_PASSKEY_EXTRA_ORIGINS=http://switch.invalid \
    keycloak-config >"$TEST_STATE_DIR/reconcile-switch-away.log" 2>&1
  grep -Fq "passkey relying party id switches from 'localhost' to 'switch.invalid'" \
    "$TEST_STATE_DIR/reconcile-switch-away.log" \
    || fail 'reconciler did not report the relying party id switch away from localhost'
  switched_away=$(v2_switch_attribute)
  [[ $switched_away =~ $V2_ISO_UTC && $switched_away > $switched_before ]] \
    || fail "the switch away did not advance $V2_SWITCH_ATTRIBUTE ($switched_before -> $switched_away)"
  sleep 2
  "${COMPOSE[@]}" run --rm --no-deps keycloak-config >"$TEST_STATE_DIR/reconcile-switch-back.log" 2>&1
  grep -Fq "passkey relying party id switches from 'switch.invalid' to 'localhost'" \
    "$TEST_STATE_DIR/reconcile-switch-back.log" \
    || fail 'reconciler did not report the relying party id switch back to localhost'
  switched_back=$(v2_switch_attribute)
  [[ $switched_back =~ $V2_ISO_UTC && $switched_back > $switched_away ]] \
    || fail "the switch back did not advance $V2_SWITCH_ATTRIBUTE ($switched_away -> $switched_back)"
  json_assert "$(kcadm get "realms/$V2_REALM" -c)" \
    '.webAuthnPolicyPasswordlessRpId == "localhost" and .webAuthnPolicyPasswordlessExtraOrigins == ["http://localhost:18080"] and .attributes["harness.keep"] == "kept"' \
    'the switch back did not restore the harness passkey policy or dropped a foreign attribute'

  # Dry run with the recorded cutover: every pre-switch passkey is counted, nothing is deleted.
  output=$(v2_cleanup_legacy_passkeys)
  grep -Fq "cutover=$switched_back cutoverSource=realmAttribute mode=dry-run" <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'cleanup dry run did not take the recorded switch as its cutover'; }
  grep -Fq "passkeysBeforeCutover=$legacy_count passkeysDeleted=0 passkeysDeleteFailed=0" <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'cleanup dry run did not count the pre-switch passkeys without deleting them'; }
  grep -Fq 'Dry run: nothing was deleted.' <<<"$output" \
    || fail 'cleanup dry run did not announce itself'
  [[ $output != *account-fixture* && $output != *"$V2_FIXTURE_USER_UUID"* ]] \
    || fail 'cleanup output must not print user identifiers'
  [[ $(v2_fixture_passkey_ids) == "$legacy_ids" ]] || fail 'cleanup dry run changed the credentials'

  v2_register_passkey_after_switch "$client_secret"
  all_ids=$(v2_fixture_passkey_ids)
  [[ $(grep -c . <<<"$all_ids") == $((legacy_count + 1)) ]] \
    || fail 'the post-switch registration did not add exactly one passkey'
  survivor_ids=$(comm -13 <(printf '%s\n' "$legacy_ids") <(printf '%s\n' "$all_ids"))
  [[ $(grep -c . <<<"$survivor_ids") == 1 ]] || fail 'the post-switch passkey could not be told apart'

  # Without the statement that the security notices are off, --apply deletes nothing.
  if output=$(v2_cleanup_legacy_passkeys --apply); then
    printf '%s\n' "$output" >&2
    fail 'cleanup deleted without --notices-off'
  fi
  grep -Fq 're-run with --apply --notices-off. Nothing was deleted.' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'cleanup did not say why it refused --apply'; }
  [[ $(v2_fixture_passkey_ids) == "$all_ids" ]] || fail 'a cleanup without --notices-off changed the credentials'

  # Failed deletions are counted, the summary still prints and the exit status is non-zero.
  v2_cleanup_run_options=(
    -e KCADM_BIN=/tmp/kcadm-delete-failure.sh
    -v "$SCRIPT_DIR/kcadm-delete-failure.sh:/tmp/kcadm-delete-failure.sh:ro"
  )
  if v2_cleanup_legacy_passkeys --apply --notices-off >"$TEST_STATE_DIR/cleanup-delete-failure.log"; then
    v2_cleanup_run_options=()
    cat "$TEST_STATE_DIR/cleanup-delete-failure.log" >&2
    fail 'cleanup exited zero although every deletion failed'
  fi
  v2_cleanup_run_options=()
  output=$(cat "$TEST_STATE_DIR/cleanup-delete-failure.log")
  grep -Fq "passkeysBeforeCutover=$legacy_count passkeysDeleted=0 passkeysDeleteFailed=$legacy_count" <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'cleanup did not count the failed deletions in its summary'; }
  grep -Fq "Legacy passkey cleanup is incomplete: $legacy_count deletion(s) failed" <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'cleanup did not report the failed deletions'; }
  [[ $output != *account-fixture* && $output != *"$V2_FIXTURE_USER_UUID"* && $output != *"$(head -n 1 <<<"$legacy_ids")"* ]] \
    || fail 'cleanup failure output must not print user or credential identifiers'
  [[ $(v2_fixture_passkey_ids) == "$all_ids" ]] || fail 'a failed apply run changed the credentials'

  output=$(v2_cleanup_legacy_passkeys --apply --notices-off)
  grep -Fq "cutover=$switched_back cutoverSource=realmAttribute mode=apply" <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'cleanup apply did not take the recorded switch as its cutover'; }
  grep -Fq "passkeysBeforeCutover=$legacy_count passkeysDeleted=$legacy_count passkeysDeleteFailed=0" <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'cleanup apply did not delete exactly the pre-switch passkeys'; }
  grep -Fq 'Legacy passkey cleanup applied.' <<<"$output" || fail 'cleanup apply did not announce itself'
  [[ $(v2_fixture_passkey_ids) == "$survivor_ids" ]] \
    || fail 'the passkey registered after the switch did not survive the cleanup, or a pre-switch one did'

  # Idempotent; an earlier explicit cutover is accepted; later and future cutovers are refused.
  output=$(v2_cleanup_legacy_passkeys --apply --notices-off)
  grep -Fq 'passkeysBeforeCutover=0 passkeysDeleted=0 passkeysDeleteFailed=0' <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'a second cleanup apply found passkeys to delete'; }
  output=$(v2_cleanup_legacy_passkeys --cutover "$switched_before")
  grep -Fq "cutover=$switched_before cutoverSource=argument mode=dry-run" <<<"$output" \
    || { printf '%s\n' "$output" >&2; fail 'cleanup refused an explicit cutover earlier than the recorded switch'; }
  sleep 2
  if v2_cleanup_legacy_passkeys --cutover "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --apply --notices-off >/dev/null; then
    fail 'cleanup accepted a --cutover --apply later than the recorded relying party id switch'
  fi
  if v2_cleanup_legacy_passkeys --cutover 2099-01-01T00:00:00Z >/dev/null; then
    fail 'cleanup accepted a cutover in the future'
  fi
  [[ $(v2_fixture_passkey_ids) == "$survivor_ids" ]] || fail 'a refused cleanup run changed the credentials'
}

# The broker's management API on the host, as the fixture's only RabbitMQ user.
rabbit_api() {
  curl --fail --silent --show-error --user keycloak:integration-rabbit-password "$@"
}

# Provision the RabbitMQ topology expected by the provider, then prove on Keycloak 26.8.3 what the
# provider publishes (RabbitMQ R07, ADR-0071 decision 8, docs/keycloak-events-to-rabbitmq.md). Every
# group ends with it.
#   - Only the event catalog leaves Keycloak: a realm update (an admin event outside it) is not
#     published, a user created by the Admin API (USER CREATE) is, and nothing else arrives; of the
#     group events GROUP DELETE and the user's GROUP_MEMBERSHIP CREATE and DELETE (stages below).
#   - The body is identifiers only: exactly id, realmId, resourceType, operationType, resourcePath
#     and time; not the representation (admin event details are on in the fixture realm, so
#     Keycloak hands the provider the whole user with its address and names), not the author, not
#     the IP; no Java type header. message-id and the body's id are the id Keycloak stored for the
#     admin event.
# The user events are measured elsewhere: REGISTER of a sign-up by e-mail code in
# tests/sign-up-by-email-code.sh, the credential events in stage_rabbitmq_credential_events (spi group).
# keycloak-to-rabbit 3.3.0 and later publish from one thread on one channel (3.6.0: the outbox relay's
# confirm channel), so after the group's events the broker holds next to none; a provider that leaked
# one per event would hold dozens.
stage_rabbitmq_provider_contract() {
  CURRENT_STAGE='RabbitMQ provider contract'
  local attempt message_count channel_count provider_names user_uuid messages stored_id connections
  local address=rabbitmq-contract@example.invalid
  rabbit_api -X PUT -H 'content-type: application/json' \
    -d '{"type":"topic","durable":true,"auto_delete":false,"internal":false,"arguments":{}}' \
    http://localhost:15673/api/exchanges/%2F/keycloak.events >/dev/null
  # 3.6.0: the catalog events of the earlier stages wait in the outbox, retried, while keycloak.events
  # did not exist (the broker closed the channel, 404) or no queue took them (returned); they would
  # reach this stage's queue now. The contract measures this stage's events only, so they go first
  # (a DELETE waits for a pass in flight). In production keycloak.events is ops topology from the
  # start and its alternate exchange takes what no queue binds.
  "${COMPOSE[@]}" exec -T postgres psql -U keycloak -d keycloak -qtAc 'DELETE FROM sky_event_outbox' >/dev/null \
    || fail 'the events of the earlier stages could not be cleared from the outbox'
  rabbit_api -X PUT -H 'content-type: application/json' \
    -d '{"durable":false,"auto_delete":true,"arguments":{}}' \
    http://localhost:15673/api/queues/%2F/keycloak-foundation-test >/dev/null
  rabbit_api -X POST -H 'content-type: application/json' \
    -d '{"routing_key":"KK.EVENT.#","arguments":{}}' \
    http://localhost:15673/api/bindings/%2F/e/keycloak.events/q/keycloak-foundation-test >/dev/null

  kcadm update realms/e-skylab-test -s displayName='SKY LAB integration event' >/dev/null
  user_uuid=$(kcadm create users -r e-skylab-test -i \
    -s username=rabbitmq-contract -s enabled=true -s emailVerified=true \
    -s firstName=Rabbit -s lastName=Contract -s "email=$address")
  [[ -n $user_uuid ]] || fail 'the RabbitMQ contract user was not created'
  for attempt in $(seq 1 30); do
    message_count=$(rabbit_api http://localhost:15673/api/queues/%2F/keycloak-foundation-test | jq -r '.messages // 0')
    if [[ ${message_count:-0} -gt 0 ]]; then
      break
    fi
    sleep 1
  done
  [[ ${message_count:-0} -gt 0 ]] || fail "RabbitMQ provider did not publish the Keycloak admin event"
  # 3.5.0: Keycloak reaches the broker over TLS only (KK_TO_RMQ_USE_TLS, the default port 5671, the
  # name rabbitmq verified against tests/rabbitmq-tls.sh's CA). The fixture's plain 5672 stays open,
  # so a plain connection would show here; the harness itself talks to the management API only.
  for attempt in $(seq 1 10); do
    connections=$(rabbit_api http://localhost:15673/api/connections)
    jq -e 'length > 0' <<<"$connections" >/dev/null && break
    sleep 1
  done
  json_assert "$connections" 'length > 0 and all(.[]; .ssl == true)' \
    "the RabbitMQ provider is not connected over TLS: $(jq -c '[.[] | {ssl, port}]' <<<"$connections")"
  # ... and says so where ops looks (3.5.0): its INFO line and Keycloak's metrics.
  # (read whole first: grep -q leaving early would end curl with SIGPIPE under pipefail)
  local connected_metrics
  connected_metrics=$(curl --fail --silent --show-error http://localhost:19000/metrics) \
    || fail 'Keycloak metrics (management port, /metrics) did not answer'
  grep -Eq '^keycloak_to_rabbitmq_connected 1' <<<"$connected_metrics" \
    || fail 'Keycloak metrics do not show the provider connected (keycloak_to_rabbitmq_connected)'
  "${COMPOSE[@]}" logs --no-color keycloak 2>&1 | grep -F 'keycloak-to-rabbitmq connected to the broker' >/dev/null \
    || fail 'the provider did not log its connection to the broker'
  # Anything else the provider would publish has arrived by now: the realm update came first.
  sleep 2
  messages=$(rabbit_api -X POST -H 'content-type: application/json' \
    -d '{"count":50,"ackmode":"ack_requeue_false","encoding":"auto"}' \
    http://localhost:15673/api/queues/%2F/keycloak-foundation-test/get)
  json_assert "$messages" 'length == 1 and .[0].routing_key == "KK.EVENT.ADMIN.e-skylab-test.SUCCESS.USER.CREATE"' \
    "the provider published other than the one USER CREATE: $(jq -c '[.[].routing_key]' <<<"$messages")"
  json_assert "$messages" \
    '.[0] as $m | ($m.payload | fromjson) as $b
      | ($b | keys) == ["id", "operationType", "realmId", "resourcePath", "resourceType", "time"]
      and $b.resourceType == "USER" and $b.operationType == "CREATE" and $b.resourcePath == ("users/" + $user)
      and ($b.time | type) == "number" and $m.properties.message_id == $b.id
      and $m.properties.app_id == "Keycloak" and $m.properties.delivery_mode == 2
      and (($m.properties.headers // {}) | has("__TypeId__") | not)' \
    'the USER CREATE message is not the identifiers-only body with its id as message-id' --arg user "$user_uuid"
  # 3.4.0: a CloudEvent in the AMQP binding's binary mode (rabbitmq-provider/asyncapi.json).
  json_assert "$messages" \
    '.[0] as $m | ($m.payload | fromjson) as $b | $m.properties.headers as $h
      | $m.properties.content_type == "application/json"
      and $h.cloudEvents_specversion == "1.0" and $h.cloudEvents_id == $b.id
      and $h.cloudEvents_source == "https://e.yildizskylab.com/realms/e-skylab-test"
      and $h.cloudEvents_type == "com.yildizskylab.keycloak.admin.user.create"
      and $h.cloudEvents_subject == ("users/" + $user)
      and $h.cloudEvents_dataschema == "tag:yildizskylab.com,2026:schema:keycloak.admin-event:1"
      and ($h.cloudEvents_time | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$"))' \
    'the USER CREATE message is not a CloudEvent in binary mode' --arg user "$user_uuid"
  if jq -r '.[0].payload' <<<"$messages" | grep -Fq -e "$address" -e Rabbit -e Contract -e rabbitmq-contract -e 172. -e 127.0.0.1; then
    fail 'the USER CREATE message carries the address, a name, the username or an IP'
  fi
  stored_id=$(kcadm get admin-events -r e-skylab-test -q operationTypes=CREATE -q resourceTypes=USER \
    -q "resourcePath=users/$user_uuid" -c | jq -r 'if length == 1 then .[0].id else empty end')
  [[ -n $stored_id && $stored_id == "$(jq -r '.[0].properties.message_id' <<<"$messages")" ]] \
    || fail 'the message-id is not the id Keycloak stored for the admin event'

  stage_rabbitmq_group_delete_contract
  stage_rabbitmq_group_membership_contract "$user_uuid" "$address"

  channel_count=$(rabbit_api http://localhost:15673/api/channels | jq 'length')
  [[ $channel_count -le 10 ]] \
    || fail "the RabbitMQ provider holds $channel_count open channels after the run (leaked channels)"

  provider_names=$("${COMPOSE[@]}" exec -T keycloak sh -c \
    "find /opt/keycloak/providers -maxdepth 1 -type f -name '*.jar' -printf '%f\\n' | sort")
  [[ $(grep -c '^e-skylab-spi-' <<<"$provider_names") == 1 ]] || fail "runtime does not contain exactly one SKY LAB SPI"
  [[ $(grep -c '^e-skylab-theme-' <<<"$provider_names") == 1 ]] || fail "runtime does not contain exactly one SKY LAB theme"
  [[ $(grep -c '^keycloak-to-rabbit-' <<<"$provider_names") == 1 ]] || fail "runtime does not contain exactly one RabbitMQ provider"
}

# rabbit_queue_get: takes (and acknowledges) every message of the contract queue.
rabbit_queue_get() {
  rabbit_api -X POST -H 'content-type: application/json' \
    -d '{"count":50,"ackmode":"ack_requeue_false","encoding":"auto"}' \
    http://localhost:15673/api/queues/%2F/keycloak-foundation-test/get
}

# The credential events (keycloak-to-rabbit 3.7.0): UPDATE_CREDENTIAL and REMOVE_CREDENTIAL, from which
# core tells the person that a password, an authenticator app or a passkey of theirs changed. The queue
# is opened before the stages that change credentials the way people do and read after them: Keycloak's
# own pages (real-keycloak.spec.ts), the password reset by e-mail, the account SPI
# (sky-account-contract.sh) and the passkey ceremony. Measured:
#   - every UPDATE_CREDENTIAL and REMOVE_CREDENTIAL Keycloak stored meanwhile arrives exactly once,
#     under its id, with the kind of credential, and no other one does;
#   - the deprecated twins and the refused tries (Keycloak stored some of both) do not arrive;
#   - a password set by the Admin API (the stages do that too) is no credential event, and no
#     USER ACTION admin event leaves Keycloak;
#   - the bodies hold no detail of the credential.
CREDENTIAL_EVENTS_QUEUE=http://localhost:15673/api/queues/%2F/keycloak-credential-test

# stored_user_events TYPE: the realm's stored events of one type, a JSON array.
stored_user_events() {
  kcadm get events -r e-skylab-test -c -q "type=$1" -q max=1000
}

rabbitmq_credential_events_open() {
  CURRENT_STAGE='RabbitMQ provider: credential events, queue'
  local key
  # The rows of the earlier stages found no queue and wait in the outbox; they would arrive here.
  "${COMPOSE[@]}" exec -T postgres psql -U keycloak -d keycloak -qtAc 'DELETE FROM sky_event_outbox' >/dev/null \
    || fail 'the events of the earlier stages could not be cleared from the outbox'
  CREDENTIAL_EVENTS_BEFORE=$({ stored_user_events UPDATE_CREDENTIAL; stored_user_events REMOVE_CREDENTIAL; } | jq -sc 'add | map(.id)')
  rabbit_api -X PUT -H 'content-type: application/json' -d '{"durable":true,"auto_delete":false,"arguments":{}}' \
    "$CREDENTIAL_EVENTS_QUEUE" >/dev/null
  for key in 'KK.EVENT.CLIENT.e-skylab-test.#' 'KK.EVENT.ADMIN.e-skylab-test.SUCCESS.USER.ACTION'; do
    rabbit_api -X POST -H 'content-type: application/json' \
      -d "$(jq -cn --arg key "$key" '{routing_key: $key, arguments: {}}')" \
      http://localhost:15673/api/bindings/%2F/e/keycloak.events/q/keycloak-credential-test >/dev/null
  done
}

# The person removes a sign-in account of theirs with Keycloak's account API. The link itself is made
# and later stages (sky-account-contract.sh) link and unlink OBS with the Admin API: no user event.
person_removes_sign_in_account() { # person_removes_sign_in_account ACCESS_TOKEN
  CURRENT_STAGE='RabbitMQ provider: the person removes a sign-in account'
  kcadm create identity-provider/instances -r e-skylab-test -s alias=OBS -s providerId=microsoft -s enabled=true \
    -s config.clientId=integration-client -s config.clientSecret=integration-secret >/dev/null
  kcadm create "users/$fixture_user_uuid/federated-identity/OBS" -r e-skylab-test \
    -b '{"identityProvider":"OBS","userId":"ms-object-id-removed","userName":"removed.link@example.invalid"}' >/dev/null
  # Without the Accept header Keycloak answers from the account console, not the account API.
  curl --fail --silent --show-error --request DELETE --header "Authorization: Bearer $1" \
    --header 'Accept: application/json' http://localhost:18080/realms/e-skylab-test/account/linked-accounts/OBS >/dev/null \
    || fail 'the person could not remove the linked account'
  json_assert "$(kcadm get "users/$fixture_user_uuid/federated-identity" -r e-skylab-test -c)" 'length == 0' \
    'the linked account is still there'
  kcadm delete identity-provider/instances/OBS -r e-skylab-test >/dev/null
}

stage_rabbitmq_credential_events() {
  CURRENT_STAGE='RabbitMQ provider: credential events'
  local attempt waiting stored messages value
  for attempt in $(seq 1 60); do
    waiting=$("${COMPOSE[@]}" exec -T postgres psql -U keycloak -d keycloak -tAc \
      "SELECT COUNT(*) FROM sky_event_outbox WHERE routing_key LIKE 'KK.EVENT.CLIENT.%'" | tr -d '[:space:]')
    [[ $waiting == 0 ]] && break
    sleep 1
  done
  [[ $waiting == 0 ]] || fail "$waiting user events still wait in the outbox"
  stored=$({ stored_user_events UPDATE_CREDENTIAL; stored_user_events REMOVE_CREDENTIAL; } \
    | jq -sc --argjson before "$CREDENTIAL_EVENTS_BEFORE" '[add[] | select(.id as $id | $before | index($id) | not)
        | {id, type, userId, clientId, credentialType: .details.credential_type}] | sort_by(.id)')
  messages=$(rabbit_api -X POST -H 'content-type: application/json' \
    -d '{"count":2000,"ackmode":"ack_requeue_false","encoding":"auto"}' "$CREDENTIAL_EVENTS_QUEUE/get")
  rabbit_api -X DELETE "$CREDENTIAL_EVENTS_QUEUE" >/dev/null

  # The stages did change credentials of every kind, on Keycloak's pages and through the account SPI.
  json_assert "$stored" '[.[] | .type + " " + (.credentialType // "-")] | unique
      | contains(["REMOVE_CREDENTIAL otp", "REMOVE_CREDENTIAL webauthn-passwordless", "UPDATE_CREDENTIAL otp",
          "UPDATE_CREDENTIAL password", "UPDATE_CREDENTIAL webauthn-passwordless"])' \
    "the stages did not make every kind of credential event: $(jq -c 'group_by([.type, .credentialType]) | map([.[0].type, .[0].credentialType, length])' <<<"$stored")"
  json_assert "$(stored_user_events UPDATE_PASSWORD)" 'length > 0' 'Keycloak stored no deprecated twin to tell apart'
  json_assert "$(stored_user_events UPDATE_CREDENTIAL_ERROR)" 'length > 0' 'Keycloak stored no refused try to tell apart'

  json_assert "$messages" '[.[] | select(.routing_key | test("\\.(UPDATE|REMOVE)_CREDENTIAL$")) | .payload | fromjson
      | {id, type, userId, clientId, credentialType}] | sort_by(.id) == $stored' \
    "the credential events on the broker are not the stored ones, once each: $(jq -c '[.[].routing_key] | group_by(.) | map([.[0], length])' <<<"$messages") for $(jq length <<<"$stored") stored" \
    --argjson stored "$stored"
  json_assert "$messages" 'all(.[]; .routing_key | test("^KK\\.EVENT\\.CLIENT\\.e-skylab-test\\.SUCCESS\\.[^.]+\\.(REGISTER|UPDATE_EMAIL|UPDATE_PROFILE|DELETE_ACCOUNT|UPDATE_CREDENTIAL|REMOVE_CREDENTIAL|FEDERATED_IDENTITY_LINK|REMOVE_FEDERATED_IDENTITY)$"))' \
    "a deprecated twin, a refused try or an admin's password reset reached the broker: $(jq -c '[.[].routing_key] | unique' <<<"$messages")"
  json_assert "$messages" '[.[] | select(.routing_key | endswith("_CREDENTIAL"))] | all(.[];
      . as $m | ($m.payload | fromjson) as $b | $m.properties.headers as $h
      | ($b | keys) == ["clientId", "credentialType", "id", "realmId", "time", "type", "userId"]
      and $m.properties.message_id == $b.id and $h.cloudEvents_id == $b.id
      and $h.cloudEvents_type == ("com.yildizskylab.keycloak." + ($b.type | ascii_downcase))
      and $h.cloudEvents_subject == ("users/" + $b.userId)
      and $h.cloudEvents_dataschema == "tag:yildizskylab.com,2026:schema:keycloak.user-event:1")' \
    'a credential event is not the body of the contract with its CloudEvents headers'
  json_assert "$messages" '[.[] | select(.routing_key | endswith("_CREDENTIAL") | not) | .payload | fromjson | has("credentialType")] | any | not' \
    'another user event carries credentialType'
  # The parts that differ, by name only: no id and no value of the body gets into the log.
  value=$(jq -c --arg user "$fixture_user_uuid" '[.[] | select(.routing_key | test("FEDERATED_IDENTITY"))
      | (.payload | fromjson) as $b | {
          routing_key: (.routing_key == "KK.EVENT.CLIENT.e-skylab-test.SUCCESS.account.REMOVE_FEDERATED_IDENTITY"),
          fields: (($b | keys) == ["clientId", "id", "realmId", "time", "type", "userId"]),
          type: ($b.type == "REMOVE_FEDERATED_IDENTITY"),
          clientId: ($b.clientId == "account"),
          userId: ($b.userId == $user),
          message_id: ($b.id == .properties.message_id)}
      | [to_entries[] | select(.value | not) | .key]]' <<<"$messages")
  [[ $value == '[[]]' ]] \
    || fail "not exactly one REMOVE_FEDERATED_IDENTITY, the person's own; for each such message, the parts that differ: $value"
  # The label the account contract gives its authenticator app, an address and the callers' IPs.
  for value in Telefon example.invalid '"172.' 127.0.0.1 credential_id aaguid; do
    if jq -r '.[] | .payload, (.properties.headers | tostring)' <<<"$messages" | grep -Fq -- "$value"; then
      fail "a user event on the broker carries '$value'"
    fi
  done
  printf '    sign-in accounts: the one the person removed, once; the links and removals of the Admin API are no user event\n'
  printf '    credential events: %s, each once under its id; no twin, refused try or admin reset\n' \
    "$(jq -r 'group_by([.type, .credentialType]) | map("\(length) \(.[0].type) \(.[0].credentialType)") | join(", ")' <<<"$stored")"
}

# RabbitMQ events ticket 05 (aday 2): of the group admin events only GROUP DELETE leaves Keycloak.
# A parent and a child group are created and the child renamed (GROUP CREATE, GROUP UPDATE): the
# queue stays empty. The child is deleted with the realm's admin event store switched off: Keycloak
# hands admin events to its listeners whether or not it stores them, so exactly one GROUP.DELETE
# with resourcePath groups/<child> and the identifiers-only body arrives; the group's name and its
# representation do not. The store is switched back on and the parent's delete drained.
stage_rabbitmq_group_delete_contract() {
  CURRENT_STAGE='RabbitMQ provider contract: GROUP DELETE only'
  local parent_uuid child_uuid messages attempt message_count
  parent_uuid=$(kcadm create groups -r e-skylab-test -i -s name=rabbitmq-contract-parent)
  child_uuid=$(kcadm create "groups/$parent_uuid/children" -r e-skylab-test -i -s name=rabbitmq-contract-child)
  [[ -n $parent_uuid && -n $child_uuid ]] || fail 'the RabbitMQ contract groups were not created'
  kcadm update "groups/$child_uuid" -r e-skylab-test -s name=rabbitmq-contract-renamed >/dev/null
  # A GROUP CREATE or UPDATE would have arrived by now (the USER CREATE took well under this).
  sleep 2
  messages=$(rabbit_queue_get)
  json_assert "$messages" 'length == 0' \
    "the provider published a group create or rename: $(jq -c '[.[].routing_key]' <<<"$messages")"

  kcadm update realms/e-skylab-test -s adminEventsEnabled=false >/dev/null
  kcadm delete "groups/$child_uuid" -r e-skylab-test
  kcadm update realms/e-skylab-test -s adminEventsEnabled=true >/dev/null
  for attempt in $(seq 1 30); do
    message_count=$(rabbit_api http://localhost:15673/api/queues/%2F/keycloak-foundation-test | jq -r '.messages // 0')
    [[ ${message_count:-0} -gt 0 ]] && break
    sleep 1
  done
  [[ ${message_count:-0} -gt 0 ]] \
    || fail 'the provider did not publish the GROUP DELETE made while the realm stores no admin events'
  sleep 2
  messages=$(rabbit_queue_get)
  json_assert "$messages" 'length == 1 and .[0].routing_key == "KK.EVENT.ADMIN.e-skylab-test.SUCCESS.GROUP.DELETE"' \
    "the provider published other than the one GROUP DELETE: $(jq -c '[.[].routing_key]' <<<"$messages")"
  json_assert "$messages" \
    '.[0] as $m | ($m.payload | fromjson) as $b
      | ($b | keys) == ["id", "operationType", "realmId", "resourcePath", "resourceType", "time"]
      and $b.resourceType == "GROUP" and $b.operationType == "DELETE" and $b.resourcePath == ("groups/" + $group)
      and $m.properties.message_id == $b.id and $m.properties.delivery_mode == 2' \
    'the GROUP DELETE message is not the identifiers-only body of the deleted group' --arg group "$child_uuid"
  if jq -r '.[0].payload' <<<"$messages" | grep -Fq -e rabbitmq-contract -e representation -e 172. -e 127.0.0.1; then
    fail 'the GROUP DELETE message carries the group name, the representation or an IP'
  fi
  printf '    GROUP CREATE and UPDATE stayed in Keycloak; GROUP DELETE was published with the admin event store off\n'

  kcadm delete "groups/$parent_uuid" -r e-skylab-test
  for attempt in $(seq 1 30); do
    messages=$(rabbit_queue_get)
    jq -e 'any(.[]; .routing_key == "KK.EVENT.ADMIN.e-skylab-test.SUCCESS.GROUP.DELETE")' <<<"$messages" >/dev/null && break
    sleep 1
  done
}

# Audit S3: a user who joins or leaves a group leaves Keycloak as GROUP_MEMBERSHIP CREATE or DELETE,
# the wake-up for a membership change. A group is created (GROUP CREATE: not published), the
# contract user joins it, then leaves it: each arrives alone, routed as
# KK.EVENT.ADMIN.<realm>.SUCCESS.GROUP_MEMBERSHIP.<operation>, with the identifiers-only body,
# resourcePath and cloudEvents_subject users/<user>/groups/<group>, and message-id the id Keycloak
# stored for the admin event. The group's name, the representation (Keycloak hands the listener the
# whole group), the user's username and address (the event's details) and the IP stay in Keycloak.
# The group's delete must arrive and is drained.
stage_rabbitmq_group_membership_contract() {
  CURRENT_STAGE='RabbitMQ provider contract: GROUP_MEMBERSHIP join and leave'
  local user_uuid=$1 address=$2 group_uuid operation messages attempt message_count stored_id deleted=no
  group_uuid=$(kcadm create groups -r e-skylab-test -i -s name=rabbitmq-contract-members)
  [[ -n $group_uuid ]] || fail 'the RabbitMQ membership contract group was not created'
  for operation in CREATE DELETE; do
    if [[ $operation == CREATE ]]; then
      kcadm update "users/$user_uuid/groups/$group_uuid" -r e-skylab-test -n -b '{}' >/dev/null
    else
      kcadm delete "users/$user_uuid/groups/$group_uuid" -r e-skylab-test >/dev/null
    fi
    for attempt in $(seq 1 30); do
      message_count=$(rabbit_api http://localhost:15673/api/queues/%2F/keycloak-foundation-test | jq -r '.messages // 0')
      [[ ${message_count:-0} -gt 0 ]] && break
      sleep 1
    done
    [[ ${message_count:-0} -gt 0 ]] || fail "the provider did not publish the GROUP_MEMBERSHIP $operation"
    # Anything else the provider would publish for the same request has arrived by now.
    sleep 2
    messages=$(rabbit_queue_get)
    json_assert "$messages" 'length == 1 and .[0].routing_key == ("KK.EVENT.ADMIN.e-skylab-test.SUCCESS.GROUP_MEMBERSHIP." + $op)' \
      "the provider published other than the one GROUP_MEMBERSHIP $operation: $(jq -c '[.[].routing_key]' <<<"$messages")" \
      --arg op "$operation"
    json_assert "$messages" \
      '.[0] as $m | ($m.payload | fromjson) as $b | $m.properties.headers as $h
        | ("users/" + $user + "/groups/" + $group) as $path
        | ($b | keys) == ["id", "operationType", "realmId", "resourcePath", "resourceType", "time"]
        and $b.resourceType == "GROUP_MEMBERSHIP" and $b.operationType == $op and $b.resourcePath == $path
        and $m.properties.message_id == $b.id and $m.properties.delivery_mode == 2
        and $m.properties.content_type == "application/json"
        and $h.cloudEvents_specversion == "1.0" and $h.cloudEvents_id == $b.id
        and $h.cloudEvents_source == "https://e.yildizskylab.com/realms/e-skylab-test"
        and $h.cloudEvents_type == ("com.yildizskylab.keycloak.admin.group_membership." + ($op | ascii_downcase))
        and $h.cloudEvents_subject == $path
        and $h.cloudEvents_dataschema == "tag:yildizskylab.com,2026:schema:keycloak.admin-event:1"' \
      "the GROUP_MEMBERSHIP $operation message is not the identifiers-only CloudEvent of the user and the group" \
      --arg op "$operation" --arg user "$user_uuid" --arg group "$group_uuid"
    if jq -c '.[0] | [.payload, .properties.headers]' <<<"$messages" \
      | grep -Fq -e "$address" -e rabbitmq-contract -e representation -e 172. -e 127.0.0.1; then
      fail "the GROUP_MEMBERSHIP $operation message carries the user's address, the group's or the user's name, the representation or an IP"
    fi
    stored_id=$(kcadm get admin-events -r e-skylab-test -q "operationTypes=$operation" -q resourceTypes=GROUP_MEMBERSHIP \
      -q "resourcePath=users/$user_uuid/groups/$group_uuid" -c | jq -r 'if length == 1 then .[0].id else empty end')
    [[ -n $stored_id && $stored_id == "$(jq -r '.[0].properties.message_id' <<<"$messages")" ]] \
      || fail "the GROUP_MEMBERSHIP $operation message-id is not the id Keycloak stored for the admin event"
  done
  printf '    GROUP_MEMBERSHIP CREATE and DELETE were published, identifiers only (users/<id>/groups/<id>)\n'

  kcadm delete "groups/$group_uuid" -r e-skylab-test
  for attempt in $(seq 1 30); do
    messages=$(rabbit_queue_get)
    if jq -e 'any(.[]; .routing_key == "KK.EVENT.ADMIN.e-skylab-test.SUCCESS.GROUP.DELETE")' <<<"$messages" >/dev/null; then
      deleted=yes
      break
    fi
    sleep 1
  done
  [[ $deleted == yes ]] || fail 'the provider did not publish the GROUP DELETE of the membership contract group'
}

# rabbit_timed_user_update USER_UUID NAME: one Admin API USER UPDATE (a catalog event, published after
# the request's transaction like a sign-up's REGISTER) that sets the first name; prints its seconds.
rabbit_timed_user_update() {
  local body result
  kcadm_rest_token || fail 'no master token for the timed user update'
  body=$(kcadm get "users/$1" -r e-skylab-test -c | jq -c --arg name "$2" '{username, email, firstName: $name, lastName, enabled, emailVerified}')
  result=$(curl --silent --show-error --output /dev/null --write-out '%{http_code} %{time_total}' -X PUT \
    --header "@$KCADM_REST_DIR/header" --header 'content-type: application/json' --data "$body" \
    "$KCADM_REST_URL/admin/realms/e-skylab-test/users/$1")
  [[ ${result%% *} == 204 ]] || fail "the timed user update answered HTTP ${result%% *}"
  printf '%s\n' "${result#* }"
}

# rabbit_assert_fast USER_UUID WHAT: three user updates, each answered in under RABBIT_FAST_SECONDS.
RABBIT_FAST_SECONDS=2
rabbit_assert_fast() {
  local attempt seconds times=''
  for attempt in 1 2 3; do
    seconds=$(rabbit_timed_user_update "$1" "Rabbit$attempt")
    times="$times $seconds"
    awk -v s="$seconds" -v limit="$RABBIT_FAST_SECONDS" 'BEGIN { exit !(s < limit) }' \
      || fail "$2: a user update took $seconds s (limit $RABBIT_FAST_SECONDS s); the request waited for the broker"
  done
  printf '    %s: user updates answered in%s s\n' "$2" "$times"
}

# The provider's outbox (keycloak-to-rabbit 3.6.0, ADR-0071 deviation 4 closed): a request whose
# transaction made a catalog event writes it to Keycloak's SKY_EVENT_OUTBOX table and never waits for
# RabbitMQ; the relay publishes with publisher confirms and deletes a row only once the broker
# confirmed it. Measured here with the broker running, paused (it no longer reads its sockets: what a
# hung or unreachable broker looks like to Keycloak), blocked by a memory alarm (RabbitMQ blocks every
# publisher of the node) and stopped: the requests stay fast, the events wait in the outbox (none is
# dropped), and once the broker is back every one of them arrives.

# rabbit_outbox_rows: the rows waiting in the outbox (the table, in the fixture's PostgreSQL).
rabbit_outbox_rows() {
  "${COMPOSE[@]}" exec -T postgres psql -U keycloak -d keycloak -tAc 'SELECT COUNT(*) FROM sky_event_outbox' \
    | tr -d '[:space:]'
}

# rabbit_outbox_drained SECONDS: true once the outbox is empty, within SECONDS.
rabbit_outbox_drained() {
  local attempt rows
  for attempt in $(seq 1 "$1"); do
    rows=$(rabbit_outbox_rows) || return 1
    [[ $rows == 0 ]] && return 0
    sleep 1
  done
  return 1
}

# rabbit_metrics: Keycloak's metrics, read whole (grep -q leaving early would end curl with SIGPIPE).
rabbit_metrics() {
  curl --fail --silent --show-error http://localhost:19000/metrics
}

# rabbit_user_update_ids USER_UUID SINCE_MS: the ids Keycloak stored for the user's Admin API USER
# UPDATE events since SINCE_MS (the message-ids the provider publishes them under), one per line.
rabbit_user_update_ids() {
  kcadm get admin-events -r e-skylab-test -q operationTypes=UPDATE -q resourceTypes=USER \
    -q "resourcePath=users/$1" -q max=200 -c | jq -r --argjson since "$2" '.[] | select(.time >= $since) | .id' | sort
}

# At the end of every group, over all of its run: the outbox drains and the provider dropped nothing.
stage_rabbitmq_outbox_drains() {
  CURRENT_STAGE='RabbitMQ provider: the outbox drains, nothing was dropped or given up'
  local user_uuid metrics
  user_uuid=$(kcadm get users -r e-skylab-test -q username=rabbitmq-contract -q exact=true -c | jq -r '.[0].id // empty')
  [[ -n $user_uuid ]] || fail 'the RabbitMQ contract user is missing'
  rabbit_assert_fast "$user_uuid" 'broker running'
  rabbit_outbox_drained 30 || fail "the relay did not empty the outbox with the broker running ($(rabbit_outbox_rows) rows)"
  metrics=$(rabbit_metrics) || fail 'Keycloak metrics (management port, /metrics) did not answer'
  grep -Eq '^skylab_outbox_oldest_pending_seconds\{([^}]*,)?outbox="sky_event_outbox"(,[^}]*)?\} [0-9]' <<<"$metrics" \
    || fail 'Keycloak metrics do not show the outbox families (skylab_outbox_oldest_pending_seconds{outbox="sky_event_outbox"})'
  # The relay never gives up a row (as core's core_event_outbox): no given-up or dropped series.
  if grep -Eq '^(skylab_outbox_given_up_total|keycloak_to_rabbitmq_events_dropped_total)\{' <<<"$metrics"; then
    fail 'Keycloak metrics show a given-up or dropped series; the outbox never gives up an event'
  fi
  grep -Eq '^keycloak_to_rabbitmq_events_published_total [1-9]' <<<"$metrics" \
    || fail 'Keycloak metrics do not count the confirmed events (keycloak_to_rabbitmq_events_published_total)'
  if "${COMPOSE[@]}" logs --no-color keycloak 2>&1 | grep -F 'keycloak-to-rabbitmq dropped event' >/dev/null; then
    fail 'the provider dropped an event'
  fi
  printf '    broker running: the outbox drained, /metrics shows the outbox families\n'
}

stage_rabbitmq_unavailable_broker() {
  CURRENT_STAGE='RabbitMQ provider: requests do not wait for the broker, events wait in the outbox'
  local user_uuid attempt found rows before expected arrived
  user_uuid=$(kcadm get users -r e-skylab-test -q username=rabbitmq-contract -q exact=true -c | jq -r '.[0].id // empty')
  [[ -n $user_uuid ]] || fail 'the RabbitMQ contract user is missing'

  "${COMPOSE[@]}" pause rabbitmq >/dev/null
  rabbit_assert_fast "$user_uuid" 'broker paused'
  "${COMPOSE[@]}" unpause rabbitmq >/dev/null
  rabbit_outbox_drained 90 || fail "the outbox did not drain after the broker was unpaused ($(rabbit_outbox_rows) rows)"
  printf '    broker paused: the outbox drained once it read again\n'

  "${COMPOSE[@]}" exec -T rabbitmq rabbitmqctl -q set_vm_memory_high_watermark 0.00001 >/dev/null
  # The alarm is really on (the management API answers during it) ...
  for attempt in $(seq 1 15); do
    rabbit_api http://localhost:15673/api/nodes | jq -e 'any(.[]; .mem_alarm == true)' >/dev/null && break
    sleep 1
  done
  rabbit_api http://localhost:15673/api/nodes | jq -e 'any(.[]; .mem_alarm == true)' >/dev/null \
    || fail 'the memory alarm did not go on; the blocked case was not tested'
  rabbit_assert_fast "$user_uuid" 'broker blocked by a memory alarm'
  # ... the provider saw it, and the events wait in the outbox instead of being dropped.
  found=''
  for attempt in $(seq 1 20); do
    rabbit_timed_user_update "$user_uuid" "Blocked$attempt" >/dev/null
    rows=$(rabbit_outbox_rows)
    if [[ ${rows:-0} -gt 0 ]] && "${COMPOSE[@]}" logs --no-color keycloak 2>&1 \
      | grep -F 'keycloak-to-rabbitmq: the broker blocks publishing' >/dev/null; then
      found=yes
      break
    fi
    sleep 1
  done
  [[ -n $found ]] || fail 'the provider did not report the blocked connection with events waiting in the outbox'
  if "${COMPOSE[@]}" logs --no-color keycloak 2>&1 | grep -F 'keycloak-to-rabbitmq dropped event' >/dev/null; then
    fail 'the provider dropped an event while the broker was blocked'
  fi
  printf '    memory alarm on: the provider saw the block, %s events wait in the outbox, none dropped\n' "$rows"
  "${COMPOSE[@]}" exec -T rabbitmq rabbitmqctl -q set_vm_memory_high_watermark 0.4 >/dev/null
  rabbit_outbox_drained 120 || fail "the outbox did not drain after the alarm ($(rabbit_outbox_rows) rows)"
  printf '    alarm off: the outbox drained\n'

  # Stopped: nothing is lost. A durable queue of its own (the contract queue is not durable) takes
  # the user's updates across the restart; every event Keycloak stored arrives, each under its id.
  rabbit_api -X PUT -H 'content-type: application/json' -d '{"durable":true,"auto_delete":false,"arguments":{}}' \
    http://localhost:15673/api/queues/%2F/keycloak-outbox-test >/dev/null
  rabbit_api -X POST -H 'content-type: application/json' \
    -d '{"routing_key":"KK.EVENT.ADMIN.e-skylab-test.SUCCESS.USER.UPDATE","arguments":{}}' \
    http://localhost:15673/api/bindings/%2F/e/keycloak.events/q/keycloak-outbox-test >/dev/null
  # The updates of this phase are the ids Keycloak stored after the ones it held before it (a time
  # bound in whole seconds also took the alarm phase's updates when both fell in one second:
  # "stored 7 user updates (expected 3)", CI run 47448250614).
  before=$(rabbit_user_update_ids "$user_uuid" 0)
  "${COMPOSE[@]}" stop rabbitmq >/dev/null
  rabbit_assert_fast "$user_uuid" 'broker stopped'
  rows=$(rabbit_outbox_rows)
  [[ ${rows:-0} -ge 3 ]] || fail "the outbox holds $rows rows with the broker stopped (expected the 3 updates)"
  expected=$(comm -13 <(printf '%s\n' "$before") <(rabbit_user_update_ids "$user_uuid" 0))
  [[ $(grep -c . <<<"$expected") == 3 ]] || fail "Keycloak stored $(grep -c . <<<"$expected") user updates (expected 3)"
  "${COMPOSE[@]}" start rabbitmq >/dev/null
  for attempt in $(seq 1 60); do
    rabbit_api http://localhost:15673/api/overview >/dev/null 2>&1 && break
    sleep 2
  done
  rabbit_outbox_drained 180 || fail "the outbox did not drain after the broker came back ($(rabbit_outbox_rows) rows)"
  arrived=$(rabbit_api -X POST -H 'content-type: application/json' \
    -d '{"count":100,"ackmode":"ack_requeue_false","encoding":"auto"}' \
    http://localhost:15673/api/queues/%2F/keycloak-outbox-test/get | jq -r '.[].properties.message_id' | sort -u)
  [[ $(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$arrived") | grep -c .) == 0 ]] \
    || fail "events stored while the broker was stopped did not arrive: $(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$arrived") | tr '\n' ' ')"
  [[ $(comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$arrived") | grep -c .) == 0 ]] \
    || fail 'the queue holds user updates Keycloak did not store'
  rabbit_api -X DELETE http://localhost:15673/api/queues/%2F/keycloak-outbox-test >/dev/null
  printf '    broker stopped: 3 events waited in the outbox and all arrived once it was back\n'
}

# keycloak-to-rabbit 3.6.1: a catalog event that cannot be written to the outbox fails its request
# (a server error) and rolls the change back. Keycloak's event builders swallow what a listener
# throws, and a transaction marked rollback-only is rolled back silently at the end of the request,
# so before 3.6.1 the client got its 2xx for a change that did not happen. Tested on both ends of a
# request: the Admin API's user update commits in its resource, a group membership when Keycloak
# closes the request's session. The INSERT fails on a CHECK constraint that no new row passes.

# rabbit_admin_status METHOD PATH [BODY]: the HTTP status of an Admin API request in e-skylab-test.
rabbit_admin_status() {
  local data=()
  [[ -n ${3:-} ]] && data=(--data "$3")
  kcadm_rest_token || fail "no master token for $1 $2"
  curl --silent --show-error --output /dev/null --write-out '%{http_code}' -X "$1" \
    --header "@$KCADM_REST_DIR/header" --header 'content-type: application/json' ${data[@]+"${data[@]}"} \
    "$KCADM_REST_URL/admin/realms/e-skylab-test/$2"
}

# rabbit_write_failures: keycloak_to_rabbitmq_outbox_write_failures_total, as an integer.
rabbit_write_failures() {
  rabbit_metrics | awk '$1 == "keycloak_to_rabbitmq_outbox_write_failures_total" { printf "%d\n", $2; found = 1 }
    END { exit !found }'
}

stage_rabbitmq_outbox_write_failure() {
  CURRENT_STAGE='RabbitMQ provider: a failed outbox write fails the request and rolls the change back'
  local user_uuid group_uuid first_name body status failures_before failures_after groups arrived
  user_uuid=$(kcadm get users -r e-skylab-test -q username=rabbitmq-contract -q exact=true -c | jq -r '.[0].id // empty')
  [[ -n $user_uuid ]] || fail 'the RabbitMQ contract user is missing'
  first_name=$(kcadm get "users/$user_uuid" -r e-skylab-test -c | jq -r '.firstName // ""')
  # GROUP CREATE is not a catalog event: the group is made before the outbox fails.
  group_uuid=$(kcadm create groups -r e-skylab-test -i -s name=rabbitmq-write-failure)
  failures_before=$(rabbit_write_failures) \
    || fail 'Keycloak metrics do not show keycloak_to_rabbitmq_outbox_write_failures_total'
  # A queue of its own takes the realm's admin events (the broker restart of the stage before took
  # the non-durable contract queues, and the fixture's keycloak.events has no alternate exchange):
  # the events of the requests that succeed arrive, none of the failed ones.
  rabbit_api -X PUT -H 'content-type: application/json' -d '{"durable":false,"auto_delete":false,"arguments":{}}' \
    http://localhost:15673/api/queues/%2F/keycloak-write-failure-test >/dev/null
  rabbit_api -X POST -H 'content-type: application/json' \
    -d '{"routing_key":"KK.EVENT.ADMIN.e-skylab-test.#","arguments":{}}' \
    http://localhost:15673/api/bindings/%2F/e/keycloak.events/q/keycloak-write-failure-test >/dev/null

  "${COMPOSE[@]}" exec -T postgres psql -U keycloak -d keycloak -qtAc \
    'ALTER TABLE sky_event_outbox ADD CONSTRAINT sky_event_outbox_write_failure_test CHECK (false) NOT VALID' >/dev/null \
    || fail 'the outbox could not be made to refuse new rows'

  body=$(kcadm get "users/$user_uuid" -r e-skylab-test -c | jq -c '{username, email, firstName: "WriteFailure", lastName, enabled, emailVerified}')
  status=$(rabbit_admin_status PUT "users/$user_uuid" "$body")
  [[ $status == 5* ]] || fail "a user update whose event could not be written to the outbox answered HTTP $status (expected a server error)"
  [[ $(kcadm get "users/$user_uuid" -r e-skylab-test -c | jq -r '.firstName // ""') == "$first_name" ]] \
    || fail 'a user update whose event could not be written to the outbox was committed'
  printf '    user update (committed in its resource): HTTP %s, the change rolled back\n' "$status"

  status=$(rabbit_admin_status PUT "users/$user_uuid/groups/$group_uuid")
  [[ $status == 5* ]] || fail "a group membership whose event could not be written to the outbox answered HTTP $status (expected a server error)"
  groups=$(kcadm get "users/$user_uuid/groups" -r e-skylab-test -c)
  if jq -e --arg group "$group_uuid" 'any(.[]; .id == $group)' <<<"$groups" >/dev/null; then
    fail 'a group membership whose event could not be written to the outbox was committed'
  fi
  printf '    group membership (committed when the session closes): HTTP %s, the change rolled back\n' "$status"

  failures_after=$(rabbit_write_failures) || fail 'Keycloak metrics did not answer'
  ((failures_after >= failures_before + 2)) \
    || fail "keycloak_to_rabbitmq_outbox_write_failures_total went from $failures_before to $failures_after (expected 2 more)"
  "${COMPOSE[@]}" logs --no-color keycloak 2>&1 \
    | grep -F 'could not write event KK.EVENT.ADMIN.e-skylab-test.SUCCESS.USER.UPDATE to the outbox' \
    | grep -F 'its transaction is rolled back and the request fails' >/dev/null \
    || fail 'Keycloak did not log the failed outbox write of the user update'

  "${COMPOSE[@]}" exec -T postgres psql -U keycloak -d keycloak -qtAc \
    'ALTER TABLE sky_event_outbox DROP CONSTRAINT sky_event_outbox_write_failure_test' >/dev/null \
    || fail 'the outbox test constraint could not be dropped'
  status=$(rabbit_admin_status PUT "users/$user_uuid/groups/$group_uuid")
  [[ $status == 204 ]] || fail "a group membership answered HTTP $status once the outbox took rows again"
  kcadm delete "groups/$group_uuid" -r e-skylab-test
  rabbit_outbox_drained 60 || fail "the outbox did not drain after the write failure test ($(rabbit_outbox_rows) rows)"
  arrived=$(rabbit_api -X POST -H 'content-type: application/json' \
    -d '{"count":100,"ackmode":"ack_requeue_false","encoding":"auto"}' \
    http://localhost:15673/api/queues/%2F/keycloak-write-failure-test/get | jq -r '.[].routing_key' | sort)
  rabbit_api -X DELETE http://localhost:15673/api/queues/%2F/keycloak-write-failure-test >/dev/null
  # One membership (the request that succeeded), no user update (the one that failed).
  [[ $(grep -cxF 'KK.EVENT.ADMIN.e-skylab-test.SUCCESS.GROUP_MEMBERSHIP.CREATE' <<<"$arrived") == 1 ]] \
    && ! grep -qxF 'KK.EVENT.ADMIN.e-skylab-test.SUCCESS.USER.UPDATE' <<<"$arrived" \
    || fail "the broker got other than one membership and no user update: $(tr '\n' ' ' <<<"$arrived")"
  printf '    outbox writable again: the membership committed, the outbox drained; the broker got its event and none of the failed requests\n'
}

# The end of every run: of a group that stops before the last stage of the full run, of the spi
# group and of the full run.
finish_group() {
  stage_rabbitmq_provider_contract
  stage_rabbitmq_outbox_drains
  # These two test the provider on users and groups of their own, whatever the group ran before; the
  # two above look at what the group's stages left behind, so every group makes them.
  if group_runs roles; then
    stage_rabbitmq_unavailable_broker
    stage_rabbitmq_outbox_write_failure
  fi
  finish_session_parity_on_copy
  if [[ $INTEGRATION_GROUP == all ]]; then
    printf 'Keycloak 26.8.3 Account Center integration contract passed.\n'
  else
    printf 'Keycloak 26.8.3 Account Center integration contract, group %s, passed.\n' "$INTEGRATION_GROUP"
  fi
  exit 0
}

# The writes of the roles group's operator stages (stage_admin_panel_tokens,
# stage_core_roles_seeded_by_operator, stage_core_service_roles_granted_by_operator), without their
# contracts, for the groups that run later stages without them: the admin panel's forms role in its
# scope, core's resource roles seeded to the Privileged groups (with /UYELER/DK for the run, as the
# core-roles stage has it, so that DK's read roles are seeded and marked too), core's service roles
# granted to the forms service account (service account only). With without-service-roles, the
# roles-noop group's setup: core's service roles stay ungranted (its own stage grants them).
setup_operator_state() {
  CURRENT_STAGE='operator state of the roles group (group setup, no contract)'
  local forms_uuid output dk_id
  forms_uuid=$(lca_client_uuid forms)
  [[ -n $forms_uuid ]] || fail 'the core-erasure fixture did not leave the forms client'
  kcadm create "clients/$forms_uuid/roles" -r "$V2_REALM" -s "name=$AP_FORMS_ROLE" >/dev/null
  kcadm add-roles -r "$V2_REALM" --uusername "$AP_USER" --cclientid forms --rolename "$AP_FORMS_ROLE" >/dev/null
  output=$(ap_operator_reconcile "$AP_CLIENT" -e KEYCLOAK_RECONCILE_ONLY=admin-panel-client) \
    || { printf '%s\n' "$output" >&2; fail 'the admin panel step failed'; }
  dk_id=$(kcadm create "groups/$(cr_group_id /UYELER)/children" -r "$V2_REALM" -s name=DK -i)
  output=$(cr_operator_reconcile) || { printf '%s\n' "$output" >&2; fail 'the core roles operator step failed'; }
  kcadm delete "groups/$dk_id" -r "$V2_REALM" >/dev/null
  [[ ${1:-} != without-service-roles ]] || return 0
  output=$(csr_operator) || { printf '%s\n' "$output" >&2; fail 'the service-roles operator step failed'; }
}

"${COMPOSE[@]}" up -d "${FIRST_SERVICES[@]}"
CURRENT_STAGE='Keycloak readiness'
wait_for_url http://localhost:19000/health/ready

# The optimized image serves the e-SKY LAB landing page at / (the e-skylab-welcome folder theme and
# the Dockerfile's KC_SPI_THEME__WELCOME_THEME), not Keycloak's 302 to the Admin Console.
# tests/welcome-page.sh covers the page itself against the stock image.
CURRENT_STAGE='landing page at /'
welcome_response=$(curl --silent --show-error --write-out '\n%{http_code}' http://localhost:18080/)
[[ ${welcome_response##*$'\n'} == 200 ]] \
  || fail "the image answers / with ${welcome_response##*$'\n'} instead of the landing page"
grep -Fq 'Tek hesap, <span>bütün SKY LAB.</span>' <<<"$welcome_response" \
  || fail 'the image does not serve the e-skylab-welcome landing page at /'
welcome_stylesheet=$(grep -o 'resources/[^"]*/welcome/e-skylab-welcome/welcome\.css' <<<"$welcome_response" | head -n 1)
[[ -n $welcome_stylesheet ]] || fail 'the landing page does not reference its stylesheet'
curl --fail --silent --show-error --output /dev/null "http://localhost:18080/$welcome_stylesheet" \
  || fail 'the landing page stylesheet does not load from the image'

# The event exchange exists before the first event, as it does in production. Every publish of the
# run then succeeds and its channel stays open until the provider closes it, so a provider that
# leaks channels runs its connection out of them (2047) within this run and the RabbitMQ provider
# contract at the end fails. keycloak-to-rabbit 3.1.0 did: Keycloak never closes the listeners of
# admin events, and each held a channel; 3.1.1 (#50) opens and closes one per message. Without
# the exchange, RabbitMQ would close every publishing channel itself (404) and hide most of such a
# leak. The contract stage declares the exchange again (idempotent) and still proves that an admin
# event reaches a bound queue.
CURRENT_STAGE='RabbitMQ event exchange'
curl --fail --silent --show-error --retry 10 --retry-delay 2 --retry-all-errors \
  --user keycloak:integration-rabbit-password \
  -X PUT -H 'content-type: application/json' \
  -d '{"type":"topic","durable":true,"auto_delete":false,"internal":false,"arguments":{}}' \
  http://localhost:15673/api/exchanges/%2F/keycloak.events >/dev/null

"${KCADM[@]}" config credentials \
  --config "$ADMIN_CONFIG" \
  --server http://localhost:8080 \
  --realm master \
  --user admin \
  --password integration-admin-password >/dev/null
# One call with the archive's dump options writes kcadm's AppCDS archive for the rest of the run;
# its status is ignored (without the archive every call still works, only slower).
"${COMPOSE[@]}" exec -T -e "KC_OPTS=$(kcadm_jvm_archive_options dump)" keycloak \
  /opt/keycloak/bin/kcadm.sh get realms/master --config "$ADMIN_CONFIG" --fields realm >/dev/null 2>&1 || true

# Reads ("get" with -r, -q, -c only) go to Admin REST from the host with one cached master token
# (tests/kcadm-rest.sh): no docker exec, no JVM. Writes and every other read stay on kcadm.sh. The
# setup is exported, so the contract scripts this harness starts reuse it. KCADM_REST=0 turns it off.
# shellcheck source=kcadm-rest.sh
source "$SCRIPT_DIR/kcadm-rest.sh"
kcadm_rest_setup http://localhost:18080 integration-admin-password "$TEST_STATE_DIR"
kcadm() {
  local command=$1
  shift
  if kcadm_rest_handles "$command" "$@"; then
    kcadm_rest_get "$@"
    return
  fi
  kcadm_call "$KCADM_CONTAINER" "$command" --config "$ADMIN_CONFIG" "$@"
}
# The harness's own writes and the contract scripts' run in one resident JVM (tests/kcadm-resident.sh);
# the reconciler, the operator scripts and the session comparisons start kcadm.sh as production does.
KCADM_CONTAINER=$("${COMPOSE[@]}" ps -q keycloak)
[[ -n $KCADM_CONTAINER ]] || fail 'the Keycloak container has no id'
export KCADM_CONTAINER
kcadm_resident_start "$KCADM_CONTAINER"
[[ $INTEGRATION_NODES == 1 ]] || start_second_node

CURRENT_STAGE='scoped reconciler bootstrap'
"${COMPOSE[@]}" run --rm --no-deps keycloak-bootstrap >/dev/null

# Production uses a realm-level custom browser flow. Account Center signs in
# through that active realm flow itself (no client-specific copy since the Web
# handoff replaced the native handoff), and reconciliation changes nothing in it but
# the username/password form (K4, tests/login-by-either-email.sh).
# The disabled custom execution keeps this fixture behaviorally inert while making
# the realm graph observably different from Keycloak's built-in `browser` flow.
CURRENT_STAGE='active custom browser flow fixture'
kcadm create authentication/flows/browser/copy \
  -r e-skylab-test \
  -s 'newName=browser plus passkey' >/dev/null
kcadm create 'authentication/flows/browser%20plus%20passkey/executions/execution' \
  -r e-skylab-test \
  -b '{"provider":"passkey-offer-authenticator","priority":60}' >/dev/null
kcadm update realms/e-skylab-test \
  -s 'browserFlow=browser plus passkey' >/dev/null
active_browser_flow=$(kcadm get realms/e-skylab-test -c | jq -r '.browserFlow')
[[ $active_browser_flow == 'browser plus passkey' ]] \
  || fail 'custom browser flow fixture is not active'
active_browser_flow_before=$(kcadm get \
  'authentication/flows/browser%20plus%20passkey/executions' \
  -r e-skylab-test -c | jq -S -c '.')
# The fixture realm, like production, runs Keycloak's built-in reset credentials flow (K4b).
[[ $(rbe_bound_flow) == "$RBE_BUILT_IN" ]] \
  || fail "the fixture realm is not bound to the built-in '$RBE_BUILT_IN' flow"
reset_flow_before=$(rbe_flow "$RBE_BUILT_IN" | jq -S -c '.')

# kcadm_rest_get answers what kcadm.sh get answers (tests/kcadm-rest.sh): the same JSON for the
# shapes the tests read (a list, a list with a query, one object, sub-resources, the realm, master),
# compared with sorted keys and arrays (some Keycloak lists have no fixed order), and the same
# failure for a missing resource. Once, in the erasure group (the shortest) and in a full run.
if group_runs erasure; then
  CURRENT_STAGE='kcadm REST reads equal kcadm reads'
  kcadm_rest_same() {
    local normalize='walk(if type == "array" then sort_by(tojson) else . end)' via_kcadm via_rest
    kcadm_rest_handles get "$@" || fail "kcadm_rest_handles refuses get $*"
    via_kcadm=$("${KCADM[@]}" get --config "$ADMIN_CONFIG" "$@" | jq -S -c "$normalize")
    via_rest=$(kcadm_rest_get "$@" | jq -S -c "$normalize")
    [[ $via_kcadm == "$via_rest" ]] || fail "kcadm REST read differs from kcadm for get $*"
  }
  rest_account=$(kcadm_rest_get clients -r e-skylab-test -q clientId=account -c | jq -r '.[] | select(.clientId == "account") | .id')
  [[ -n $rest_account ]] || fail 'kcadm REST did not find the built-in account client'
  rest_profile_scope=$(kcadm_rest_get client-scopes -r e-skylab-test -c | jq -r '.[] | select(.name == "profile") | .id')
  [[ -n $rest_profile_scope ]] || fail 'kcadm REST did not find the profile client scope'
  kcadm_rest_same realms/e-skylab-test -c
  kcadm_rest_same realms/master
  kcadm_rest_same clients -r e-skylab-test -c
  kcadm_rest_same clients -r e-skylab-test -q clientId=account -c
  kcadm_rest_same "clients/$rest_account" -r e-skylab-test
  kcadm_rest_same "clients/$rest_account/roles" -r e-skylab-test -c
  kcadm_rest_same "clients/$rest_account/default-client-scopes" -r e-skylab-test -c
  kcadm_rest_same "clients/$rest_account/optional-client-scopes" -r e-skylab-test -c
  kcadm_rest_same client-scopes -r e-skylab-test -c
  kcadm_rest_same "client-scopes/$rest_profile_scope/protocol-mappers/models" -r e-skylab-test -c
  kcadm_rest_same users -r e-skylab-test -q max=5 -q briefRepresentation=false -c
  kcadm_rest_same users/profile -r e-skylab-test -c
  kcadm_rest_same roles/default-roles-e-skylab-test -r e-skylab-test -c
  kcadm_rest_same groups -r e-skylab-test -c
  kcadm_rest_same authentication/flows -r e-skylab-test -c
  kcadm_rest_same 'authentication/flows/browser%20plus%20passkey/executions' -r e-skylab-test -c
  kcadm_rest_same authentication/required-actions -r e-skylab-test -c
  kcadm_rest_same admin-events -r e-skylab-test -q max=5 -c
  kcadm_rest_same default-default-client-scopes -r e-skylab-test -c
  if kcadm_rest_get clients/no-such-client -r e-skylab-test >/dev/null 2>"$TEST_STATE_DIR/kcadm-rest-404.log"; then
    fail 'kcadm REST read of a missing client succeeded'
  fi
  grep -qi 'not found' "$TEST_STATE_DIR/kcadm-rest-404.log" \
    || fail 'kcadm REST read of a missing client did not say "not found"'
  unset -f kcadm_rest_same
fi

# A call in the resident JVM prints and does what a kcadm.sh of its own does (tests/kcadm-resident.sh):
# the same fixture life (a client, its role, a group; writes, reads kcadm_rest_get does not take, stdin,
# non-ASCII text, refusals) once through each, every status, stdout and stderr compared with the ids
# hidden. It leaves the realm as it was. In the erasure group and in a full run, as above.
if group_runs erasure && [[ ${KCADM_RESIDENT:-1} != 0 ]]; then
  CURRENT_STAGE='resident kcadm calls equal kcadm.sh calls'
  docker exec "$KCADM_CONTAINER" bash /tmp/kcadm-resident/container.sh ready \
    || fail 'the resident kcadm JVM does not run'
  resident_step() { # resident_step ARG...: one call of $resident_runner, recorded in $resident_log
    local status=0 command=$1
    shift
    "${resident_runner[@]}" "$command" --config "$ADMIN_CONFIG" "$@" \
      <"$TEST_STATE_DIR/resident-stdin" >"$TEST_STATE_DIR/resident-out" 2>"$TEST_STATE_DIR/resident-err" || status=$?
    {
      printf '== %s %s\n-- status %s\n' "$command" "$*" "$status"
      cat "$TEST_STATE_DIR/resident-out"
      printf -- '-- stderr\n'
      cat "$TEST_STATE_DIR/resident-err"
    } | sed -E 's/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/ID/g' >>"$resident_log"
  }
  for resident_way in jvm-per-call resident; do
    resident_log=$TEST_STATE_DIR/resident-$resident_way.log
    : >"$resident_log"
    : >"$TEST_STATE_DIR/resident-stdin"
    resident_runner=("${KCADM[@]}")
    [[ $resident_way == jvm-per-call ]] || resident_runner=(kcadm_call "$KCADM_CONTAINER")
    resident_step create clients -r e-skylab-test -s clientId=resident-check -s 'name=Öğrenci kaydı' -i
    resident_client=$(<"$TEST_STATE_DIR/resident-out")
    [[ $resident_client =~ ^[0-9a-f-]{36}$ ]] || { cat "$resident_log" >&2; fail "no client id ($resident_way)"; }
    resident_step create clients -r e-skylab-test -s clientId=resident-check
    resident_step get "clients/$resident_client" -r e-skylab-test --fields clientId,name,enabled
    printf '{"description":"şifre: ışık","enabled":false}' >"$TEST_STATE_DIR/resident-stdin"
    resident_step update "clients/$resident_client" -r e-skylab-test -m -f -
    : >"$TEST_STATE_DIR/resident-stdin"
    resident_step get "clients/$resident_client" -r e-skylab-test --fields name,description,enabled --format csv
    resident_step create "clients/$resident_client/roles" -r e-skylab-test -s name=resident-role
    resident_step create groups -r e-skylab-test -s name=resident-group -i
    resident_group=$(<"$TEST_STATE_DIR/resident-out")
    [[ $resident_group =~ ^[0-9a-f-]{36}$ ]] || { cat "$resident_log" >&2; fail "no group id ($resident_way)"; }
    resident_step add-roles -r e-skylab-test --gid "$resident_group" --cclientid resident-check --rolename resident-role
    resident_step get-roles -r e-skylab-test --gid "$resident_group" --cclientid resident-check --fields name,clientRole
    resident_step remove-roles -r e-skylab-test --gid "$resident_group" --cclientid resident-check --rolename resident-role
    resident_step get-roles -r e-skylab-test --gid "$resident_group" --cclientid resident-check --fields name
    resident_step set-password -r e-skylab-test --username resident-nobody --new-password resident-check-1
    resident_step delete "groups/$resident_group" -r e-skylab-test
    resident_step delete "clients/$resident_client" -r e-skylab-test
    resident_step delete "clients/$resident_client" -r e-skylab-test
    resident_step get "clients/$resident_client" -r e-skylab-test --fields id
    resident_step get clients -r e-skylab-test --no-such-option
  done
  diff "$TEST_STATE_DIR/resident-jvm-per-call.log" "$TEST_STATE_DIR/resident-resident.log" >&2 \
    || fail 'a call in the resident kcadm JVM differs from the same call with kcadm.sh'
  grep -q 'ışık' "$TEST_STATE_DIR/resident-resident.log" || fail 'the comparison read no non-ASCII text back'
  unset -f resident_step
fi

# Reproduce the production drift that originally caused every Account REST
# request to return 403. Client scope mappings only limit roles which may enter
# a token; they do not grant those roles to a user. Remove the Account REST
# roles from the realm default role before reconciliation so the test proves
# the isolated Account Center scope supplies them without granting realm-wide
# roles to existing or future users.
account_client_uuid=$(kcadm get clients -r e-skylab-test -c \
  | jq -r '.[] | select(.clientId == "account") | .id')
default_role=$(kcadm get roles/default-roles-e-skylab-test \
  -r e-skylab-test -c)
default_role_uuid=$(jq -r '.id' <<<"$default_role")
required_default_account_roles=$(kcadm get \
  "clients/$account_client_uuid/roles" -r e-skylab-test -c \
  | jq -c '[.[] | select(.name == "manage-account" or .name == "view-profile")]')
[[ $(jq 'length' <<<"$required_default_account_roles") == 2 ]] \
  || fail 'built-in Account REST roles are unavailable in the fixture realm'
kcadm delete "roles-by-id/$default_role_uuid/composites" \
  -r e-skylab-test -b "$required_default_account_roles" >/dev/null
default_account_roles_before=$(kcadm get \
  "roles-by-id/$default_role_uuid/composites/clients/$account_client_uuid" \
  -r e-skylab-test -c)
json_assert "$default_account_roles_before" \
  '([.[].name] | map(select(. == "manage-account" or . == "view-profile"))) | length == 0' \
  'Account REST role drift was not injected into the realm default role'

# Capture the immutable built-in scope inventory before reconciliation. This
# catches accidental fallback to an arbitrary scope when exact lookup fails.
built_in_scope_snapshot=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -c '[.[] | {id, name}] | sort_by(.id)')

stage_login_audiences_hand_made
stage_admin_panel_hand_made
stage_event_retention_before_first_reconciliation

CURRENT_STAGE='first reconciliation'
# KEYCLOAK_RABBITMQ_EVENTS: off here, on in the second reconciliation, keep after (tests/event-retention.sh).
# On failure the reconciler's last lines and Keycloak's errors are printed: the log stays on the runner.
"${COMPOSE[@]}" run --rm --no-deps -e KEYCLOAK_RABBITMQ_EVENTS=off keycloak-config >"$TEST_STATE_DIR/reconcile-first.log" 2>&1 || {
  tail -n 40 "$TEST_STATE_DIR/reconcile-first.log" >&2
  "${COMPOSE[@]}" logs --no-color --tail 400 keycloak 2>&1 | grep -E 'ERROR|WARN|Exception|denylist|blacklist' | tail -n 40 >&2
  false
}

assert_account_center_uses_the_realm_browser_flow() {
  local client_json
  client_json=$(kcadm get clients -r e-skylab-test -q clientId=account-center -c \
    | jq -c '.[] | select(.clientId == "account-center")')
  json_assert "$client_json" '(.authenticationFlowBindingOverrides.browser // "") == ""' \
    'account-center must sign in through the realm browser flow, not a client-specific one'
  json_assert "$(kcadm get authentication/flows -r e-skylab-test -c)" \
    '[.[] | select(.alias == "account-center-browser")] | length == 0' \
    'the retired account-center-browser flow must not exist'
  local subflow_error
  if subflow_error=$(kcadm get authentication/flows/account-center-native-handoff/executions -r e-skylab-test 2>&1 >/dev/null); then
    fail 'the retired account-center-native-handoff subflow must not exist'
  fi
  grep -qi 'not found' <<<"$subflow_error" \
    || fail "reading the retired subflow failed for another reason than its absence: $subflow_error"
}
assert_account_center_uses_the_realm_browser_flow
grep -Fq '[reconcile] authentication flow account-center-browser: unchanged (absent)' \
  "$TEST_STATE_DIR/reconcile-first.log" \
  || fail 'the first reconciliation did not report the absent client-specific flow'
# The one change reconciliation makes to the realm browser flow is K4's: the SKY LAB
# username/password form in the place of Keycloak's. Everything else stays as it was.
stage_password_form_after_first_reconciliation "$active_browser_flow_before"
stage_reset_choose_user_after_first_reconciliation "$reset_flow_before"

stage_v2_after_first_reconciliation
stage_login_audiences_after_first_reconciliation
stage_admin_panel_after_first_reconciliation
stage_core_roles_after_first_reconciliation
stage_skynotify_roles_after_first_reconciliation
stage_core_service_roles_after_first_reconciliation
stage_skymail_after_first_reconciliation
stage_api_docs_after_first_reconciliation
stage_event_retention_after_first_reconciliation

# Retiring account-center-browser deletes it, and Keycloak deletes a flow that something still
# points to. The reconciler must stop instead while another client or a realm flow binding still
# uses it, and leave the flow in place. The client case runs first: the realm check comes first in
# the reconciler and would hide it. Both cases undo their writes, so the next stages find the realm
# as the first reconciliation left it.
stage_legacy_flow_still_bound_stops_retirement() {
  CURRENT_STAGE='retiring account-center-browser stops while something is still bound to it'
  local flow_uuid holder_uuid direct_grant_before log
  kcadm create 'authentication/flows/browser%20plus%20passkey/copy' \
    -r e-skylab-test -s 'newName=account-center-browser' >/dev/null
  flow_uuid=$(kcadm get authentication/flows -r e-skylab-test -c \
    | jq -r '.[] | select(.alias == "account-center-browser") | .id')
  [[ -n $flow_uuid ]] || fail 'the still-bound legacy flow fixture was not created'

  kcadm create clients -r e-skylab-test -s clientId=legacy-flow-holder -s publicClient=true \
    -s "authenticationFlowBindingOverrides.browser=$flow_uuid" >/dev/null
  holder_uuid=$(kcadm get clients -r e-skylab-test -q clientId=legacy-flow-holder -c \
    | jq -r '.[] | select(.clientId == "legacy-flow-holder") | .id')
  [[ -n $holder_uuid ]] || fail 'the client still bound to the legacy flow was not created'
  log="$TEST_STATE_DIR/reconcile-legacy-flow-client-bound.log"
  if "${COMPOSE[@]}" run --rm --no-deps keycloak-config >"$log" 2>&1; then
    fail 'reconciliation succeeded although another client is still bound to account-center-browser'
  fi
  grep -Fq 'Another client is still bound to account-center-browser' "$log" \
    || { cat "$log" >&2; fail 'reconciliation did not name the client still bound to account-center-browser'; }
  ! grep -Fq 'compressed' "$log" || fail 'a kcadm read in the reconciler combined --fields with -c'
  kcadm get "authentication/flows/$flow_uuid" -r e-skylab-test >/dev/null \
    || fail 'reconciliation deleted account-center-browser although a client is still bound to it'
  kcadm delete "clients/$holder_uuid" -r e-skylab-test >/dev/null

  direct_grant_before=$(kcadm get realms/e-skylab-test -c | jq -r '.directGrantFlow')
  kcadm update realms/e-skylab-test -s directGrantFlow=account-center-browser >/dev/null
  log="$TEST_STATE_DIR/reconcile-legacy-flow-realm-bound.log"
  if "${COMPOSE[@]}" run --rm --no-deps keycloak-config >"$log" 2>&1; then
    fail 'reconciliation succeeded although a realm flow binding still uses account-center-browser'
  fi
  grep -Fq 'A realm flow binding still uses account-center-browser' "$log" \
    || { cat "$log" >&2; fail 'reconciliation did not name the realm flow binding that still uses account-center-browser'; }
  kcadm get "authentication/flows/$flow_uuid" -r e-skylab-test >/dev/null \
    || fail 'reconciliation deleted account-center-browser although a realm binding still uses it'
  kcadm update realms/e-skylab-test -s "directGrantFlow=$direct_grant_before" >/dev/null
  json_assert "$(kcadm get realms/e-skylab-test -c)" '.directGrantFlow == $flow' \
    'the realm direct grant flow binding was not restored' --arg flow "$direct_grant_before"

  kcadm delete "authentication/flows/$flow_uuid" -r e-skylab-test >/dev/null
  assert_account_center_uses_the_realm_browser_flow
}
if group_runs login; then
  stage_legacy_flow_still_bound_stops_retirement
fi

# Inject drift before the second pass. Reconciliation must repair the existing
# realm, flow, scope and allowlists rather than merely treating names as success.
client_uuid=$(kcadm get clients -r e-skylab-test -c \
  | jq -r '.[] | select(.clientId == "account-center") | .id')
drift_scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "account-center-account-api") | .id')
core_scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "account-center-core-claims") | .id')
drift_mapper_uuid=$(kcadm get "client-scopes/$drift_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "account-api-audience") | .id')
kcadm update "client-scopes/$drift_scope_uuid" -r e-skylab-test \
  -s 'attributes."include.in.token.scope"=true' >/dev/null
kcadm update "client-scopes/$drift_scope_uuid/protocol-mappers/models/$drift_mapper_uuid" \
  -r e-skylab-test \
  -s 'config."included.client.audience"=wrong-audience' >/dev/null
kcadm create "client-scopes/$drift_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test \
  -b '{"name":"unexpected-account-mapper","protocol":"openid-connect","protocolMapper":"oidc-hardcoded-claim-mapper","config":{"claim.name":"unexpected","claim.value":"true","jsonType.label":"boolean","access.token.claim":"true"}}' >/dev/null
core_auth_time_mapper_uuid=$(kcadm get \
  "client-scopes/$core_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "auth_time") | .id')
kcadm update \
  "client-scopes/$core_scope_uuid/protocol-mappers/models/$core_auth_time_mapper_uuid" \
  -r e-skylab-test \
  -s 'config."claim.name"=wrong_auth_time' \
  -s 'config."id.token.claim"=false' >/dev/null
kcadm create "client-scopes/$core_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test \
  -b '{"name":"email-drift","protocol":"openid-connect","protocolMapper":"oidc-usermodel-property-mapper","config":{"user.attribute":"email","claim.name":"email","id.token.claim":"true","access.token.claim":"true"}}' >/dev/null
# The university and department mappers: one drifts into a multivalued ID token claim, the
# other disappears; the second pass must rewrite the first and recreate the second.
core_department_mapper_uuid=$(kcadm get \
  "client-scopes/$core_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "department") | .id')
[[ -n $core_department_mapper_uuid ]] || fail 'the first reconciliation did not create the department mapper'
kcadm update \
  "client-scopes/$core_scope_uuid/protocol-mappers/models/$core_department_mapper_uuid" \
  -r e-skylab-test \
  -s 'config.multivalued=true' \
  -s 'config."id.token.claim"=true' >/dev/null
core_university_mapper_uuid=$(kcadm get \
  "client-scopes/$core_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "university") | .id')
[[ -n $core_university_mapper_uuid ]] || fail 'the first reconciliation did not create the university mapper'
kcadm delete \
  "client-scopes/$core_scope_uuid/protocol-mappers/models/$core_university_mapper_uuid" \
  -r e-skylab-test >/dev/null
skyapp_client_uuid=$(kcadm get clients -r e-skylab-test -c \
  | jq -r '.[] | select(.clientId == "skyapp") | .id')
skyapp_scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "skyapp-account-center-audience") | .id')
skyapp_mapper_uuid=$(kcadm get \
  "client-scopes/$skyapp_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "account-center-audience") | .id')
kcadm update \
  "client-scopes/$skyapp_scope_uuid/protocol-mappers/models/$skyapp_mapper_uuid" \
  -r e-skylab-test \
  -s 'config."included.client.audience"=wrong-audience' >/dev/null
kcadm create "client-scopes/$skyapp_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test \
  -b '{"name":"unexpected-skyapp-mapper","protocol":"openid-connect","protocolMapper":"oidc-hardcoded-claim-mapper","config":{"claim.name":"unexpected","claim.value":"true","jsonType.label":"boolean","access.token.claim":"true"}}' >/dev/null
kcadm delete "clients/$skyapp_client_uuid/default-client-scopes/$skyapp_scope_uuid" \
  -r e-skylab-test >/dev/null
profile_scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "profile") | .id')
kcadm update "clients/$client_uuid/default-client-scopes/$profile_scope_uuid" \
  -r e-skylab-test -n -b '{}' >/dev/null
email_scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "email") | .id')
kcadm update "clients/$client_uuid/default-client-scopes/$email_scope_uuid" \
  -r e-skylab-test -n -b '{}' >/dev/null
address_scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "address") | .id')
kcadm update "clients/$client_uuid/optional-client-scopes/$address_scope_uuid" \
  -r e-skylab-test -n -b '{}' >/dev/null

account_client_uuid=$(kcadm get clients -r e-skylab-test -c \
  | jq -r '.[] | select(.clientId == "account") | .id')
extra_account_role=$(kcadm get "clients/$account_client_uuid/roles" -r e-skylab-test -c \
  | jq -c '[.[] | select(.name != "manage-account" and .name != "view-profile")][0] | [{id, name}]')
kcadm create "clients/$client_uuid/scope-mappings/clients/$account_client_uuid" \
  -r e-skylab-test -b "$extra_account_role" >/dev/null

# A failed security-state read must abort reconciliation. Process-substitution
# readers can otherwise mask kcadm failures as an empty allowlist and continue.
# It leaves the realm as it found it, so one group runs it (roles, the shortest).
if group_runs roles; then
  CURRENT_STAGE='injected reconciler read failure'
  if "${COMPOSE[@]}" run --rm --no-deps \
    -e KCADM_BIN=/tmp/kcadm-read-failure.sh \
    -v "$SCRIPT_DIR/kcadm-read-failure.sh:/tmp/kcadm-read-failure.sh:ro" \
    keycloak-config >/dev/null 2>&1; then
    fail "reconciliation succeeded after an injected protocol-mapper read failure"
  fi
  unexpected_mapper_count=$(kcadm get \
    "client-scopes/$drift_scope_uuid/protocol-mappers/models" \
    -r e-skylab-test -c \
    | jq '[.[] | select(.name == "unexpected-account-mapper")] | length')
  [[ $unexpected_mapper_count == 1 ]] \
    || fail "failed reconciliation mutated mapper state after its read failed"
fi

# The session drift is production's hand-made state before the session settings entered
# config/account-center-realm.json: client sessions cut when idle (production's 30 minutes; 15 here,
# so the ordinary refresh token below tells an unrepaired client idle from the SSO idle of 30
# minutes), remember-me off; the SSO idle time is the 2 hours of before KM5.
# Production's 10-hour client max (36000) cannot be injected: Keycloak refuses a client session
# max above the realm SSO max ("Client session max lifespan cannot exceed realm SSO session max
# lifespan."), so the drifted client max stays under the drifted SSO max.
kcadm update realms/e-skylab-test \
  -s ssoSessionIdleTimeout=7200 \
  -s ssoSessionMaxLifespan=123 \
  -s rememberMe=false \
  -s ssoSessionIdleTimeoutRememberMe=0 \
  -s ssoSessionMaxLifespanRememberMe=0 \
  -s clientSessionIdleTimeout=900 \
  -s clientSessionMaxLifespan=120 \
  -s accessTokenLifespan=600 \
  -s webAuthnPolicyPasswordlessPasskeysEnabled=false \
  -s webAuthnPolicyPasswordlessMediation=none >/dev/null
kcadm update authentication/required-actions/UPDATE_PASSWORD \
  -r e-skylab-test -s enabled=false >/dev/null
stage_v2_inject_drift
stage_event_retention_inject_drift
stage_reset_choose_user_inject_drift

# The state production had before the Web handoff: account-center bound to
# account-center-browser, a copy of the realm browser flow with the native handoff
# subflow in front. The next pass must unbind the client and delete the flow with its
# subflow. The sky-native-handoff execution itself cannot be recreated (Admin REST refuses
# an unknown provider); Keycloak's deep delete never resolves providers, so the path is
# the same with or without it.
CURRENT_STAGE='retired native handoff flow fixture'
kcadm create 'authentication/flows/browser%20plus%20passkey/copy' \
  -r e-skylab-test -s 'newName=account-center-browser' >/dev/null
kcadm create authentication/flows/account-center-browser/executions/flow \
  -r e-skylab-test \
  -b '{"alias":"account-center-native-handoff","type":"basic-flow","provider":"basic-flow","priority":5,"description":"Redeems one-time Account Center native handoff codes"}' >/dev/null
legacy_flow_uuid=$(kcadm get authentication/flows -r e-skylab-test -c \
  | jq -r '.[] | select(.alias == "account-center-browser") | .id')
[[ -n $legacy_flow_uuid ]] || fail 'the retired client flow fixture was not created'
kcadm update "clients/$client_uuid" -r e-skylab-test \
  -s "authenticationFlowBindingOverrides.browser=$legacy_flow_uuid" >/dev/null
json_assert "$(kcadm get "clients/$client_uuid" -r e-skylab-test -c)" \
  '.authenticationFlowBindingOverrides.browser == $flow' \
  'the retired client flow binding was not injected' --arg flow "$legacy_flow_uuid"
kcadm get authentication/flows/account-center-native-handoff/executions -r e-skylab-test >/dev/null \
  || fail 'the retired native handoff subflow fixture was not created'

# A second pass proves both idempotence and drift repair.
CURRENT_STAGE='second reconciliation and drift repair'
"${COMPOSE[@]}" run --rm --no-deps -e KEYCLOAK_RABBITMQ_EVENTS=on keycloak-config >"$TEST_STATE_DIR/reconcile-second.log" 2>&1

[[ -n $client_uuid ]] || fail "account-center client was not created"

client=$(kcadm get "clients/$client_uuid" -r e-skylab-test -c)
json_assert "$client" '.standardFlowEnabled == true' 'authorization code flow is not enabled'
json_assert "$client" '.implicitFlowEnabled == false' 'implicit flow is enabled'
json_assert "$client" '.directAccessGrantsEnabled == false' 'direct grants are enabled'
json_assert "$client" '.serviceAccountsEnabled == false' 'service account is enabled'
json_assert "$client" '.publicClient == false' 'client is not confidential'
json_assert "$client" '.redirectUris == ["https://my.yildizskylab.com/api/auth/callback"]' 'redirect URI is not exact'
json_assert "$client" '.webOrigins == []' 'web origins are not empty/exact'
json_assert "$client" '.attributes["pkce.code.challenge.method"] == "S256"' 'S256 PKCE is not required'
json_assert "$client" '.attributes["require.pushed.authorization.requests"] == "true"' 'PAR is not required'
json_assert "$client" '.attributes["backchannel.logout.url"] == "https://my.yildizskylab.com/api/auth/backchannel-logout"' 'backchannel logout URL differs'
json_assert "$client" '.attributes["backchannel.logout.session.required"] == "true"' 'backchannel session requirement is off'

realm=$(kcadm get realms/e-skylab-test -c)
json_assert "$realm" \
  '.sslRequired == "external" and .registrationAllowed == false and .resetPasswordAllowed == true and .accessCodeLifespanUserAction == 300 and .internationalizationEnabled == true and .defaultLocale == "tr" and (.supportedLocales | sort) == ["en", "tr"] and .loginTheme == "e-skylab-theme"' \
  'realm security or theme desired state differs'
# Sessions: 30 minutes idle and 12 hours at most (NIST SP 800-63B-3 AAL2); remember-me 7 days idle
# and 30 days at most; client sessions inherit the SSO session (0), so a refresh token lives as long
# as the SSO session does.
# Access tokens live 5 minutes: a role change reaches the person with the next token.
json_assert "$realm" \
  '.accessTokenLifespan == 300 and .ssoSessionIdleTimeout == 1800 and .ssoSessionMaxLifespan == 43200 and .rememberMe == true and .ssoSessionIdleTimeoutRememberMe == 604800 and .ssoSessionMaxLifespanRememberMe == 2592000 and .clientSessionIdleTimeout == 0 and .clientSessionMaxLifespan == 0' \
  'realm session desired state differs'
grep -Eq '^\[reconcile\] realm session, login and theme settings: updated \(.*clientSessionIdleTimeout' \
  "$TEST_STATE_DIR/reconcile-second.log" \
  || fail 'the second reconciliation did not report repairing the realm session settings'
json_assert "$realm" \
  '.webAuthnPolicyPasswordlessRpEntityName == "SKY LAB" and .webAuthnPolicyPasswordlessResidentKey == "required" and .webAuthnPolicyPasswordlessUserVerificationRequirement == "required" and .webAuthnPolicyPasswordlessPasskeysEnabled == true and .webAuthnPolicyPasswordlessMediation == "conditional"' \
  'passwordless WebAuthn desired state differs'

required_actions=$(kcadm get authentication/required-actions -r e-skylab-test -c)
for required_action in UPDATE_PASSWORD CONFIGURE_TOTP webauthn-register-passwordless delete_credential; do
  json_assert "$required_actions" \
    '[.[] | select(.alias == $alias and .enabled == true and .defaultAction == false)] | length == 1' \
    "required action $required_action differs" \
    --arg alias "$required_action"
done

assert_account_center_uses_the_realm_browser_flow
grep -Fq '[reconcile] client account-center browser flow binding: updated (removed; the realm browser flow applies)' \
  "$TEST_STATE_DIR/reconcile-second.log" \
  || fail 'reconciliation did not report removing the retired client flow binding'
grep -Fq '[reconcile] authentication flow account-center-browser: deleted (with its retired native handoff subflow)' \
  "$TEST_STATE_DIR/reconcile-second.log" \
  || fail 'reconciliation did not report deleting the retired client flow'
active_browser_flow_after_repair=$(kcadm get \
  'authentication/flows/browser%20plus%20passkey/executions' \
  -r e-skylab-test -c | jq -S -c '.')
[[ $(lbe_flow_shape <<<"$active_browser_flow_after_repair") == "$(lbe_flow_shape <<<"$active_browser_flow_before")" ]] \
  || fail 'retiring the client flow mutated the active realm browser flow'
json_assert "$(kcadm get realms/e-skylab-test -c)" '.browserFlow == "browser plus passkey"' \
  'retiring the client flow changed the realm browser flow binding'

scope_count=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq '[.[] | select(.name == "account-center-account-api")] | length')
[[ $scope_count == 1 ]] || fail "Account API client scope is missing or duplicated"
core_scope_count=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq '[.[] | select(.name == "account-center-core-claims")] | length')
[[ $core_scope_count == 1 ]] || fail "Account Center core-claims scope is missing or duplicated"
skyapp_scope_count=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq '[.[] | select(.name == "skyapp-account-center-audience")] | length')
[[ $skyapp_scope_count == 1 ]] || fail "skyapp audience scope is missing or duplicated"

built_in_scope_after=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -c '[.[] | select(.name != "account-center-account-api" and .name != "account-center-core-claims" and .name != "skyapp-account-center-audience" and .name != "skyforms-forms-audience" and .name != "skyforms-groups" and .name != "skyforms-core-audience" and .name != "skyapp-core-audience" and .name != "frontend-main-core-audience" and .name != "frontend-arge-core-audience" and .name != "skycms-audience" and .name != "skynotify-api-audience" and .name != "skynotify-core-audience" and .name != "skymail-api-audience" and .name != "skymail-core-audience" and .name != "admin-panel-api-audience" and .name != "admin-panel-skynotify-audience" and .name != "admin-panel-skynotify-roles" and .name != "api-docs-api-audience" and .name != "api-docs-groups") | {id, name}] | sort_by(.id)')
[[ $built_in_scope_after == "$built_in_scope_snapshot" ]] \
  || fail "a built-in client scope id or name was mutated"

while IFS= read -r built_in_scope_uuid; do
  built_in_mappers=$(kcadm get \
    "client-scopes/$built_in_scope_uuid/protocol-mappers/models" \
    -r e-skylab-test -c)
  json_assert "$built_in_mappers" \
    '[.[] | select(.name == "account-api-audience" or .name == "account-api-core-audience" or .name == "account-api-skynotify-audience" or .name == "account-api-manage-account" or .name == "account-api-view-profile" or .name == "account-api-manage-account-links" or .name == "account-api-roles" or .name == "account-api-sky-authorization" or .name == "account-center-audience" or .name == "sky_session_lifetime" or .name == "sky_embed")] | length == 0' \
    "an Account Center mapper was injected into built-in scope $built_in_scope_uuid"
done < <(jq -r '.[].id' <<<"$built_in_scope_snapshot")

scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "account-center-account-api") | .id')
scope=$(kcadm get "client-scopes/$scope_uuid" -r e-skylab-test -c)
json_assert "$scope" '.protocol == "openid-connect" and .attributes["include.in.token.scope"] == "false"' 'Account API scope drift was not repaired'
mappers=$(kcadm get "client-scopes/$scope_uuid/protocol-mappers/models" -r e-skylab-test -c)
json_assert "$mappers" 'length == 8' 'unexpected or duplicate Account API mappers remain'
json_assert "$mappers" '[.[] | select(.name == "account-api-audience" and .config["included.client.audience"] == "account")] | length == 1' 'Account API audience mapper differs'
json_assert "$mappers" '[.[] | select(.name == "account-api-manage-account" and .protocolMapper == "oidc-hardcoded-role-mapper" and .config.role == "account.manage-account")] | length == 1' 'Account API manage-account role mapper differs'
json_assert "$mappers" '[.[] | select(.name == "account-api-view-profile" and .protocolMapper == "oidc-hardcoded-role-mapper" and .config.role == "account.view-profile")] | length == 1' 'Account API view-profile role mapper differs'
json_assert "$mappers" '[.[] | select(.name == "account-api-roles" and .config["usermodel.clientRoleMapping.clientId"] == "account")] | length == 1' 'Account API role mapper differs'

core_scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "account-center-core-claims") | .id')
core_scope=$(kcadm get "client-scopes/$core_scope_uuid" -r e-skylab-test -c)
json_assert "$core_scope" \
  '.protocol == "openid-connect" and .attributes["include.in.token.scope"] == "false"' \
  'Account Center core-claims scope drift was not repaired'
core_mappers=$(kcadm get \
  "client-scopes/$core_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test -c)
json_assert "$core_mappers" \
  'length == 6 and ([.[].name] | sort) == ["auth_time", "department", "sky_embed", "sky_session_lifetime", "sub", "university"]' \
  'unexpected, profile or email mappers remain in the core-claims scope'
# The same claim shape as the realm's department_ve_university_to_jwt scope (String, single
# value), but only in the access token and introspection: core reads them there.
json_assert "$core_mappers" \
  '[.[] | select((.name == "university" or .name == "department") and .protocolMapper == "oidc-usermodel-attribute-mapper" and .config["user.attribute"] == .name and .config["claim.name"] == .name and .config["jsonType.label"] == "String" and .config.multivalued == "false" and .config["access.token.claim"] == "true" and .config["introspection.token.claim"] == "true" and .config["id.token.claim"] == "false" and .config["userinfo.token.claim"] == "false")] | length == 2' \
  'source-controlled university and department mapper contract differs'
grep -Eq '^\[reconcile\] protocol mappers of scope [^ ]+: updated \(.*\+university' \
  "$TEST_STATE_DIR/reconcile-second.log" \
  || fail 'the second reconciliation did not recreate the deleted university mapper'
grep -Eq '^\[reconcile\] protocol mappers of scope [^ ]+: updated \(.*~department' \
  "$TEST_STATE_DIR/reconcile-second.log" \
  || fail 'the second reconciliation did not repair the drifted department mapper'
json_assert "$core_mappers" \
  '[.[] | select(.name == "sky_session_lifetime" and .protocolMapper == "sky-session-lifetime-mapper" and .config["id.token.claim"] == "true" and .config["access.token.claim"] == "true" and .config["introspection.token.claim"] == "true")] | length == 1' \
  'source-controlled sky_session_lifetime mapper contract differs'
json_assert "$core_mappers" \
  '[.[] | select(.name == "sky_embed" and .protocolMapper == "oidc-usersessionmodel-note-mapper" and .config["user.session.note"] == "sky.embed" and .config["claim.name"] == "sky_embed" and .config["jsonType.label"] == "String" and .config["id.token.claim"] == "true" and .config["access.token.claim"] == "true" and .config["userinfo.token.claim"] == "false")] | length == 1' \
  'source-controlled sky_embed mapper contract differs'
json_assert "$core_mappers" \
  '[.[] | select(.name == "sub" and .protocolMapper == "oidc-sub-mapper" and .config["access.token.claim"] == "true" and .config["introspection.token.claim"] == "true")] | length == 1' \
  'source-controlled sub mapper contract differs'
json_assert "$core_mappers" \
  '[.[] | select(.name == "auth_time" and .protocolMapper == "oidc-usersessionmodel-note-mapper" and .config["user.session.note"] == "AUTH_TIME" and .config["claim.name"] == "auth_time" and .config["jsonType.label"] == "long" and .config["id.token.claim"] == "true" and .config["access.token.claim"] == "true" and .config["introspection.token.claim"] == "true")] | length == 1' \
  'source-controlled auth_time mapper contract differs'

skyapp_scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "skyapp-account-center-audience") | .id')
skyapp_scope=$(kcadm get "client-scopes/$skyapp_scope_uuid" -r e-skylab-test -c)
json_assert "$skyapp_scope" \
  '.protocol == "openid-connect" and .attributes["include.in.token.scope"] == "false"' \
  'skyapp audience scope drift was not repaired'
skyapp_mappers=$(kcadm get \
  "client-scopes/$skyapp_scope_uuid/protocol-mappers/models" \
  -r e-skylab-test -c)
json_assert "$skyapp_mappers" \
  'length == 1 and .[0].name == "account-center-audience" and .[0].protocolMapper == "oidc-audience-mapper" and .[0].config["included.client.audience"] == "account-center" and .[0].config["access.token.claim"] == "true"' \
  'skyapp account-center audience mapper drift was not repaired'
skyapp_default_scopes=$(kcadm get \
  "clients/$skyapp_client_uuid/default-client-scopes" \
  -r e-skylab-test -c)
json_assert "$skyapp_default_scopes" \
  '[.[] | select(.id == $scope and .name == "skyapp-account-center-audience")] | length == 1' \
  'skyapp audience scope is not attached as a default scope' \
  --arg scope "$skyapp_scope_uuid"
# The in-app inbox (iletisim-servisi 04, 08): sky-app's access token also names skynotify, from the
# SkyNotify UI's own audience scope, kept among sky-app's default scopes.
skyapp_skynotify_scope_uuid=$(kcadm get client-scopes -r e-skylab-test -c \
  | jq -r '.[] | select(.name == "skynotify-api-audience") | .id')
[[ -n $skyapp_skynotify_scope_uuid && $skyapp_skynotify_scope_uuid != *$'\n'* ]] \
  || fail 'the skynotify-api-audience scope is missing or duplicated'
json_assert "$skyapp_default_scopes" \
  '[.[] | select(.id == $scope)] | length == 1' \
  'skynotify-api-audience is not a default scope of skyapp' \
  --arg scope "$skyapp_skynotify_scope_uuid"
json_assert "$(kcadm get "clients/$skyapp_client_uuid/optional-client-scopes" -r e-skylab-test -c)" \
  '[.[] | select(.id == $scope)] | length == 0' \
  'skynotify-api-audience is an optional scope of skyapp' \
  --arg scope "$skyapp_skynotify_scope_uuid"
stage_login_audiences_after_second_reconciliation
stage_admin_panel_after_second_reconciliation

default_scopes=$(kcadm get "clients/$client_uuid/default-client-scopes" -r e-skylab-test -c)
json_assert "$default_scopes" \
  '([.[].name] | sort) == ["account-center-account-api", "account-center-core-claims"]' \
  'unexpected Account Center default client scopes remain'
optional_scopes=$(kcadm get "clients/$client_uuid/optional-client-scopes" -r e-skylab-test -c)
json_assert "$optional_scopes" \
  'length == 0' \
  'unexpected Account Center optional client scopes remain'

account_roles=$(kcadm get \
  "clients/$client_uuid/scope-mappings/clients/$account_client_uuid" \
  -r e-skylab-test -c)
json_assert "$account_roles" \
  '([.[].name] | sort) == ["manage-account", "manage-account-links", "view-profile"]' \
  'unexpected Account API role mappings remain'
default_account_roles=$(kcadm get \
  "roles-by-id/$default_role_uuid/composites/clients/$account_client_uuid" \
  -r e-skylab-test -c)
json_assert "$default_account_roles" \
  '([.[].name] | map(select(. == "manage-account" or . == "view-profile"))) | length == 0' \
  'Account Center reconciliation granted Account REST roles realm-wide'

config_client_uuid=$(kcadm get clients -r e-skylab-test -c \
  | jq -r '.[] | select(.clientId == "account-center-config") | .id')
config_client=$(kcadm get "clients/$config_client_uuid" -r e-skylab-test -c)
json_assert "$config_client" \
  '.serviceAccountsEnabled == true and .standardFlowEnabled == false and .directAccessGrantsEnabled == false and .fullScopeAllowed == false' \
  'configuration client is not service-account-only'
config_service_user=$(kcadm get "clients/$config_client_uuid/service-account-user" \
  -r e-skylab-test -c | jq -r .id)
realm_management_uuid=$(kcadm get clients -r e-skylab-test -c \
  | jq -r '.[] | select(.clientId == "realm-management") | .id')
config_roles=$(kcadm get \
  "users/$config_service_user/role-mappings/clients/$realm_management_uuid" \
  -r e-skylab-test -c)
json_assert "$config_roles" \
  '([.[].name] | sort) == ["manage-clients", "manage-realm", "view-clients", "view-realm"]' \
  'configuration client realm-management roles exceed the allowlist'

stage_v2_assert_realm_identity
stage_event_retention_after_second_reconciliation
stage_reset_choose_user_after_second_reconciliation
stage_v2_assert_user_profile
stage_v2_assert_account_api_scope
stage_v2_assert_mailer_client
# A drift that the reconciler reports and the operator script repairs: the realm ends as it began,
# so one group proves it.
if group_runs erasure; then
  stage_v2_mailer_drift_is_reported
fi

# The shared realm prefix of every group ends here.

# Account erasure (ADR-0051, ticket 03): the operator script builds the core-erasure client, its
# erase scopes and roles; the reconciler verifies them. It runs before the no-op reconciliation so
# that run proves the verification writes nothing. The other groups get only the state it leaves
# (core's SkyNotify roles, skycms and forms, core-erasure applied, one full reconciliation).
if group_runs erasure; then
  CURRENT_STAGE='core-erasure client operator script and reconciler verification'
  ERASURE_COMPOSE_FILE="$COMPOSE_FILE" \
    ERASURE_ADMIN_CONFIG="$ADMIN_CONFIG" \
    ERASURE_REALM="$V2_REALM" \
    "$SCRIPT_DIR/core-erasure-client.sh"
else
  CURRENT_STAGE='core-erasure client fixture (group setup, no contract)'
  ERASURE_COMPOSE_FILE="$COMPOSE_FILE" \
    ERASURE_ADMIN_CONFIG="$ADMIN_CONFIG" \
    ERASURE_REALM="$V2_REALM" \
    ERASURE_FIXTURE_ONLY=1 \
    "$SCRIPT_DIR/core-erasure-client.sh"
fi

if group_runs roles; then
  # After core-erasure-client.sh made forms and skycms: the admin panel's token and token exchange,
  # before the no-op reconciliation so that run proves the step writes nothing more.
  stage_admin_panel_tokens
  # The operator seeds core's resource roles; the no-op reconciliation after it must leave them.
  stage_core_roles_seeded_by_operator
  # The same operator runs seeded SkyNotify's Privileged role.
  stage_skynotify_roles_seeded_by_operator
  # And SkyMail's: YK's two roles, DK's read role.
  stage_skymail_roles_seeded_by_operator
  # api-docs: the SkyNotify role made by hand above enters its scope; real tokens of YK's roles, the
  # refused flows, the 4 KiB bound in 30 groups and the overage marker in 31.
  stage_api_docs_tokens
elif group_runs roles-noop; then
  # What the roles group's operator stages leave, but core's service roles, which come next.
  setup_operator_state without-service-roles
fi

if group_runs roles-noop; then
  # The operator grants core's service roles to the forms service account (forms exists since
  # core-erasure-client.sh); the no-op reconciliation after it must only verify.
  stage_core_service_roles_granted_by_operator
  # SkyMail's service token, its old-name guard and its operator step from nothing (the sandbox path).
  stage_skymail_after_operator_steps
  # api-docs' operator step from nothing (the sandbox path); the no-op run below then proves the full
  # reconciliation leaves what it made.
  stage_api_docs_operator_step
  # admin-token-authz K1: what core, forms and inscribed read survives the panel's token exchange
  # for a Privileged person (core's roles as seeded above), a Leader and a plain member.
  stage_admin_panel_exchange_claims
  # The realm as Keycloak 26.8.2's upgrade leaves a 26.7.4 one (no kc-admin-api on the callers): the
  # reconciler identity is refused, the admin-api operator step repairs it; the no-op run below then
  # proves the full reconciliation leaves what it gave.
  stage_admin_api_audience_after_upgrade

  stage_v2_reconcile_noop
  # Right after the no-op run: the realm is reconciled, so the dry run must withhold nothing.
  stage_v2_reconcile_check
  # CI makes this stage in the login groups, one half each (the list of groups at the top).
  [[ $INTEGRATION_GROUP != all ]] || stage_reconcile_session_parity check apply
  stage_event_retention_after_noop_reconciliation
  stage_reset_choose_user_after_noop_reconciliation
  stage_v2_identity_guardrails
elif group_runs login login-rollback spi; then
  # The later reconciliations of these groups (K4's no-op runs among them) must find what the
  # operator stages above leave; without it they would warn about unseeded roles.
  setup_operator_state
fi

# The reconciliation session's byte equality, a roles-noop stage of the full run (above): CI makes
# one half in each login group, on a copy of the realm as it is here (the order of the full run) while
# their own stages go on.
if [[ $INTEGRATION_GROUP == login ]]; then
  start_session_parity_on_copy check
elif [[ $INTEGRATION_GROUP == login-rollback ]]; then
  start_session_parity_on_copy apply
fi

if group_runs erasure; then
  # A1c: the operator adoption of verified legacy primaries as the Personal e-mail, in a throwaway
  # realm that takes the reconciled User Profile: dry run, apply, then a run that writes nothing.
  CURRENT_STAGE='legacy personal e-mail adoption operator script'
  LEGACY_EMAIL_COMPOSE_FILE="$COMPOSE_FILE" \
    LEGACY_EMAIL_ADMIN_CONFIG="$ADMIN_CONFIG" \
    LEGACY_EMAIL_SOURCE_REALM="$V2_REALM" \
    "$SCRIPT_DIR/legacy-personal-email-adoption.sh"

  # Account erasure ticket 09: which personal data Keycloak's admin and user events keep once
  # core's saga has deleted a person, and what each remedy does, in a throwaway realm with
  # production's event settings that takes the reconciled User Profile.
  CURRENT_STAGE='erasure event PII evidence'
  EVENT_PII_COMPOSE_FILE="$COMPOSE_FILE" \
    EVENT_PII_ADMIN_CONFIG="$ADMIN_CONFIG" \
    EVENT_PII_SOURCE_REALM="$V2_REALM" \
    "$SCRIPT_DIR/erasure-event-pii.sh"
fi

if group_runs roles; then
  stage_group_overage_mapper
fi

group_runs login login-rollback spi || finish_group

CURRENT_STAGE='minimal openid PAR contract'
discovery=$(curl --fail --silent --show-error \
  http://localhost:18080/realms/e-skylab-test/.well-known/openid-configuration)
json_assert "$discovery" '.pushed_authorization_request_endpoint == "http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/ext/par/request"' 'PAR endpoint is not advertised'

client_secret=$(kcadm get "clients/$client_uuid/client-secret" -r e-skylab-test -c | jq -r .value)
[[ -n $client_secret && $client_secret != null ]] || fail "client secret was not generated"

CURRENT_STAGE='skyapp account-center audience token contract'
skyapp_token_response=$(curl --fail --silent --show-error \
  --data-urlencode grant_type=password \
  --data-urlencode client_id=skyapp \
  --data-urlencode username=account-fixture \
  --data-urlencode password=fixture-password-change-me \
  --data-urlencode scope=openid \
  http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/token)
skyapp_access_token=$(jq -r .access_token <<<"$skyapp_token_response")
[[ -n $skyapp_access_token && $skyapp_access_token != null ]] \
  || fail 'skyapp direct grant did not return an access token'
# The refresh token of an ordinary session lives as long as the SSO session's 30-minute idle time:
# the realm's client session settings are 0 (inherited), so nothing else cuts it.
json_assert "$skyapp_token_response" '.refresh_expires_in >= 1790 and .refresh_expires_in <= 1800' \
  'an ordinary refresh token does not live for the SSO session idle time (30 minutes)'
skyapp_payload_segment=$(cut -d. -f2 <<<"$skyapp_access_token")
case $((${#skyapp_payload_segment} % 4)) in
  2) skyapp_payload_segment="${skyapp_payload_segment}==" ;;
  3) skyapp_payload_segment="${skyapp_payload_segment}=" ;;
esac
skyapp_payload=$(tr '_-' '/+' <<<"$skyapp_payload_segment" | base64 --decode)
json_assert "$skyapp_payload" \
  '.azp == "skyapp" and ((.aud == "account-center") or ((.aud | type) == "array" and (.aud | index("account-center") != null)))' \
  'skyapp access token is missing the account-center audience or changed azp'

par_response=$(curl --fail --silent --show-error \
  --user "account-center:$client_secret" \
  --data-urlencode client_id=account-center \
  --data-urlencode response_type=code \
  --data-urlencode scope=openid \
  --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
  --data-urlencode code_challenge=QWxhZGRpbjpPcGVuU2VzYW1lMTIzNDU2Nzg5MDEyMzQ1Njc \
  --data-urlencode code_challenge_method=S256 \
  http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/ext/par/request)
json_assert "$par_response" '.request_uri | startswith("urn:ietf:params:oauth:request_uri:")' 'PAR request was not accepted'

wrong_redirect_status=$(curl --silent --show-error \
  --output "$TEST_STATE_DIR/wrong-redirect.json" \
  --write-out '%{http_code}' \
  --user "account-center:$client_secret" \
  --data-urlencode client_id=account-center \
  --data-urlencode response_type=code \
  --data-urlencode scope=openid \
  --data-urlencode redirect_uri=https://attacker.invalid/callback \
  --data-urlencode code_challenge=QWxhZGRpbjpPcGVuU2VzYW1lMTIzNDU2Nzg5MDEyMzQ1Njc \
  --data-urlencode code_challenge_method=S256 \
  http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/ext/par/request)
[[ $wrong_redirect_status == 400 ]] || fail "PAR accepted a non-allowlisted redirect URI"

plain_pkce_status=$(curl --silent --show-error \
  --output "$TEST_STATE_DIR/plain-pkce.json" \
  --write-out '%{http_code}' \
  --user "account-center:$client_secret" \
  --data-urlencode client_id=account-center \
  --data-urlencode response_type=code \
  --data-urlencode scope=openid \
  --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
  --data-urlencode code_challenge=plain-code-challenge-that-is-long-enough-for-pkce \
  --data-urlencode code_challenge_method=plain \
  http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/ext/par/request)
[[ $plain_pkce_status == 400 ]] || fail "PAR accepted plain PKCE"

request_uri=$(jq -r .request_uri <<<"$par_response")
request_uri_query=$(jq -rn --arg value "$request_uri" '$value | @uri')
CURRENT_STAGE='login theme render smoke test'
login_page=$(curl --fail --silent --show-error --location \
  --cookie-jar "$TEST_STATE_DIR/login.cookies" \
  --cookie "$TEST_STATE_DIR/login.cookies" \
  "http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/auth?client_id=account-center&request_uri=$request_uri_query")
[[ $login_page == *e-skylab-theme* ]] \
  || fail "the configured SKY LAB login theme did not render"

CURRENT_STAGE='AIA PAR acceptance'
aia_par_response=$(curl --fail --silent --show-error \
  --user "account-center:$client_secret" \
  --data-urlencode client_id=account-center \
  --data-urlencode response_type=code \
  --data-urlencode scope=openid \
  --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
  --data-urlencode code_challenge=QWxhZGRpbjpPcGVuU2VzYW1lMTIzNDU2Nzg5MDEyMzQ1Njc \
  --data-urlencode code_challenge_method=S256 \
  --data-urlencode kc_action=UPDATE_PASSWORD \
  http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/ext/par/request)
json_assert "$aia_par_response" \
  '.request_uri | startswith("urn:ietf:params:oauth:request_uri:")' \
  'allowlisted UPDATE_PASSWORD AIA PAR request was not accepted'

fixture_user_uuid=$(kcadm get users -r e-skylab-test -q username=account-fixture -c \
  | jq -r '.[] | select(.username == "account-fixture") | .id')

# PR #89 in the built (optimized) image, with the production browser flow and theme: once a live
# session is older than the client's max_age, the identity provider redirector (kc_idp_hint=OBS)
# sends the browser to Microsoft with exactly one prompt=login (SkyMicrosoftIdentityProviderFactory
# replaced Keycloak's own microsoft factory at kc.sh build). Microsoft is never called: only the
# Location header is read. tests/microsoft-reauthentication.sh covers the other cases in dev mode.
stage_microsoft_reauthentication() {
  CURRENT_STAGE='re-authentication forwarded to Microsoft as prompt=login (optimized image)'
  local client_secret=$1 cookies par url status headers="$TEST_STATE_DIR/ms-reauth.headers" hops=0 prompts
  kcadm delete identity-provider/instances/OBS -r "$V2_REALM" >/dev/null 2>&1 || true
  kcadm create identity-provider/instances -r "$V2_REALM" -s alias=OBS -s providerId=microsoft -s enabled=true \
    -s config.clientId=integration-client -s config.clientSecret=integration-secret \
    -s config.tenantId=00000000-0000-4000-8000-000000000001 >/dev/null
  v2_login_account_center ms-reauth fixture-password-change-me "$client_secret"
  cookies="$TEST_STATE_DIR/v2-login-ms-reauth.cookies"
  sleep 2
  par=$(curl --fail --silent --show-error --user "account-center:$client_secret" \
    --data-urlencode client_id=account-center --data-urlencode response_type=code --data-urlencode scope=openid \
    --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
    --data-urlencode code_challenge=QWxhZGRpbjpPcGVuU2VzYW1lMTIzNDU2Nzg5MDEyMzQ1Njc \
    --data-urlencode code_challenge_method=S256 --data-urlencode max_age=1 --data-urlencode kc_idp_hint=OBS \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/ext/par/request")
  url="http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/auth?client_id=account-center&request_uri=$(jq -r '.request_uri | @uri' <<<"$par")"
  while :; do
    status=$(curl --silent --show-error --output /dev/null --dump-header "$headers" --write-out '%{http_code}' \
      --cookie-jar "$cookies" --cookie "$cookies" "$url")
    [[ $status == 30[1237] ]] || fail "re-authentication: Keycloak answered HTTP $status instead of redirecting to Microsoft"
    url=$(awk 'tolower($1) == "location:" { print $2 }' "$headers" | tr -d '\r' | tail -n 1)
    [[ $url == http* ]] || url="http://localhost:18080$url"
    [[ $url != https://my.yildizskylab.com/* ]] || fail 're-authentication: max_age was not enforced (code without Microsoft)'
    [[ $url != https://login.microsoftonline.com/* ]] || break
    hops=$((hops + 1))
    ((hops < 10)) || fail 're-authentication: too many redirects before Microsoft'
  done
  prompts=$(tr '&' '\n' <<<"${url#*\?}" | sed -n 's/^prompt=//p' | paste -sd, -)
  [[ $prompts == login ]] || fail "re-authentication: prompt sent to Microsoft is '$prompts', wanted 'login'"
  kcadm delete identity-provider/instances/OBS -r "$V2_REALM" >/dev/null
}

if group_runs login; then
  # In a full run this also runs the reconciler's rollback half (login-rollback's stage).
  stage_login_by_either_email "$client_secret"
  stage_microsoft_reauthentication "$client_secret"
elif group_runs login-rollback; then
  stage_password_form_rollback_group "$client_secret"
fi

group_runs spi || finish_group

# The Web handoff (sky-handoff provider, ADR-0048), which replaced the retired native handoff:
# SkyApp mints a code, the WebView opens it with its proof and account-center signs in
# silently from the browser session. Its stages are named 'web handoff ...'.
CURRENT_STAGE='web handoff contract'
SKY_HANDOFF_COMPOSE_FILE="$COMPOSE_FILE" \
  SKY_HANDOFF_ADMIN_CONFIG="$ADMIN_CONFIG" \
  SKY_HANDOFF_CLIENT_SECRET="$client_secret" \
  "$SCRIPT_DIR/sky-handoff-contract.sh"

CURRENT_STAGE='real browser authorization-code login'
code_verifier=account-center-integration-code-verifier-0123456789abcdefghijklmnop
code_challenge=$(printf '%s' "$code_verifier" \
  | openssl dgst -binary -sha256 \
  | openssl base64 -A \
  | tr '+/' '-_' \
  | tr -d '=')
browser_par_response=$(curl --fail --silent --show-error \
  --user "account-center:$client_secret" \
  --data-urlencode client_id=account-center \
  --data-urlencode response_type=code \
  --data-urlencode scope=openid \
  --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
  --data-urlencode "code_challenge=$code_challenge" \
  --data-urlencode code_challenge_method=S256 \
  --data-urlencode state=integration-state \
  --data-urlencode nonce=integration-nonce \
  http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/ext/par/request)
browser_request_uri=$(jq -r .request_uri <<<"$browser_par_response")
browser_request_uri_query=$(jq -rn --arg value "$browser_request_uri" '$value | @uri')
browser_login_page=$(curl --fail --silent --show-error --location \
  --cookie-jar "$TEST_STATE_DIR/browser-login.cookies" \
  --cookie "$TEST_STATE_DIR/browser-login.cookies" \
  "http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/auth?client_id=account-center&request_uri=$browser_request_uri_query")
login_action_literals=$(grep -Eo '"loginAction"[[:space:]]*:[[:space:]]*"[^"]*"' \
  <<<"$browser_login_page" || true)
[[ $(grep -c . <<<"$login_action_literals") == 1 ]] \
  || fail "login theme did not expose one exact login action"
login_action_literal=$(sed -E \
  's/^"loginAction"[[:space:]]*:[[:space:]]*//' \
  <<<"$login_action_literals")
login_action=$(jq -r . <<<"$login_action_literal")
login_submit_status=$(curl --silent --show-error \
  --output "$TEST_STATE_DIR/login-submit.body" \
  --dump-header "$TEST_STATE_DIR/login-submit.headers" \
  --write-out '%{http_code}' \
  --cookie-jar "$TEST_STATE_DIR/browser-login.cookies" \
  --cookie "$TEST_STATE_DIR/browser-login.cookies" \
  --data-urlencode username=account-fixture \
  --data-urlencode password=fixture-password-change-me \
  --data-urlencode credentialId= \
  "$login_action")
[[ $login_submit_status == 302 ]] || fail "browser credential submission did not redirect"
authorization_redirects=$(awk '
  tolower($1) == "location:" {
    sub(/^[^:]*:[[:space:]]*/, "")
    sub(/\r$/, "")
    print
  }
' "$TEST_STATE_DIR/login-submit.headers")
[[ $(grep -c . <<<"$authorization_redirects") == 1 ]] \
  || fail "browser login did not return one exact authorization redirect"
authorization_redirect=$authorization_redirects
[[ $authorization_redirect == https://my.yildizskylab.com/api/auth/callback?* ]] \
  || fail "browser login redirected outside the exact callback"
[[ $authorization_redirect == *"state=integration-state"* ]] \
  || fail "browser authorization redirect lost state"
authorization_code=$(sed -n 's/.*[?&]code=\([^&]*\).*/\1/p' <<<"$authorization_redirect")
[[ -n $authorization_code ]] || fail "browser authorization redirect lacks a code"

CURRENT_STAGE='minimal openid ID and access token contract'
token_response=$(curl --fail --silent --show-error \
  --user "account-center:$client_secret" \
  --data-urlencode grant_type=authorization_code \
  --data-urlencode client_id=account-center \
  --data-urlencode "code=$authorization_code" \
  --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
  --data-urlencode "code_verifier=$code_verifier" \
  http://localhost:18080/realms/e-skylab-test/protocol/openid-connect/token)
access_token=$(jq -r .access_token <<<"$token_response")
[[ -n $access_token && $access_token != null ]] || fail "browser code exchange did not receive an access token"
token_header_segment=$(cut -d. -f1 <<<"$access_token")
case $((${#token_header_segment} % 4)) in
  2) token_header_segment="${token_header_segment}==" ;;
  3) token_header_segment="${token_header_segment}=" ;;
esac
token_header=$(tr '_-' '/+' <<<"$token_header_segment" | base64 --decode)
json_assert "$token_header" \
  '.alg == "RS256" and .typ == "JWT"' \
  'access token JOSE header differs from the pinned RS256/JWT contract'
token_payload_segment=$(cut -d. -f2 <<<"$access_token")
case $((${#token_payload_segment} % 4)) in
  2) token_payload_segment="${token_payload_segment}==" ;;
  3) token_payload_segment="${token_payload_segment}=" ;;
esac
token_payload=$(tr '_-' '/+' <<<"$token_payload_segment" | base64 --decode)
json_assert "$token_payload" \
  '((.aud | if type == "array" then . else [.] end) | sort) == ["account", "core", "skynotify"] and .azp == "account-center" and .scope == "openid" and ((.resource_access.account.roles | index("manage-account")) != null) and ((.resource_access.account.roles | index("view-profile")) != null)' \
  'issued token differs from the exact audience, authorized-party, scope or required-role contract'
stage_v2_assert_token_contract "$token_payload"

id_token=$(jq -r .id_token <<<"$token_response")
[[ -n $id_token && $id_token != null ]] || fail "minimal openid request did not receive an ID token"
id_token_payload_segment=$(cut -d. -f2 <<<"$id_token")
case $((${#id_token_payload_segment} % 4)) in
  2) id_token_payload_segment="${id_token_payload_segment}==" ;;
  3) id_token_payload_segment="${id_token_payload_segment}=" ;;
esac
id_token_payload=$(tr '_-' '/+' <<<"$id_token_payload_segment" | base64 --decode)
now_epoch=$(date +%s)
json_assert "$id_token_payload" \
  '(.sub | type) == "string" and (.sub | length) > 0 and (.sid | type) == "string" and (.sid | length) > 0 and (.auth_time | type) == "number" and .auth_time == (.auth_time | floor) and .auth_time > 0 and .auth_time <= $now' \
  'ID token lacks a non-future integer auth_time, sub or sid' \
  --argjson now "$now_epoch"

CURRENT_STAGE='Account REST profile contract'
account_profile=$(curl --fail --silent --show-error \
  -H "Authorization: Bearer $access_token" \
  -H 'Accept: application/json' \
  http://localhost:18080/realms/e-skylab-test/account/)
json_assert "$account_profile" \
  '.username == "account-fixture" and .email == "account-fixture@example.invalid"' \
  'live Account REST profile contract failed'

stage_v2_assert_claim_surfaces "$access_token" "$id_token_payload" "$client_secret"
stage_v2_admin_rest_is_not_reachable_with_account_center_tokens "$client_secret"
stage_v2_assert_ytu_claims "$client_secret"

# From here to stage_rabbitmq_credential_events, every credential change is counted.
rabbitmq_credential_events_open
person_removes_sign_in_account "$access_token"

CURRENT_STAGE='real Chromium login and AIA contracts'
real_browser_config="$TEST_STATE_DIR/real-keycloak-browser.json"
jq -n \
  --arg baseUrl 'http://localhost:18080' \
  --arg callbackUrl 'https://my.yildizskylab.com/api/auth/callback' \
  --arg clientId 'account-center' \
  --arg clientSecret "$client_secret" \
  --arg username 'account-fixture' \
  --arg password 'fixture-password-change-me' \
  --arg changedPassword 'fixture-password-changed-by-browser' \
  '{
    baseUrl: $baseUrl,
    callbackUrl: $callbackUrl,
    clientId: $clientId,
    clientSecret: $clientSecret,
    username: $username,
    password: $password,
    changedPassword: $changedPassword
  }' \
  >"$real_browser_config"
chmod 0600 "$real_browser_config"
(
  cd "$SCRIPT_DIR/../theme"
  REAL_KEYCLOAK_BROWSER_CONFIG="$real_browser_config" \
    npx --no-install playwright test \
      --config=playwright.integration.config.ts \
      tests/integration/real-keycloak.spec.ts
)
# The Chromium stage changed the password and left a TOTP credential behind; the passkey
# cleanup stage logs the fixture person in again, so restore a password-only account first.
kcadm set-password \
  -r e-skylab-test \
  --userid "$fixture_user_uuid" \
  --new-password fixture-password-change-me \
  --temporary=false >/dev/null
while IFS= read -r otp_credential_id; do
  [[ -n $otp_credential_id ]] || continue
  kcadm delete "users/$fixture_user_uuid/credentials/$otp_credential_id" -r e-skylab-test >/dev/null
done < <(kcadm get "users/$fixture_user_uuid/credentials" -r e-skylab-test -c \
  | jq -r '.[] | select(.type == "otp") | .id')
stage_v2_passkey_cleanup "$client_secret"

# K5 runs before the sky-account contract on purpose: it writes the real keycloak-mailer
# secret into the sender's mount. Afterwards the contract's personal e-mail code travels the
# production path (a SkyNotify task under keycloak.personal-email-confirm) and the contract reads
# it there; run later, the sender still holds the placeholder, falls back to SMTP, and the
# contract would only prove the fallback.
stage_k5_system_mail_through_skynotify
# K4b after K5: its reset mails leave through SkyNotify and the stage reads them there.
stage_reset_by_either_email "$client_secret"
# eskylab-login-ux 23: the reset asks a person with OTP for the code, never for a new authenticator.
stage_reset_verifies_otp "$client_secret"
stage_reset_otp_guard
# The Club e-mail after K4b: its reset mails leave through SkyNotify too.
stage_club_email "$client_secret"
# SkyMail's writer of the Club e-mail (ortak-kutu 30): skymail-service's club-email:write comes from
# the service-roles operator step (setup_operator_state, or the roles-noop stages of a full run).
stage_sky_club_email_contract "$client_secret"

# The sky-account SPI contract runs against the same realm: bearer guard, Verified
# YTÜ lock, brute force, sudo binding, password/TOTP/username flows and events.
CURRENT_STAGE='sky-account SPI contract'
SKY_ACCOUNT_COMPOSE_FILE="$COMPOSE_FILE" \
  SKY_ACCOUNT_ADMIN_CONFIG="$ADMIN_CONFIG" \
  SKY_ACCOUNT_CLIENT_SECRET="$client_secret" \
  "$SCRIPT_DIR/sky-account-contract.sh"

# Bilet 11 runs against the exact optimized candidate too. No test-only clock provider enters
# the production image: expiry is exercised by the standalone harness and unit tests instead.
CURRENT_STAGE='sky-account Sudo e-mail code contract'
SUDO_EMAIL_BASE_URL=http://127.0.0.1:18080 \
  SUDO_EMAIL_ADMIN_PASSWORD=integration-admin-password \
  SUDO_EMAIL_MAIL_URL=http://127.0.0.1:18025 \
  SUDO_EMAIL_MAIL_CONTAINER=mailpit \
  SUDO_EMAIL_SKYNOTIFY_CONTAINER="$("${COMPOSE[@]}" ps -q skynotify)" \
  SUDO_EMAIL_KEYCLOAK_CONTAINER="$KCADM_CONTAINER" \
  SUDO_EMAIL_PLAYWRIGHT_MODULE="$SCRIPT_DIR/../theme/node_modules/@playwright/test/index.mjs" \
  node "$SCRIPT_DIR/sudo-email-code.mjs"

# The passkey ceremony runs a Chromium virtual authenticator against the SPI: register a
# passkey from an allowed my.-like origin, see it in GET identity, log in on Keycloak's own
# login page with it (RP-ID compatibility), sudo by passkey, and prove the refusals. It runs
# twice on the same page server, each time with its own throwaway person and the passwordless
# policy pointed at that run: the page origin is the one extra origin (production names only
# https://my.yildizskylab.com) and Keycloak's own origin comes from its base URI.
#   1. localhost: rpId=localhost, the page on http://localhost:18081, Keycloak on
#      http://localhost:18080; the disallowed origin http://localhost:18082 proves rejection.
#   2. parent domain (K3b-t), the production relationship (my.yildizskylab.com and
#      e.yildizskylab.com share rpId=yildizskylab.com): the passkey is registered on
#      http://my.yildizskylab.test:18081 and signs in on Keycloak at
#      http://e.yildizskylab.test:18080 (the realm frontend URL, for this run only) under
#      rpId=yildizskylab.test. The sibling http://other.yildizskylab.test:18082 is refused by the
#      server, a page on another registrable domain (http://my.attacker.test:18082) by the
#      browser. The spec maps these names to 127.0.0.1 inside Chromium only; the harness keeps
#      calling Keycloak on http://localhost:18080. A single-label parent (my.localtest under
#      rpId=localtest) is not possible: browsers accept only a registrable domain as RP ID.
CURRENT_STAGE='sky-account passkey ceremony'
webauthn_realm_before=$(kcadm get "realms/e-skylab-test" -c \
  | jq -c '{webAuthnPolicyPasswordlessRpId, webAuthnPolicyPasswordlessExtraOrigins, frontendUrl: (.attributes.frontendUrl // "")}')
webauthn_page_log="$TEST_STATE_DIR/webauthn-page.log"
WEBAUTHN_PAGE_PORT=18081 WEBAUTHN_PAGE_DISALLOWED_PORT=18082 \
  node "$SCRIPT_DIR/webauthn-page.mjs" >"$webauthn_page_log" 2>&1 &
webauthn_page_pid=$!
# The page server is a plain background process; stop it explicitly on both paths rather than
# installing an EXIT trap that would clobber the compose teardown registered at startup.
webauthn_stop_page() {
  if [[ -n ${webauthn_page_pid:-} ]]; then
    kill "$webauthn_page_pid" >/dev/null 2>&1 || true
    wait "$webauthn_page_pid" 2>/dev/null || true
    webauthn_page_pid=''
  fi
}
for _ in $(seq 1 30); do
  if curl --fail --silent --show-error http://localhost:18081/ >/dev/null 2>&1 \
    && curl --fail --silent --show-error http://localhost:18082/ >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
if ! curl --fail --silent --show-error http://localhost:18081/ >/dev/null 2>&1; then
  webauthn_stop_page
  fail 'the WebAuthn ceremony page did not become ready on http://localhost:18081'
fi

# One ceremony run. The ceremony gets its own person: sky-account rate limits are per user and
# per fixed 15-minute window, and the contract stage above deliberately exhausts the fixture
# user's sudo budget. A throwaway user keeps the ceremony independent of that and of leftover
# credentials; it is removed (with its passkey) at the end of the run.
webauthn_ceremony() {
  local label=$1 rp_id=$2 page_origin=$3 disallowed_origin=$4 foreign_origin=$5
  local username="passkey-$label" config_file="$TEST_STATE_DIR/webauthn-integration-$label.json"
  local stale_user user_uuid user_password
  kcadm update realms/e-skylab-test \
    -s "webAuthnPolicyPasswordlessRpId=$rp_id" \
    -s "webAuthnPolicyPasswordlessExtraOrigins=[\"$page_origin\"]" >/dev/null
  while IFS= read -r stale_user; do
    [[ -n $stale_user ]] || continue
    kcadm delete "users/$stale_user" -r e-skylab-test >/dev/null
  done < <(kcadm get users -r e-skylab-test -c -q "username=$username" -q exact=true | jq -r '.[].id')
  user_password=$(openssl rand -base64 24 | tr -d '\n')
  user_uuid=$(kcadm create users -r e-skylab-test -i \
    -s "username=$username" -s enabled=true -s emailVerified=true \
    -s firstName=Passkey -s lastName=Fixture -s "email=$username@example.invalid")
  kcadm set-password -r e-skylab-test --userid "$user_uuid" \
    --new-password "$user_password" --temporary=false >/dev/null
  jq -n \
    --arg baseUrl 'http://localhost:18080' \
    --arg frontendUrl "$(kcadm get realms/e-skylab-test -c | jq -r '.attributes.frontendUrl // ""')" \
    --arg realm 'e-skylab-test' \
    --arg callbackUrl 'https://my.yildizskylab.com/api/auth/callback' \
    --arg clientId 'account-center' \
    --arg clientSecret "$client_secret" \
    --arg username "$username" \
    --arg password "$user_password" \
    --arg pageOrigin "$page_origin" \
    --arg disallowedOrigin "$disallowed_origin" \
    --arg foreignOrigin "$foreign_origin" \
    --arg rpId "$rp_id" \
    --arg userId "$user_uuid" \
    '{baseUrl:$baseUrl, realm:$realm, callbackUrl:$callbackUrl, clientId:$clientId, clientSecret:$clientSecret, username:$username, password:$password, pageOrigin:$pageOrigin, disallowedOrigin:$disallowedOrigin, rpId:$rpId, userId:$userId}
      + (if $frontendUrl == "" then {} else {frontendUrl:$frontendUrl} end)
      + (if $foreignOrigin == "" then {} else {foreignOrigin:$foreignOrigin} end)' \
    >"$config_file"
  chmod 0600 "$config_file"
  unset user_password
  if ! (
    cd "$SCRIPT_DIR/../theme"
    WEBAUTHN_INTEGRATION_CONFIG="$config_file" \
      npx --no-install playwright test \
        --config=playwright.integration.config.ts \
        tests/integration/webauthn-passkey.spec.ts
  ); then
    webauthn_stop_page
    fail "the $label passkey ceremony Playwright test failed"
  fi
  # The ceremony must have left exactly one passkey on the throwaway user (every other
  # registration was refused); then remove the user.
  json_assert "$(kcadm get "users/$user_uuid/credentials" -r e-skylab-test -c)" \
    '[.[] | select(.type == "webauthn-passwordless")] | length == 1' \
    "the $label passkey ceremony must leave exactly one passwordless credential on the throwaway user"
  kcadm delete "users/$user_uuid" -r e-skylab-test >/dev/null
}

webauthn_ceremony localhost localhost http://localhost:18081 http://localhost:18082 ''

CURRENT_STAGE='sky-account passkey ceremony on the parent domain (my. registers, e. signs in)'
kcadm update realms/e-skylab-test -s 'attributes.frontendUrl=http://e.yildizskylab.test:18080' >/dev/null
# Keycloak now names e.yildizskylab.test as itself whichever host the harness calls it on, so
# its login page, cookies, token issuer and the origin its WebAuthn check expects all follow.
json_assert "$(curl --fail --silent --show-error http://localhost:18080/realms/e-skylab-test/.well-known/openid-configuration)" \
  '.issuer == "http://e.yildizskylab.test:18080/realms/e-skylab-test"' \
  'the realm frontend URL did not move Keycloak to http://e.yildizskylab.test:18080'
webauthn_ceremony parent-domain yildizskylab.test \
  http://my.yildizskylab.test:18081 http://other.yildizskylab.test:18082 http://my.attacker.test:18082
webauthn_stop_page

CURRENT_STAGE='sky-account passkey ceremony realm restore'
kcadm update realms/e-skylab-test \
  -s "webAuthnPolicyPasswordlessRpId=$(jq -r '.webAuthnPolicyPasswordlessRpId // ""' <<<"$webauthn_realm_before")" \
  -s "webAuthnPolicyPasswordlessExtraOrigins=$(jq -c '.webAuthnPolicyPasswordlessExtraOrigins // []' <<<"$webauthn_realm_before")" \
  -s "attributes.frontendUrl=$(jq -r '.frontendUrl' <<<"$webauthn_realm_before")" >/dev/null
json_assert "$(curl --fail --silent --show-error http://localhost:18080/realms/e-skylab-test/.well-known/openid-configuration)" \
  '.issuer == "http://localhost:18080/realms/e-skylab-test"' \
  'restoring the realm frontend URL did not bring Keycloak back to http://localhost:18080'

stage_rabbitmq_credential_events

if [[ $INTEGRATION_NODES == 2 ]]; then
  stage_node_handover "$client_secret"
  printf 'Keycloak 26.8.3 Account Center integration contract, group spi on two nodes, passed.\n'
  exit 0
fi

finish_group
