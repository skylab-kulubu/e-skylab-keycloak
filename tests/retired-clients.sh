#!/usr/bin/env bash
# Real-Keycloak contract for the reconciler's retired-clients step (retire_audience_mappers and
# retire_admin_roles_of_disabled_clients in config/reconcile-account-center.sh): the records unused
# clients leave behind. Stand-alone: starts the stock Keycloak image this repository builds
# on (the Dockerfile's KEYCLOAK_IMAGE) in dev mode with docker run --rm and no volume, copies config/
# into it and runs the step alone with the harness's kcadm session (KEYCLOAK_RECONCILE_KCADM_CONFIG +
# KEYCLOAK_RECONCILE_ONLY=retired-clients), the way an operator runs it. Real tokens; the container is
# removed on exit (docker rm -fv).
#
# The fixture: cms-example (disabled) with the Audience mapper skylab-cms-audience to skylab-cms, which
# is no client, next to a mapper of its own; gateway-skylab and super-skylab (disabled, confidential, a
# service account) whose service accounts hold realm-management roles, super-skylab one more through a
# group and one through a composite realm role.
#
# What it proves:
#   - without an operator kcadm session the step is refused (exit 2) and changes nothing;
#   - an enabled gateway-skylab keeps its roles: WARNING, exit 3 and a last line that names it, dry run
#     or not, while the other records are still cleaned up; a mapper whose audience client exists, or
#     that is no Audience mapper of that client, is kept (WARNING);
#   - the dry run names each write (the mapper, two role removals) and writes nothing (no admin event);
#     it names the roles super-skylab would still get through its group and its composite role, also one
#     it holds directly as well, not those of gateway-skylab's own composite roles, and exits 3;
#   - the real run deletes the mapper alone (cms-example's other mapper stays), removes the direct
#     realm-management roles of both service accounts, names the same roles super-skylab still holds and
#     exits 3; clients, secrets and service accounts stay;
#   - once the group and the composite role no longer reach super-skylab the step exits 0;
#   - gateway-skylab enabled again gets a token but Admin REST answers 403 (before the run: 200);
#   - a second run changes nothing (no admin event); its dry run withholds nothing;
#   - a realm without these clients is unchanged.
# Environment: RETIRED_CLIENTS_TEST_PORT (default 18104), RETIRED_CLIENTS_TEST_MEMORY (default 1536m).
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
PORT=${RETIRED_CLIENTS_TEST_PORT:-18104}
MEMORY=${RETIRED_CLIENTS_TEST_MEMORY:-1536m}
BASE_URL="http://127.0.0.1:$PORT"
REALM=e-skylab
SANDBOX_REALM=e-skylab-sandbox
CONTAINER="retired-clients-test-$$"
ADMIN_PASSWORD=harness-admin-password
KCADM_CONFIG=/tmp/harness-kcadm.config
CURRENT_STAGE=startup

