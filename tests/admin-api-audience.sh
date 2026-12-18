# shellcheck shell=bash
# Sourced by run-integration.sh; uses its kcadm, fail, V2_REALM, COMPOSE, ADMIN_CONFIG, TEST_STATE_DIR
# and v2_admin_rest_status, v2_scope_uuid, lca_client_uuid from login-client-audiences.sh, and
# csr_newest_event, csr_events_since and csr_expect_lines from core-service-roles.sh.
#
# Keycloak 26.8.2's Admin REST API takes only a token with the client scope kc-admin-api (its Admin API
# audience and scope name); the upgrade gives the scope to admin-cli and security-admin-console only.
# The realms here are made on 26.8.3, so config/bootstrap-reconciler.sh and the first reconciliation
# already gave it to the callers. This stage puts the realm back in the shape a 26.7.4 realm has right
# after the upgrade and walks the release's path (docs/keycloak-26.8-upgrade.md):
#   - the reconciler identity, account-center-config, without the scope: the full reconciliation stops
#     at its first read and names the operator step KEYCLOAK_RECONCILE_ONLY=admin-api; core's own
#     client credentials token gets 401 from Admin REST;
#   - the step's dry run (operator session) names each withheld write and writes nothing: the scope as
#     a default scope of account-center-config, core, skynotify-backend (where it is optional: removed
#     from the optional scopes first), secret-rotator and sapma-okuyucu (the drift alarm's reader);
#   - the real run adds them; core's new token opens Admin REST again; a second run writes nothing,
#     and its dry run withholds nothing.
# Roles-noop group, before the no-op reconciliation (which then proves the full run leaves them).

AA_SCOPE=kc-admin-api
AA_CLIENTS=(account-center-config core skynotify-backend secret-rotator sapma-okuyucu)
# Clients the hub's wizards make, not the realm export: this stage makes them and removes them.
AA_FIXTURES=(secret-rotator sapma-okuyucu)

aa_operator() {
  "${COMPOSE[@]}" exec -T \
    -e "KEYCLOAK_REALM=$V2_REALM" \
    -e "KEYCLOAK_RECONCILE_KCADM_CONFIG=$ADMIN_CONFIG" \
    -e KEYCLOAK_RECONCILE_ONLY=admin-api \
    "$@" \
    keycloak /opt/keycloak/config/reconcile-account-center.sh 2>&1
}

# aa_has CLIENT_UUID default|optional: status 0 when the client has kc-admin-api of that kind.
aa_has() {
  kcadm get "clients/$1/$2-client-scopes" -r "$V2_REALM" -c \
    | jq -e --arg name "$AA_SCOPE" 'any(.[]; .name == $name)' >/dev/null
}

