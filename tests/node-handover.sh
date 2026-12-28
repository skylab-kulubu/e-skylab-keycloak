# shellcheck shell=bash disable=SC2034
# A start-first deploy with the ispn cache, on the two nodes of INTEGRATION_NODES=2
# (docs/cluster-and-health.md). Sourced by run-integration.sh; uses its COMPOSE, KCADM_CONTAINER,
# V2_REALM, TEST_STATE_DIR and fail.

# cluster_view CONTAINER: the node count of the last cluster view (ISPN000094) CONTAINER logged.
cluster_view() {
  docker logs "$1" 2>&1 | sed -nE 's/.*ISPN000094:.*\|[0-9]+\] \(([0-9]+)\) \[.*/\1/p' | tail -n 1
}

# await_cluster COUNT CONTAINER...: every CONTAINER sees COUNT nodes and the front has COUNT ready ones.
await_cluster() {
  local count=$1 container views=''
  shift
  for _ in $(seq 1 120); do
    views=''
    for container in "$@"; do views+="$(cluster_view "$container") "; done
    if [[ -z $(tr -d "$count " <<<"$views") && $(wc -w <<<"$views" | tr -d ' ') == "$#" ]] \
      && [[ $(curl --silent http://localhost:19000/nodes || true) == "$count" ]]; then
      return 0
    fi
    sleep 2
  done
  for container in "$@"; do docker logs --tail 60 "$container" >&2 || true; done
  fail "the cluster did not become $count node(s): views '$views', ready $(curl --silent http://localhost:19000/nodes || true)"
}

# start_second_node: the second container of the keycloak service joins the running one. It starts
# after the first is ready, so one node alone creates the schema and imports the realm.
start_second_node() {
  CURRENT_STAGE='second node joins the cluster'
  "${COMPOSE[@]}" up -d --no-deps --no-recreate keycloak
  SECOND_NODE=$("${COMPOSE[@]}" ps -q keycloak | grep -vxF "$KCADM_CONTAINER")
  [[ $SECOND_NODE =~ ^[0-9a-f]+$ ]] || fail 'the second Keycloak node has no single container id'
  await_cluster 2 "$KCADM_CONTAINER" "$SECOND_NODE"
  await_health "$KCADM_CONTAINER"
  await_health "$SECOND_NODE"
}

# await_health CONTAINER: Docker runs the health check (docker-compose.cluster.yml) inside the image.
await_health() {
  local state=''
  for _ in $(seq 1 30); do
    state=$(docker inspect --format '{{.State.Health.Status}}' "$1")
    [[ $state != healthy ]] || return 0
    sleep 2
  done
  docker inspect --format '{{json .State.Health}}' "$1" >&2
  fail "the health check says $state for a node that serves"
}

# mint_handoff BEARER: "handoffUrl proof" of a new account-center handoff.
mint_handoff() {
  curl --fail --silent --show-error --header "Authorization: Bearer $1" \
    --header 'Content-Type: application/json' --data-binary '{"target":"account-center","path":"/"}' \
    "http://localhost:18080/realms/$V2_REALM/sky-handoff/v1/handoffs" | jq -r '"\(.handoffUrl) \(.proof)"'
}

# The last stage of the run: it stops the container kcadm lives in. A sign-in begins while the old node
# is alone; the new node joins and becomes healthy; web handoffs are minted (they live 45 seconds, less
# than a node's start) and the old node stops. All of them end on the new node, and no request of
# the loop in between failed.
stage_node_handover() {
  local client_secret=$1 old=$KCADM_CONTAINER new=$SECOND_NODE
  local base="http://localhost:18080/realms/$V2_REALM" oidc verifier challenge par page action cookies headers
  local username=handover-fixture password user_uuid minted=() pair
  local tokens access refresh handoff_url proof status location code failures requests loop_pid
  oidc="$base/protocol/openid-connect"
  cookies="$TEST_STATE_DIR/handover.cookies"
  headers="$TEST_STATE_DIR/handover.headers"

  CURRENT_STAGE='node handover: a sign-in starts on the old node'
  password=$(openssl rand -hex 16)
  user_uuid=$(kcadm create users -r "$V2_REALM" -i -s "username=$username" -s enabled=true \
    -s emailVerified=true -s firstName=Handover -s lastName=Fixture -s "email=$username@example.invalid")
  kcadm set-password -r "$V2_REALM" --userid "$user_uuid" --new-password "$password" --temporary=false >/dev/null
  docker stop -t 30 "$new" >/dev/null
  await_cluster 1 "$old"
  verifier=handover-verifier-0123456789abcdefghijklmnopqrstuvwxyz
  challenge=$(printf '%s' "$verifier" | openssl dgst -binary -sha256 | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  par=$(curl --fail --silent --show-error --user "account-center:$client_secret" \
    --data-urlencode client_id=account-center --data-urlencode response_type=code --data-urlencode scope=openid \
    --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
    --data-urlencode "code_challenge=$challenge" --data-urlencode code_challenge_method=S256 \
    "$oidc/ext/par/request")
  page=$(curl --fail --silent --show-error --location --cookie-jar "$cookies" --cookie "$cookies" \
    "$oidc/auth?client_id=account-center&request_uri=$(jq -r '.request_uri | @uri' <<<"$par")")
  action=$(grep -Eo '"loginAction"[[:space:]]*:[[:space:]]*"[^"]*"' <<<"$page" | head -n 1 \
    | sed -E 's/^"loginAction"[[:space:]]*:[[:space:]]*//' | jq -r .)
  [[ -n $action ]] || fail 'the login page exposed no login action'
  tokens=$(curl --fail --silent --show-error --data-urlencode grant_type=password --data-urlencode client_id=skyapp \
    --data-urlencode "username=$username" --data-urlencode "password=$password" \
    --data-urlencode scope=openid "$oidc/token")
  access=$(jq -r .access_token <<<"$tokens")
  refresh=$(jq -r .refresh_token <<<"$tokens")

  CURRENT_STAGE='node handover: the new node joins, the old one stops'
  : >"$TEST_STATE_DIR/handover.codes"
  (
    trap - ERR
    while :; do
      curl --silent --max-time 10 --output /dev/null --write-out '%{http_code}\n' \
        "$base/.well-known/openid-configuration" >>"$TEST_STATE_DIR/handover.codes" || true
      curl --silent --max-time 10 --output /dev/null --write-out '%{http_code}\n' \
        --header "Authorization: Bearer $access" "$oidc/userinfo" >>"$TEST_STATE_DIR/handover.codes" || true
      sleep 0.2
    done
  ) &
  loop_pid=$!
  docker start "$new" >/dev/null
  await_cluster 2 "$old" "$new"
  await_health "$new"
  # One after another, so both nodes mint.
  for _ in 1 2 3 4 5 6; do minted+=("$(mint_handoff "$access")"); done
  docker stop -t 30 "$old" >/dev/null
  await_cluster 1 "$new"
  for pair in "${minted[@]}"; do
    read -r handoff_url proof <<<"$pair"
    status=$(curl --silent --show-error --output /dev/null --dump-header "$headers" --write-out '%{http_code}' \
      --header "X-Sky-Handoff-Proof: $proof" "$handoff_url")
    location=$(awk 'tolower($1) == "location:" { sub(/\r$/, ""); print $2 }' "$headers")
    [[ $status == 303 && $location == https://my.yildizskylab.com/api/auth/login\?returnTo=* ]] \
      || fail "a handoff minted before the old node stopped did not open (HTTP $status, ${location##*/})"
  done
  sleep 3
  kill "$loop_pid" 2>/dev/null || true
  wait "$loop_pid" 2>/dev/null || true
  requests=$(grep -c . "$TEST_STATE_DIR/handover.codes")
  failures=$(grep -vcx 200 "$TEST_STATE_DIR/handover.codes" || true)
  printf 'node handover: %s requests, %s not answered 200\n' "$requests" "$failures"
  if [[ $requests -lt 40 || $failures != 0 ]]; then
    sort "$TEST_STATE_DIR/handover.codes" | uniq -c >&2
    "${COMPOSE[@]}" logs --no-color --no-log-prefix --tail 20 front >&2
    fail 'requests failed while the old node handed over to the new one'
  fi

  CURRENT_STAGE='node handover: the sign-in ends on the new node'
  status=$(curl --silent --show-error --output /dev/null --dump-header "$headers" --write-out '%{http_code}' \
    --cookie-jar "$cookies" --cookie "$cookies" --data-urlencode "username=$username" \
    --data-urlencode "password=$password" --data-urlencode credentialId= "$action")
  location=$(awk 'tolower($1) == "location:" { sub(/\r$/, ""); print $2 }' "$headers")
  code=$(sed -n 's/.*[?&]code=\([^&]*\).*/\1/p' <<<"$location")
  [[ $status == 302 && -n $code ]] || fail "the sign-in begun on the old node did not end on the new one (HTTP $status)"
  curl --fail --silent --show-error --output /dev/null --user "account-center:$client_secret" \
    --data-urlencode grant_type=authorization_code --data-urlencode client_id=account-center \
    --data-urlencode "code=$code" --data-urlencode redirect_uri=https://my.yildizskylab.com/api/auth/callback \
    --data-urlencode "code_verifier=$verifier" "$oidc/token" || fail 'the code of that sign-in was not exchanged'
  curl --fail --silent --show-error --output /dev/null --data-urlencode grant_type=refresh_token \
    --data-urlencode client_id=skyapp --data-urlencode "refresh_token=$refresh" "$oidc/token" \
    || fail 'a session of the old node was not refreshed on the new one'
}