fail() {
  printf 'retired-clients failure during %s: %s\n' "$CURRENT_STAGE" "$1" >&2
  exit 1
}
cleanup() {
  kcadm_rest_cleanup
  docker rm -fv "$CONTAINER" >/dev/null 2>&1 || true
}
trap 'status=$?; trap - EXIT; cleanup; exit "$status"' EXIT
on_error() {
  local status=$?
  printf 'retired-clients command failed during %s (line %s)\n' "$CURRENT_STAGE" "$1" >&2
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

# step REALM [ENV...]: the retired-clients step alone with the harness's kcadm session (the operator
# path). Prints the output; returns the reconciler's status.
step() {
  local realm=$1
  shift
  docker exec -e KEYCLOAK_ADMIN_URL=http://localhost:8080 -e "KEYCLOAK_REALM=$realm" \
    -e "KEYCLOAK_RECONCILE_KCADM_CONFIG=$KCADM_CONFIG" -e KEYCLOAK_RECONCILE_ONLY=retired-clients \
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
client_uuid() { # client_uuid CLIENT [REALM]
  kcadm get clients -r "${2:-$REALM}" -q "clientId=$1" | jq -r --arg id "$1" '.[] | select(.clientId == $id) | .id'
}
newest_admin_event() {
  kcadm get admin-events -r "$REALM" -q max=1 | jq -r '.[0].time // 0'
}
no_admin_event_since() { # no_admin_event_since TIME MESSAGE
  kcadm get admin-events -r "$REALM" -q max=1000 \
    | jq -e --argjson t "$1" '[.[] | select(.time > $t)] | length == 0' >/dev/null || fail "$2"
}
mapper_names() { # mapper_names CLIENT_UUID: the client's protocol mapper names, sorted
  kcadm get "clients/$1/protocol-mappers/models" -r "$REALM" | jq -r '[.[].name] | sort | join(" ")'
}
# direct_roles CLIENT: the realm-management roles mapped straight to the client's service account
direct_roles() {
  local uuid account
  uuid=$(client_uuid "$1")
  account=$(kcadm get "clients/$uuid/service-account-user" -r "$REALM" | jq -r .id)
  kcadm get "users/$account/role-mappings/clients/$RM_UUID" -r "$REALM" | jq -r '[.[].name] | sort | join(" ")'
}
set_enabled() { # set_enabled CLIENT true|false
  kcadm update "clients/$(client_uuid "$1")" -r "$REALM" -s "enabled=$2" >/dev/null
}
# admin_rest_status CLIENT: HTTP status of GET users with the client's own client-credentials token.
admin_rest_status() {
  local uuid secret token
  uuid=$(client_uuid "$1")
  secret=$(kcadm get "clients/$uuid/client-secret" -r "$REALM" | jq -r .value)
  [[ -n $secret && $secret != null ]] || fail "$1 has no secret"
  token=$(curl -fsS --user "$1:$secret" -d grant_type=client_credentials \
    "$BASE_URL/realms/$REALM/protocol/openid-connect/token" | jq -r .access_token)
  [[ -n $token && $token != null ]] || fail "$1 got no token"
  curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" "$BASE_URL/admin/realms/$REALM/users?max=1"
}
map_roles() { # map_roles CLIENT ROLE...: realm-management roles straight to the client's service account
  local client=$1
  shift
  local args=() role
  for role in "$@"; do args+=(--rolename "$role"); done
  kcadm add-roles -r "$REALM" --uusername "service-account-$client" --cclientid realm-management "${args[@]}" >/dev/null
}

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='Keycloak start'
[[ -n $IMAGE ]] || fail 'Dockerfile has no ARG KEYCLOAK_IMAGE'
for tool in jq curl; do command -v "$tool" >/dev/null || fail "$tool is required"; done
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
for realm in "$REALM" "$SANDBOX_REALM"; do
  kcadm create realms -s realm="$realm" -s enabled=true -s adminEventsEnabled=true >/dev/null
done
RM_UUID=$(client_uuid realm-management)
[[ -n $RM_UUID ]] || fail 'the realm has no realm-management client'
cms_uuid=$(kcadm create clients -r "$REALM" -i -s clientId=cms-example -s enabled=false -s publicClient=true \
  -s standardFlowEnabled=true -s 'redirectUris=["http://localhost:3000/*"]')
kcadm create "clients/$cms_uuid/protocol-mappers/models" -r "$REALM" -f - >/dev/null <<'JSON'
{"name": "skylab-cms-audience", "protocol": "openid-connect", "protocolMapper": "oidc-audience-mapper",
 "config": {"included.client.audience": "skylab-cms", "access.token.claim": "true", "id.token.claim": "false"}}
JSON
kcadm create "clients/$cms_uuid/protocol-mappers/models" -r "$REALM" -f - >/dev/null <<'JSON'
{"name": "own-claim", "protocol": "openid-connect", "protocolMapper": "oidc-hardcoded-claim-mapper",
 "config": {"claim.name": "harness", "claim.value": "kept", "access.token.claim": "true", "jsonType.label": "String"}}
JSON
for client in gateway-skylab super-skylab; do
  kcadm create clients -r "$REALM" -s "clientId=$client" -s enabled=true -s publicClient=false \
    -s serviceAccountsEnabled=true -s standardFlowEnabled=false >/dev/null
done
map_roles gateway-skylab manage-users view-users query-groups
map_roles super-skylab manage-users view-clients
# super-skylab also gets view-events and, next to its direct one, view-clients (with query-clients,
# which view-clients holds) through a group, and view-realm through a composite realm role: the step
# touches neither and names them.
group_id=$(kcadm create groups -r "$REALM" -i -s name=eski-servisler)
kcadm add-roles -r "$REALM" --gid "$group_id" --cclientid realm-management \
  --rolename view-events --rolename view-clients >/dev/null
super_account=$(kcadm get "clients/$(client_uuid super-skylab)/service-account-user" -r "$REALM" | jq -r .id)
kcadm update "users/$super_account/groups/$group_id" -r "$REALM" -n -b '{}' >/dev/null
kcadm create roles -r "$REALM" -s name=eski-okuyucu >/dev/null
kcadm add-roles -r "$REALM" --rname eski-okuyucu --cclientid realm-management --rolename view-realm >/dev/null
kcadm add-roles -r "$REALM" --uusername service-account-super-skylab --rolename eski-okuyucu >/dev/null
SUPER_LEFT='query-clients, view-clients, view-events, view-realm'
# Admin REST takes only a token with kc-admin-api (Keycloak 26.8.2): gateway-skylab gets it, so that
# its status below is decided by its roles alone.
admin_scope=$(kcadm get client-scopes -r "$REALM" | jq -r '.[] | select(.name == "kc-admin-api") | .id')
[[ -n $admin_scope ]] || fail 'the realm has no kc-admin-api client scope'
kcadm update "clients/$(client_uuid gateway-skylab)/default-client-scopes/$admin_scope" -r "$REALM" -n -b '{}' >/dev/null
[[ $(admin_rest_status gateway-skylab) == 200 ]] || fail 'gateway-skylab with its roles did not read Admin REST'
for client in gateway-skylab super-skylab; do set_enabled "$client" false; done
gateway_secret_before=$(kcadm get "clients/$(client_uuid gateway-skylab)/client-secret" -r "$REALM" | jq -r .value)

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='operator session required'
before=$(newest_admin_event)
sleep 1
status=0
output=$(docker exec -e KEYCLOAK_ADMIN_URL=http://localhost:8080 -e "KEYCLOAK_REALM=$REALM" \
  -e KEYCLOAK_RECONCILE_ONLY=retired-clients "$CONTAINER" bash /tmp/config/reconcile-account-center.sh 2>&1) || status=$?
[[ $status == 2 ]] || { printf '%s\n' "$output" >&2; fail "the step without an operator session exited $status, not 2"; }
expect_line "$output" 'KEYCLOAK_RECONCILE_ONLY=retired-clients is an operator step' 'the step ran without an operator session'
no_admin_event_since "$before" 'the refused step wrote'

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='kept: an enabled client, a mapper whose audience is a client'
set_enabled gateway-skylab true
kcadm create clients -r "$REALM" -s clientId=skylab-cms -s publicClient=false -s standardFlowEnabled=false >/dev/null
output=$(step_expecting 3 "$REALM" -e KEYCLOAK_RECONCILE_CHECK=true)
expect_line "$output" 'WARNING: client gateway-skylab is enabled: the realm-management roles of its service account are kept' \
  'the dry run did not name an enabled client'
expect_line "$output" 'Retired clients are NOT fully cleaned up: client gateway-skylab is enabled; ' 'the dry run did not end as unfinished'
[[ -n $(direct_roles super-skylab) ]] || fail 'the dry run took roles'
output=$(step_expecting 3 "$REALM")
expect_line "$output" 'WARNING: client gateway-skylab is enabled: the realm-management roles of its service account are kept' \
  'an enabled client was not named'
expect_line "$output" 'Retired clients are NOT fully cleaned up: client gateway-skylab is enabled; ' 'the step did not end as unfinished'
reject_line "$output" 'Retired clients are reconciled.' 'the unfinished step ended as reconciled'
expect_line "$output" 'WARNING: audience mapper cms-example/skylab-cms-audience names skylab-cms, which is a client of realm' \
  'a mapper whose audience is a client was not named'
[[ $(direct_roles gateway-skylab) == 'manage-users query-groups view-users' ]] || fail 'the roles of an enabled client were taken'
[[ $(mapper_names "$cms_uuid") == 'own-claim skylab-cms-audience' ]] || fail 'a mapper whose audience is a client was deleted'
kcadm delete "clients/$(client_uuid skylab-cms)" -r "$REALM" >/dev/null

CURRENT_STAGE='kept: a mapper of that name that is no Audience mapper of skylab-cms (gateway-skylab still enabled)'
mapper_id=$(kcadm get "clients/$cms_uuid/protocol-mappers/models" -r "$REALM" | jq -r '.[] | select(.name == "skylab-cms-audience") | .id')
mapper=$(kcadm get "clients/$cms_uuid/protocol-mappers/models/$mapper_id" -r "$REALM")
kcadm update "clients/$cms_uuid/protocol-mappers/models/$mapper_id" -r "$REALM" -f - >/dev/null \
  <<<"$(jq -c '.config["included.client.audience"] = "skycms"' <<<"$mapper")"
output=$(step_expecting 3 "$REALM")
expect_line "$output" 'WARNING: mapper cms-example/skylab-cms-audience is not the Audience mapper of skylab-cms' \
  'a mapper of another audience was not named'
[[ $(mapper_names "$cms_uuid") == 'own-claim skylab-cms-audience' ]] || fail 'a mapper of another audience was deleted'
[[ $(direct_roles gateway-skylab) == 'manage-users query-groups view-users' ]] || fail 'the roles of an enabled client were taken'
kcadm update "clients/$cms_uuid/protocol-mappers/models/$mapper_id" -r "$REALM" -f - >/dev/null <<<"$mapper"
set_enabled gateway-skylab false
# super-skylab (disabled) lost its two direct roles in these runs: give them back for the dry run below.
[[ -z $(direct_roles super-skylab) ]] || fail 'super-skylab (disabled) kept a direct role'
map_roles super-skylab manage-users view-clients

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='dry run'
before=$(newest_admin_event)
sleep 1
output=$(step_expecting 3 "$REALM" -e KEYCLOAK_RECONCILE_CHECK=true)
expect_line "$output" "would kcadm delete clients/$cms_uuid/protocol-mappers/models/$mapper_id" 'the dry run does not name the mapper'
[[ $(grep -c "would kcadm delete users/<person>/role-mappings/clients/$RM_UUID (body)" <<<"$output") == 2 ]] \
  || { printf '%s\n' "$output" >&2; fail 'the dry run does not name two role removals'; }
expect_line "$output" 'Retired clients are checked; nothing was written (3 write(s) withheld).' 'the dry run did not end as one'
expect_line "$output" "WARNING: the service account of super-skylab would still hold realm-management roles through a group or a composite role: $SUPER_LEFT" \
  'the dry run did not name the roles super-skylab would keep'
expect_line "$output" "Retired clients are NOT fully cleaned up: super-skylab would still hold $SUPER_LEFT through" 'the dry run did not end as unfinished'
reject_line "$output" 'WARNING: the service account of gateway-skylab' 'the dry run said gateway-skylab would keep a role'
no_admin_event_since "$before" 'the dry run wrote'
[[ $(direct_roles gateway-skylab) == 'manage-users query-groups view-users' ]] || fail 'the dry run took roles'

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='real run'
output=$(step_expecting 3 "$REALM")
expect_line "$output" 'audience mapper cms-example/skylab-cms-audience: updated (deleted; skylab-cms is no client of the realm)' \
  'the mapper was not deleted'
expect_line "$output" 'realm-management roles of gateway-skylab (disabled): updated (removed from its service account: ' \
  'gateway-skylab kept its roles'
expect_line "$output" 'realm-management roles of super-skylab (disabled): updated (removed from its service account: ' \
  'super-skylab kept its roles'
expect_line "$output" "WARNING: the service account of super-skylab still holds realm-management roles through a group or a composite role: $SUPER_LEFT" \
  'the roles super-skylab still holds were not named'
expect_line "$output" "Retired clients are NOT fully cleaned up: super-skylab still holds $SUPER_LEFT through" 'the step did not end as unfinished'
reject_line "$output" 'WARNING: the service account of gateway-skylab' 'gateway-skylab was said to keep a role'
reject_line "$output" 'Retired clients are reconciled.' 'the unfinished step ended as reconciled'
[[ $(mapper_names "$cms_uuid") == own-claim ]] || fail "cms-example's own mapper was not kept, or the retired one was"
[[ -z $(direct_roles gateway-skylab) && -z $(direct_roles super-skylab) ]] || fail 'a direct realm-management role is left'
for client in cms-example gateway-skylab super-skylab; do
  kcadm get "clients/$(client_uuid "$client")" -r "$REALM" | jq -e '.enabled == false' >/dev/null \
    || fail "$client is no longer there or no longer disabled"
done
[[ $(kcadm get "clients/$(client_uuid gateway-skylab)/client-secret" -r "$REALM" | jq -r .value) == "$gateway_secret_before" ]] \
  || fail "gateway-skylab's secret changed"

CURRENT_STAGE='enabled again: no admin rights'
set_enabled gateway-skylab true
[[ $(admin_rest_status gateway-skylab) == 403 ]] || fail 'gateway-skylab enabled again still reads Admin REST'
set_enabled gateway-skylab false

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='second run'
before=$(newest_admin_event)
sleep 1
output=$(step_expecting 3 "$REALM")
reject_line "$output" 'updated' 'the second run changed something'
expect_line "$output" 'audience mapper cms-example/skylab-cms-audience: unchanged (absent)' 'the second run did not find the mapper gone'
expect_line "$output" 'realm-management roles of gateway-skylab (disabled): unchanged (none)' 'the second run found a role'
no_admin_event_since "$before" 'the second run wrote'
output=$(step_expecting 3 "$REALM" -e KEYCLOAK_RECONCILE_CHECK=true)
expect_line "$output" "super-skylab still holds $SUPER_LEFT through" 'the dry run after the step did not name what is left'

CURRENT_STAGE='nothing left'
kcadm delete "users/$super_account/groups/$group_id" -r "$REALM" >/dev/null
kcadm remove-roles -r "$REALM" --uusername service-account-super-skylab --rolename eski-okuyucu >/dev/null
output=$(step_expecting 0 "$REALM")
reject_line "$output" 'WARNING' 'the clean run warned'
expect_line "$output" 'Retired clients are reconciled.' 'the step did not end as reconciled'
output=$(step_expecting 0 "$REALM" -e KEYCLOAK_RECONCILE_CHECK=true)
reject_line "$output" 'WARNING' 'the clean dry run warned'
expect_line "$output" 'Retired clients are checked; nothing was written (0 write(s) withheld).' 'the dry run after the step withheld a write'

# ---------------------------------------------------------------------------------------------
CURRENT_STAGE='a realm without these clients'
output=$(step_expecting 0 "$SANDBOX_REALM")
expect_line "$output" 'audience mapper cms-example/skylab-cms-audience: unchanged (absent; no client cms-example)' 'cms-example was not skipped'
expect_line "$output" 'realm-management roles of gateway-skylab: unchanged (absent)' 'gateway-skylab was not skipped'
reject_line "$output" 'WARNING' 'the sandbox run warned'
reject_line "$output" 'updated' 'the sandbox run changed something'

printf 'retired-clients: all checks passed\n'