aa_core_admin_status() {
  local core_uuid=$1 core_secret core_token
  core_secret=$(kcadm get "clients/$core_uuid/client-secret" -r "$V2_REALM" -c | jq -r .value)
  [[ -n $core_secret && $core_secret != null ]] || fail 'the core fixture client has no secret'
  core_token=$(curl --fail --silent --show-error \
    --user "core:$core_secret" \
    -d grant_type=client_credentials \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/token" | jq -r .access_token)
  [[ -n $core_token && $core_token != null ]] || fail 'core client credentials grant failed'
  v2_admin_rest_status "$core_token" "clients?clientId=core"
}

stage_admin_api_audience_after_upgrade() {
  CURRENT_STAGE='Admin API audience: the admin-api operator step after a 26.7.4 -> 26.8.3 upgrade'
  local scope_id client uuid output before log="$TEST_STATE_DIR/admin-api-identity-refused.log"
  local -a would=()
  local -A uuids=()
  scope_id=$(v2_scope_uuid "$AA_SCOPE")
  [[ -n $scope_id && $scope_id != *$'\n'* ]] || fail "the realm has no single $AA_SCOPE client scope"

  # The fixtures secret-rotator and sapma-okuyucu, as the hub's rotator and alarm wizards make them
  # (a confidential client with a service account); removed at the end of the stage.
  for client in "${AA_FIXTURES[@]}"; do
    [[ -z $(lca_client_uuid "$client") ]] || fail "the realm already has a $client client"
    kcadm create clients -r "$V2_REALM" -s clientId="$client" -s enabled=true \
      -s publicClient=false -s serviceAccountsEnabled=true -s standardFlowEnabled=false >/dev/null
  done

  # The shape after the upgrade: none of them has the scope; skynotify-backend has it as optional,
  # the other path of the step.
  for client in "${AA_CLIENTS[@]}"; do
    uuid=$(lca_client_uuid "$client")
    [[ -n $uuid ]] || fail "the fixture has no $client client"
    uuids[$client]=$uuid
    if aa_has "$uuid" default; then
      kcadm delete "clients/$uuid/default-client-scopes/$scope_id" -r "$V2_REALM" >/dev/null
    fi
    if aa_has "$uuid" optional; then
      kcadm delete "clients/$uuid/optional-client-scopes/$scope_id" -r "$V2_REALM" >/dev/null
    fi
  done
  kcadm update "clients/${uuids[skynotify-backend]}/optional-client-scopes/$scope_id" -r "$V2_REALM" -n -b '{}' >/dev/null
  aa_has "${uuids[skynotify-backend]}" optional || fail "skynotify-backend did not get $AA_SCOPE as an optional scope"

  [[ $(aa_core_admin_status "${uuids[core]}") == 401 ]] \
    || fail "core's token without $AA_SCOPE was not refused by Admin REST (want 401)"
  if "${COMPOSE[@]}" run --rm --no-deps keycloak-config >"$log" 2>&1; then
    cat "$log" >&2
    fail "the reconciler identity without $AA_SCOPE reconciled the realm"
  fi
  grep -Fq "The reconciler identity account-center-config could not read realm $V2_REALM" "$log" \
    && grep -Fq 'KEYCLOAK_RECONCILE_ONLY=admin-api' "$log" \
    || { cat "$log" >&2; fail 'the refused reconciler identity did not name the admin-api operator step'; }

  CURRENT_STAGE='Admin API audience: the dry run of the admin-api step names every write and writes nothing'
  before=$(csr_newest_event)
  output=$(aa_operator -e KEYCLOAK_RECONCILE_CHECK=true) || { printf '%s\n' "$output" >&2; fail 'the dry run of the admin-api step failed'; }
  would=("[reconcile] would kcadm delete clients/${uuids[skynotify-backend]}/optional-client-scopes/$scope_id")
  for client in "${AA_CLIENTS[@]}"; do
    would+=("[reconcile] would kcadm update clients/${uuids[$client]}/default-client-scopes/$scope_id"
      "[reconcile] Admin API audience of $client: updated (default client scope $AA_SCOPE)")
  done
  csr_expect_lines "$output" 'the dry run of the admin-api step' \
    '[reconcile] CHECK: a dry run' "${would[@]}" \
    'Admin API audience is checked; nothing was written (6 write(s) withheld).'
  [[ $(grep -Ec '^\[reconcile\] would kcadm ' <<<"$output") == 6 ]] \
    || { printf '%s\n' "$output" >&2; fail 'the dry run of the admin-api step withheld other writes than the six'; }
  [[ $(csr_events_since "$before") == 0 ]] || fail 'the dry run of the admin-api step wrote something'
  for client in "${AA_CLIENTS[@]}"; do
    ! aa_has "${uuids[$client]}" default || fail "the dry run of the admin-api step gave $client the scope"
  done

  CURRENT_STAGE='Admin API audience: the admin-api step gives the scope; core opens Admin REST again'
  output=$(aa_operator) || { printf '%s\n' "$output" >&2; fail 'the admin-api step failed'; }
  for client in "${AA_CLIENTS[@]}"; do
    csr_expect_lines "$output" 'the admin-api step' \
      "[reconcile] Admin API audience of $client: updated (default client scope $AA_SCOPE)"
    aa_has "${uuids[$client]}" default || fail "the admin-api step did not give $client the scope"
    ! aa_has "${uuids[$client]}" optional || fail "$client kept $AA_SCOPE as an optional scope"
  done
  csr_expect_lines "$output" 'the admin-api step' 'Admin API audience is reconciled.'
  ! grep -Fq WARNING <<<"$output" || { printf '%s\n' "$output" >&2; fail 'the admin-api step warned'; }
  [[ $(aa_core_admin_status "${uuids[core]}") == 200 ]] \
    || fail "core's token did not open Admin REST after the admin-api step"

  CURRENT_STAGE='Admin API audience: a second admin-api step writes nothing'
  before=$(csr_newest_event)
  output=$(aa_operator) || { printf '%s\n' "$output" >&2; fail 'the second admin-api step failed'; }
  for client in "${AA_CLIENTS[@]}"; do
    csr_expect_lines "$output" 'the second admin-api step' \
      "[reconcile] Admin API audience of $client: unchanged (default client scope $AA_SCOPE)"
  done
  ! grep -E '^\[reconcile\] ' <<<"$output" | grep -Eq 'updated|created|WARNING|would' \
    || { printf '%s\n' "$output" >&2; fail 'the second admin-api step changed or reported something'; }
  [[ $(csr_events_since "$before") == 0 ]] || fail 'the second admin-api step wrote something'
  output=$(aa_operator -e KEYCLOAK_RECONCILE_CHECK=true) || { printf '%s\n' "$output" >&2; fail 'the dry run after the admin-api step failed'; }
  csr_expect_lines "$output" 'the dry run after the admin-api step' \
    'Admin API audience is checked; nothing was written (0 write(s) withheld).'

  for client in "${AA_FIXTURES[@]}"; do
    kcadm delete "clients/${uuids[$client]}" -r "$V2_REALM" >/dev/null
    [[ -z $(lca_client_uuid "$client") ]] || fail "the fixture $client was not removed"
  done
}
