#!/usr/bin/env bash
# Real PostgreSQL 17 + Keycloak 26.8.3 first-broker link and callback-transaction contract.
# Test-only Microsoft transport and transaction barriers live in a separate fixture jar.
# No fixture enters the production SPI or image. Default-off, native/A6 and code proof paths
# share this harness; all containers are disposable and images are pulled only by the operator.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=kcadm-jvm.sh
source "$SCRIPT_DIR/kcadm-jvm.sh"
# shellcheck source=kcadm-rest.sh
source "$SCRIPT_DIR/kcadm-rest.sh"
REPOSITORY_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
IMAGE=$(sed -n 's/^ARG KEYCLOAK_IMAGE=//p' "$REPOSITORY_ROOT/Dockerfile")
MAILPIT_IMAGE=$(sed -n 's/^ *image: \(ghcr\.io\/axllent\/mailpit:[^ ]*\)$/\1/p' "$SCRIPT_DIR/docker-compose.integration.yml")
PG_IMAGE=${B12_PG_IMAGE:-postgres:17-alpine@sha256:b0f9560a2de083e2cc7382e75f808c7381a32852a7ec49117deedb300e552b24}
PG_TMPFS=${B12_PG_TMPFS:-/var/lib/postgresql/data}
PORT=${B12_TEST_PORT:-18131}
MAIL_PORT=${B12_MAIL_PORT:-18132}
BASE_URL="http://127.0.0.1:$PORT"
MAIL_URL="http://127.0.0.1:$MAIL_PORT"
CONTAINER=${B12_TEST_CONTAINER:-broker-link-test-$$}
MAIL_CONTAINER="$CONTAINER-mail"
PG_CONTAINER="$CONTAINER-pg"
NETWORK="$CONTAINER-net"
mkdir -p "$REPOSITORY_ROOT/.scratch-tests"
STATE_DIR=$(mktemp -d "$REPOSITORY_ROOT/.scratch-tests/broker-link.XXXXXXXX")
ADMIN_PASSWORD=harness-admin-password
MOCK_PASSWORD=harness-mock-password
LOCAL_PASSWORD=harness-local-password
BROKER_SECRET=harness-broker-secret
ADMIN_CONFIG=/tmp/harness-admin-kcadm.config
REALM=e-skylab
MOCK=ytu-mock
APP=b12-app
APP_REDIRECT=http://127.0.0.1:9/ytu-first-login-callback
BROWSER_REDIRECT="http://localhost:$PORT/b12-browser-callback"
CURRENT_STAGE=startup
B12_HARNESS_COMPLETE=0
STATUS=''
LOCATION=''
BODY=''
LANDED=''
fail() {
  printf 'existing-account failure during %s: %s\n' "$CURRENT_STAGE" "$1" >&2
  # Keep diagnostics to exception classes/counts: no browser tokens, addresses or IPs.
  docker logs "$CONTAINER" 2>&1 | grep -Eo '[A-Za-z][A-Za-z0-9.$]*(Exception|Error)(:|$)' \
    | sort | uniq -c | tail -n 15 >&2 || true
  exit 1
}
cleanup() {
  kcadm_rest_cleanup
  docker rm -fv "$CONTAINER" "$MAIL_CONTAINER" "$PG_CONTAINER" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
  if [[ ${B12_KEEP_STATE:-0} != 1 ]]; then rm -rf "$STATE_DIR"; fi
}
trap 'status=$?; trap - EXIT; if [[ $B12_HARNESS_COMPLETE != 1 && $status == 0 ]]; then status=1; fi; cleanup; exit "$status"' EXIT
on_error() { printf 'existing-account command failed during %s at line %s\n' "$CURRENT_STAGE" "$1" >&2; }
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
  kcadm_call "$CONTAINER" "$command" --config "$ADMIN_CONFIG" "$@" \
    2> >(grep -v -e '^Created new ' -e '^$' >&2 || true)
}

# A dev-mode administrator session can expire within a run; start each stage fresh.
sessions_login() {
  docker exec "$CONTAINER" /opt/keycloak/bin/kcadm.sh config credentials --config "$ADMIN_CONFIG" \
    --server http://localhost:8080 --realm master --user admin --password "$ADMIN_PASSWORD" >/dev/null 2>&1 \
    || fail 'kcadm login failed'
}

stage() {
  CURRENT_STAGE=$1
  if [[ ${B10_AFTER_SIGN_UP_ONLY:-0} == 1 ]]; then printf '  [B10 stage] %s\n' "$CURRENT_STAGE"; fi
  sessions_login
}

# reconcile CONFIG WANTED_STATUS [ENV=VALUE ...]: the reconciler's first broker login step inside
# the container, with a kcadm session as an operator runs it; prints its output.
reconcile() {
  local config=$1 wanted=$2 output status=0
  shift 2
  local environment=(-e KEYCLOAK_ADMIN_URL=http://localhost:8080 -e "KEYCLOAK_REALM=$REALM"
    -e KEYCLOAK_RECONCILE_ONLY=first-broker-login -e "KEYCLOAK_RECONCILE_KCADM_CONFIG=$config")
  local assignment
  for assignment in "$@"; do
    environment+=(-e "$assignment")
  done
  trap - ERR
  output=$(docker exec "${environment[@]}" "$CONTAINER" bash /opt/keycloak/sky-config/reconcile-account-center.sh 2>&1) \
    || status=$?
  trap 'on_error "$LINENO"' ERR
  [[ $status == "$wanted" ]] || { printf '%s\n' "$output" >&2; fail "the reconciler did not exit $wanted (exit $status)"; }
  printf '%s\n' "$output"
}

# request JAR URL [curl arguments...]: one request; sets STATUS, LOCATION and BODY.
request() {
  local jar=$1 url=$2
  shift 2
  STATUS=$(curl --silent --show-error --output "$STATE_DIR/body" --dump-header "$STATE_DIR/headers" \
    --write-out '%{http_code}' --cookie "$jar" --cookie-jar "$jar" "$@" "$url")
  LOCATION=$(awk 'tolower($1) == "location:" { print $2 }' "$STATE_DIR/headers" | tr -d '\r' | tail -n 1)
  BODY=$(cat "$STATE_DIR/body")
}

# follow JAR URL [curl arguments...]: the request, then every redirect by hand until a page
# (LANDED=page) or the application's redirect URI (LANDED=app; the code is never redeemed).
follow() {
  local jar=$1 url=$2 hops=0
  shift 2
  request "$jar" "$url" "$@"
  while [[ $STATUS == 30[1237] ]]; do
    if [[ $LOCATION == "$APP_REDIRECT"* ]]; then
      [[ $LOCATION == *'code='* ]] || fail 'the application was sent back without a code'
      LANDED=app
      return 0
    fi
    [[ $LOCATION == http* ]] || LOCATION="$BASE_URL$LOCATION"
    request "$jar" "$LOCATION"
    hops=$((hops + 1))
    ((hops < 25)) || fail 'too many redirects'
  done
  [[ $STATUS == 200 ]] || fail "unexpected HTTP $STATUS"
  LANDED=page
}

# The action of the page's form whose id is $1 (Keycloak's own templates); "" for the first form.
form_action() {
  local action pattern="<form[^>]*id=\"$1\"[^>]*>"
  [[ -n $1 ]] || pattern='<form[^>]*>'
  action=$(tr '\n' ' ' <<<"$BODY" | grep -Eo "$pattern" | grep -Eo 'action="[^"]*"' | head -n 1 \
    | sed -e 's/^action="//' -e 's/"$//' -e 's/&amp;/\&/g')
  [[ -n $action ]] || fail "the page has no form #$1"
  printf '%s\n' "$action"
}

auth_url() { # auth_url [extra query]
  printf '%s/realms/%s/protocol/openid-connect/auth?client_id=%s&response_type=code&scope=openid&redirect_uri=%s&state=s%s%s\n' \
    "$BASE_URL" "$REALM" "$APP" "$(jq -rn --arg u "$APP_REDIRECT" '$u | @uri')" "$RANDOM" "${1:-}"
}

# ytu_login LABEL MOCK_USERNAME: starts a fresh browser at the application's sign-in with the YTÜ
# button (kc_idp_hint=OBS), signs in at the mock tenant and follows Keycloak; JAR is the cookie file.
ytu_login() {
  JAR="$STATE_DIR/$1.cookies"
  rm -f "$JAR"
  follow "$JAR" "$(auth_url '&kc_idp_hint=OBS')"
  [[ $LANDED == page ]] || fail "$1: the YTÜ button did not reach the tenant's sign-in page ($(page_summary))"
  follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "username=$2" --data-urlencode "password=$MOCK_PASSWORD" \
    --data-urlencode credentialId=
}

# What the browser is looking at, for a failure message: no address or token, only the page's shape.
page_summary() {
  local title forms errors stage
  title=$(tr '\n' ' ' <<<"$BODY" | grep -Eo '<title>[^<]*</title>' | head -n 1 | sed -e 's/<[^>]*>//g' || true)
  forms=$(grep -Eo '<form[^>]*id="[^"]*"' <<<"$BODY" | grep -Eo 'id="[^"]*"' | paste -sd, - || true)
  errors=$(grep -Eo 'id="input-error[^"]*"' <<<"$BODY" | paste -sd, - || true)
  stage=$(grep -Eo 'data-sky-existing-account-(stage|error)="[a-z_-]*"' <<<"$BODY" | cut -d'"' -f2 | paste -sd/ - || true)
  printf 'landed=%s HTTP %s title=%s forms=%s errors=%s link=%s' "$LANDED" "$STATUS" "${title:-?}" "${forms:-none}" "${errors:-none}" "${stage:-none}"
}

user_by_username() {
  kcadm get users -r "$REALM" -q "username=$1" -q exact=true -q briefRepresentation=false | jq -c '.[0] // empty'
}

# mock_person UPN DEPARTMENT: a person of the tenant. As with Keycloak's Microsoft provider, the
# brokered username is the address (Graph mail, or the UPN without one; here both are the same
# address, which Keycloak lowercases) and the School e-mail comes from the UPN as written (the
# production importer maps Graph userPrincipalName). The tenant's own profile wants an e-mail; the
# broker client never receives it (no email scope). Sets MOCK_USERNAME and MOCK_ID (the tenant's
# object id: the brokered identity's id). A third argument is a Graph mail that differs from the UPN:
# the brokered username is then not the School e-mail.
mock_person() {
  MOCK_USERNAME=$(tr '[:upper:]' '[:lower:]' <<<"${3:-$1}")
  MOCK_ID=$(kcadm create users -r "$MOCK" -i -s "username=$MOCK_USERNAME" -s enabled=true -s firstName=Yeni \
    -s lastName=Öğrenci -s "email=$MOCK_USERNAME" -s emailVerified=true \
    -s "attributes.upn=[\"$1\"]" -s "attributes.department=[\"$2\"]")
  kcadm set-password -r "$MOCK" --userid "$MOCK_ID" --new-password "$MOCK_PASSWORD" --temporary=false >/dev/null
}

# local_person USERNAME EMAIL [attribute=value ...] -> id; a SKY LAB account with a password.
local_person() {
  local username=$1 email=$2 attribute id
  shift 2
  local arguments=(-s "username=$username" -s enabled=true -s firstName=Yerel -s lastName=Kişi
    -s "email=$email" -s emailVerified=true)
  for attribute in "$@"; do
    arguments+=(-s "attributes.${attribute%%=*}=[\"${attribute#*=}\"]")
  done
  id=$(kcadm create users -r "$REALM" -i "${arguments[@]}")
  kcadm set-password -r "$REALM" --userid "$id" --new-password "$LOCAL_PASSWORD" --temporary=false >/dev/null
  printf '%s\n' "$id"
}


CURRENT_STAGE='fixture compile'
SPI_JAR=${B12_SPI_JAR:?Build spi/ first and set B12_SPI_JAR to its absolute jar path}
mkdir -p "$STATE_DIR/fixture"
docker run --pull=never --cpus 2 --rm --memory 512m --user "$(id -u):$(id -g)" --entrypoint bash \
  -e B10_NATIVE_FIXTURE="${B10_AFTER_SIGN_UP_ONLY:-0}" \
  -v "$SPI_JAR:/fixture/spi.jar:ro" \
  -v "$SCRIPT_DIR/fixtures/BrokerMicrosoftFixture.java:/fixture/BrokerMicrosoftFixture.java:ro" \
  -v "$SCRIPT_DIR/fixtures/BrokerLinkRuntimeProbe.java:/fixture/BrokerLinkRuntimeProbe.java:ro" \
  -v "$SCRIPT_DIR/fixtures/AfterSignUpMicrosoftFixture.java:/fixture/AfterSignUpMicrosoftFixture.java:ro" \
  -v "$SCRIPT_DIR/fixtures/AfterSignUpRuntimeProbe.java:/fixture/AfterSignUpRuntimeProbe.java:ro" \
  -v "$STATE_DIR/fixture:/out" "$IMAGE" -ec '
    jars=(/opt/keycloak/lib/lib/main/*.jar); IFS=:
    sources=(/fixture/BrokerMicrosoftFixture.java /fixture/BrokerLinkRuntimeProbe.java)
    if [[ $B10_NATIVE_FIXTURE == 1 ]]; then sources+=(/fixture/AfterSignUpMicrosoftFixture.java /fixture/AfterSignUpRuntimeProbe.java); fi
    java -m jdk.compiler/com.sun.tools.javac.Main -proc:none -cp "/fixture/spi.jar:${jars[*]}" -d /out "${sources[@]}"
    mkdir -p /out/META-INF/services
    printf "%s\n" com.skylab.broker.BrokerMicrosoftFixture > /out/META-INF/services/org.keycloak.broker.social.SocialIdentityProviderFactory
    printf "%s\n" com.skylab.account.BrokerLinkRuntimeProbe > /out/META-INF/services/org.keycloak.services.resource.RealmResourceProviderFactory
    if [[ $B10_NATIVE_FIXTURE == 1 ]]; then
      printf "%s\n" com.skylab.broker.AfterSignUpMicrosoftFixture >> /out/META-INF/services/org.keycloak.broker.social.SocialIdentityProviderFactory
      printf "%s\n" com.skylab.passkey.AfterSignUpRuntimeProbe >> /out/META-INF/services/org.keycloak.services.resource.RealmResourceProviderFactory
    fi
    java -m jdk.jartool/sun.tools.jar.Main --create --file /out/fixture.jar -C /out com -C /out META-INF
  '
CURRENT_STAGE='PostgreSQL and Keycloak startup'
theme_mount=()
if [[ ${B10_AFTER_SIGN_UP_ONLY:-0} == 1 ]]; then
  [[ -f ${B10_THEME_JAR:-} ]] || fail 'B10_THEME_JAR must name the built login theme'
  theme_mount=(-v "$B10_THEME_JAR:/opt/keycloak/providers/e-skylab-theme.jar:ro")
fi
docker network create "$NETWORK" >/dev/null
docker run --pull=never --cpus 2 --rm -d --name "$PG_CONTAINER" --network "$NETWORK" --memory 384m \
  --tmpfs "$PG_TMPFS:rw,size=512m,mode=1777" \
  -e POSTGRES_USER=keycloak -e POSTGRES_PASSWORD=harness-db-password -e POSTGRES_DB=keycloak "$PG_IMAGE" >/dev/null
docker run --pull=never --cpus 2 --rm -d --name "$MAIL_CONTAINER" --network "$NETWORK" --memory 128m \
  -p "127.0.0.1:$MAIL_PORT:8025" "$MAILPIT_IMAGE" >/dev/null
docker run --pull=never --cpus 2 --rm -d --name "$CONTAINER" --network "$NETWORK" --memory 2g \
  -e KC_OPTS="$KCADM_JVM_STANDALONE_OPTS" \
  --tmpfs /opt/keycloak/data:rw,size=256m,mode=1777 -p "127.0.0.1:$PORT:8080" \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e "KC_BOOTSTRAP_ADMIN_PASSWORD=$ADMIN_PASSWORD" \
  -e SKY_HARNESS=1 -e SKYNOTIFY_ENABLED=false \
  -v "$SPI_JAR:/opt/keycloak/providers/e-skylab-spi.jar:ro" \
  -v "$STATE_DIR/fixture/fixture.jar:/opt/keycloak/providers/broker-fixture.jar:ro" \
  -v "$REPOSITORY_ROOT/config:/opt/keycloak/sky-config:ro" \
  ${theme_mount[@]+"${theme_mount[@]}"} \
  "$IMAGE" start-dev --db=postgres --db-url-host="$PG_CONTAINER" --db-username=keycloak --db-password=harness-db-password >/dev/null
for _ in $(seq 1 90); do
  curl -fsS "$BASE_URL/realms/master" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "$BASE_URL/realms/master" >/dev/null || fail 'Keycloak did not start'
sessions_login
kcadm_jvm_dump "$CONTAINER" "$ADMIN_CONFIG"
kcadm_resident_start "$CONTAINER"
stage 'local realms'
kcadm create realms -s "realm=$REALM" -s enabled=true -s loginWithEmailAllowed=true -s duplicateEmailsAllowed=false \
  -s registrationAllowed=false -s verifyEmail=true -s eventsEnabled=true -s defaultLocale=tr >/dev/null
docker exec "$CONTAINER" bash -c 'jars=(/opt/keycloak/lib/lib/main/com.fasterxml.jackson.core.jackson-*.jar); IFS=:; mkdir -p /tmp/rj
  java -m jdk.compiler/com.sun.tools.javac.Main -d /tmp/rj -cp "${jars[*]}" /opt/keycloak/sky-config/ReconcileJson.java' >/dev/null
desired=$(kcadm get users/profile -r "$REALM" | docker exec -i "$CONTAINER" bash -c '
  jars=(/opt/keycloak/lib/lib/main/com.fasterxml.jackson.core.jackson-*.jar); IFS=:
  java -cp "/tmp/rj:${jars[*]}" ReconcileJson user-profile /opt/keycloak/sky-config/account-center-user-profile.json; [ $? = 3 ]')
kcadm update users/profile -r "$REALM" -n -f - <<<"$desired" >/dev/null
kcadm update "realms/$REALM" -s "smtpServer.host=$MAIL_CONTAINER" -s smtpServer.port=1025 -s smtpServer.from=keycloak@example.invalid >/dev/null
kcadm create clients -r "$REALM" -s "clientId=$APP" -s enabled=true -s publicClient=true -s standardFlowEnabled=true \
  -s "redirectUris=[\"$APP_REDIRECT\",\"$BROWSER_REDIRECT\"]" >/dev/null
kcadm create realms -s "realm=$MOCK" -s enabled=true -s registrationAllowed=false \
  -s "attributes.frontendUrl=$BASE_URL" >/dev/null
kcadm get users/profile -r "$MOCK" | jq '.unmanagedAttributePolicy="ENABLED"' | kcadm update users/profile -r "$MOCK" -n -f - >/dev/null
kcadm create clients -r "$MOCK" -s clientId=ytu-broker -s enabled=true -s publicClient=false -s "secret=$BROKER_SECRET" \
  -s standardFlowEnabled=true -s 'redirectUris=["http://localhost:8080/realms/e-skylab/broker/OBS/endpoint","http://localhost:'"$PORT"'/realms/e-skylab/broker/OBS/endpoint","http://127.0.0.1:'"$PORT"'/realms/e-skylab/broker/OBS/endpoint"]' >/dev/null
mock_client=$(kcadm get clients -r "$MOCK" -q clientId=ytu-broker | jq -r '.[0].id')
for claim in upn department; do
  kcadm create "clients/$mock_client/protocol-mappers/models" -r "$MOCK" -b "{\"name\":\"$claim\",\"protocol\":\"openid-connect\",\"protocolMapper\":\"oidc-usermodel-attribute-mapper\",\"config\":{\"user.attribute\":\"$claim\",\"claim.name\":\"$claim\",\"jsonType.label\":\"String\",\"userinfo.token.claim\":\"true\",\"id.token.claim\":\"true\",\"access.token.claim\":\"true\"}}" >/dev/null
done
# Front-channel URLs reach the published port; token/profile calls stay inside the same container.
provider_id=sky-test-microsoft
if [[ ${B10_AFTER_SIGN_UP_ONLY:-0} == 1 ]]; then provider_id=microsoft; fi
kcadm create identity-provider/instances -r "$REALM" -f - >/dev/null <<JSON
{"alias":"OBS","providerId":"$provider_id","enabled":true,"trustEmail":true,"config":{
"clientId":"ytu-broker","clientSecret":"$BROKER_SECRET","syncMode":"LEGACY",
"authorizationUrl":"$BASE_URL/realms/$MOCK/protocol/openid-connect/auth",
"tokenUrl":"http://localhost:8080/realms/$MOCK/protocol/openid-connect/token",
"userInfoUrl":"http://localhost:8080/realms/$MOCK/protocol/openid-connect/userinfo"}}
JSON
for mapper in \
  '{"name":"school","identityProviderAlias":"OBS","identityProviderMapper":"oidc-user-attribute-idp-mapper","config":{"syncMode":"FORCE","claim":"upn","user.attribute":"schoolEmail"}}' \
  '{"name":"department","identityProviderAlias":"OBS","identityProviderMapper":"oidc-user-attribute-idp-mapper","config":{"syncMode":"FORCE","claim":"department","user.attribute":"department"}}' \
  '{"name":"university","identityProviderAlias":"OBS","identityProviderMapper":"hardcoded-attribute-idp-mapper","config":{"syncMode":"FORCE","attribute":"university","attribute.value":"Yıldız Teknik Üniversitesi"}}'; do
  kcadm create identity-provider/instances/OBS/mappers -r "$REALM" -b "$mapper" >/dev/null
done
stage 'default off and explicit on'
output=$(reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_YTU_FIRST_LOGIN=on)
grep -Fq 'explicit KEYCLOAK_EXISTING_ACCOUNT_PROMPT=on' <<<"$output" || fail 'default enabled protection'
if [[ ${B12_TRANSACTION_ONLY:-0} != 1 ]]; then
  mock_person default-off@std.yildiz.edu.tr 'Fizik'
  ytu_login default-off "$MOCK_USERNAME"
  [[ $LANDED == app ]] || fail 'default-off native first login changed'
fi
output=$(reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EXISTING_ACCOUNT_PROMPT=on)
output2=$(reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EXISTING_ACCOUNT_PROMPT=on)
if grep -Fq 'existing-account protection: updated' <<<"$output2"; then fail 'second on was not idempotent'; fi
printf '  on/keep default and idempotent configuration passed\n'

mail_count() {
  curl -fsS "$MAIL_URL/api/v1/messages?limit=200" \
    | jq --arg to "$1" '[.messages[]? | select(any(.To[]?; .Address == $to))] | length'
}

# mail_code ADDRESS: the six-digit code of the newest mail to the address. The mail must carry no
# link (ADR-0044: a code works only in the session that asked for it). Neither is printed.
mail_code() {
  local id message code
  for _ in $(seq 1 30); do
    id=$(curl -fsS "$MAIL_URL/api/v1/messages?limit=200" \
      | jq -r --arg to "$1" 'first(.messages[]? | select(any(.To[]?; .Address == $to)) | .ID) // empty')
    [[ -n $id ]] && break
    sleep 1
  done
  [[ -n $id ]] || fail 'no code reached the typed address'
  message=$(curl -fsS "$MAIL_URL/api/v1/message/$id")
  jq -e '((.Text // "") + (.HTML // "")) | test("https?://[^ ]*(login-actions|email)") | not' <<<"$message" >/dev/null \
    || fail 'the code mail carries a link'
  code=$(jq -r '.Text // "" | split("\n")[] | select(test("^\\s*[0-9]{6}\\s*$")) | gsub("\\s"; "")' <<<"$message" | head -n 1)
  [[ $code =~ ^[0-9]{6}$ ]] || fail 'the code mail carries no six-digit code'
  printf '%s\n' "$code"
}


link_action() {
  local action=$1
  shift
  follow "$JAR" "$(form_action '')" --data-urlencode "sky-existing-account-action=$action" "$@"
}
on_link_stage() { [[ $LANDED == page && $BODY == *"data-sky-existing-account-stage=\"$1\""* ]]; }
# shows_error CODE MESSAGE_KEY: the page names the error and says its message (the SPI's own fallback
# template, in English: no SKY LAB theme and no internationalization here).
shows_error() {
  local text
  text=$(sed -n "s/^$2=//p" "$REPOSITORY_ROOT/spi/src/main/resources/theme-resources/messages/messages_en.properties")
  [[ -n $text && $BODY == *"data-sky-existing-account-error=\"$1\""* && $BODY == *"$text"* ]]
}
links() { kcadm get "users/$1/federated-identity" -r "$REALM" | jq 'length'; }

PROBE="$BASE_URL/realms/$REALM/broker-link-probe"
if [[ ${B10_AFTER_SIGN_UP_ONLY:-0} == 1 ]]; then
  source "$SCRIPT_DIR/after-sign-up-checks.sh"
  B12_HARNESS_COMPLETE=1
  printf 'after-sign-up: all checks passed (%s configuration assertions + browser package, %ss total)\n' "$AFTER_SIGN_UP_ASSERTIONS" "$SECONDS"
  exit 0
fi
if [[ ${B24_COUNTER_ONLY:-0} == 1 ]]; then
  source "$SCRIPT_DIR/existing-account-counter-checks.sh"
  B12_HARNESS_COMPLETE=1
  printf 'existing-account-counter: all checks passed (%s assertions, %ss total)\n' "$LINK_COUNTER_ASSERTIONS" "$SECONDS"
  exit 0
fi
if [[ ${B12_TRANSACTION_ONLY:-0} != 1 ]]; then
stage 'real first Microsoft login and existing-account code proof'
existing=$(local_person existing-person primary.b12@example.invalid personalEmail=personal.b12@example.invalid personalEmailVerifiedAt=2026-10-01T00:00:00Z)
kcadm get "users/$existing" -r "$REALM" | jq -e '.attributes.personalEmail | length == 1' >/dev/null \
  || fail 'production User Profile dropped the personal-email alias fixture'
mock_person link-one@std.yildiz.edu.tr 'Bilgisayar'
ytu_login link-one "$MOCK_USERNAME"
on_link_stage question || fail "question missing ($(page_summary))"
link_action existing
link_action send --data-urlencode username=personal.b12@example.invalid
on_link_stage code || fail 'code stage missing'
code=$(mail_code primary.b12@example.invalid)
link_action verify --data-urlencode "code=$code"
[[ $LANDED == app ]] || fail "code link did not reach app ($(page_summary))"
[[ $(links "$existing") == 1 ]] || fail 'code link did not preserve one account'
kcadm get "users/$existing" -r "$REALM" | jq -e '.email=="primary.b12@example.invalid" and .emailVerified==true and .firstName=="Yeni" and .lastName=="Öğrenci" and .attributes.schoolEmail[0]=="link-one@std.yildiz.edu.tr"' >/dev/null || fail 'primary, Microsoft name or school profile was wrong'
ytu_login linked-again "$MOCK_USERNAME"
[[ $LANDED == app ]] || fail 'a linked account saw the question'
printf '  real code proof: one account, current primary preserved, trusted Microsoft name, repeat login passed\n'

stage 'unknown identifier and explicit new-account escape'
mock_person link-unknown@std.yildiz.edu.tr 'Fizik'
ytu_login unknown "$MOCK_USERNAME"
link_action existing
link_action send --data-urlencode username=nobody.b12@example.invalid
on_link_stage code || fail 'unknown identifier page differs'
[[ $(mail_count nobody.b12@example.invalid) == 0 ]] || fail 'an unknown account was mailed'
for _ in 1 2 3 4 5 6; do link_action verify --data-urlencode code=000000; done
on_link_stage code && shows_error code_expired emailCodeError.code_expired || fail "a spent code did not say so ($(page_summary))"
link_action new-account
[[ $LANDED == app ]] || fail "explicit new account failed ($(page_summary))"
user_by_username "$MOCK_USERNAME" | jq -e '.email=="link-unknown@std.yildiz.edu.tr" and .emailVerified==true' >/dev/null || fail 'new account school primary is wrong'
printf '  unknown identifier: same page, no mail, a spent code says so, explicit new-account escape passed\n'

stage 'native password proof'
kcadm update "realms/$REALM" -s bruteForceProtected=true -s failureFactor=20 >/dev/null
password_id=$(local_person proof-password password.b12@example.invalid personalEmail=password.alias.b12@example.invalid personalEmailVerifiedAt=2026-10-01T00:00:00Z)
mock_person link-password@std.yildiz.edu.tr 'Kimya'
ytu_login password "$MOCK_USERNAME"
link_action existing
link_action password --data-urlencode username=password.alias.b12@example.invalid
[[ $BODY == *'id="kc-form-login"'* ]] || fail 'native password form missing'
[[ $BODY != *'value="proof-password"'* ]] || fail 'native password form exposed the canonical username'
follow "$JAR" "$(form_action kc-form-login)" --data-urlencode username=password.alias.b12@example.invalid \
  --data-urlencode password=wrong-fixture-password --data-urlencode credentialId=
[[ $BODY == *'id="kc-form-login"'* && $(links "$password_id") == 0 ]] || fail 'wrong alias password authenticated'
# bf_failures USER_ID WANTED: the brute-force count reaches WANTED and stays there (a second count
# for the same wrong password would show up after the first).
bf_failures() {
  local count=''
  for _ in $(seq 1 10); do
    count=$(kcadm get "attack-detection/brute-force/users/$1" -r "$REALM" | jq -r '.numFailures // 0')
    ((count >= $2)) && break
    sleep 0.2
  done
  sleep 1
  count=$(kcadm get "attack-detection/brute-force/users/$1" -r "$REALM" | jq -r '.numFailures // 0')
  [[ $count == "$2" ]] || fail "brute-force count of the target is $count, not $2"
}
# A personalEmail alias names nobody in Keycloak's lookup: the SPI counts the wrong password, once.
bf_failures "$password_id" 1
# The canonical username names the target in Keycloak's lookup: Keycloak counts it, the SPI does not.
link_action change
on_link_stage identifier || fail "change from the password page did not reach the identifier ($(page_summary))"
link_action password --data-urlencode username=proof-password
follow "$JAR" "$(form_action kc-form-login)" --data-urlencode username=proof-password \
  --data-urlencode password=wrong-fixture-password --data-urlencode credentialId=
[[ $BODY == *'id="kc-form-login"'* && $(links "$password_id") == 0 ]] || fail 'wrong username password authenticated'
bf_failures "$password_id" 2
link_action change
link_action password --data-urlencode username=password.alias.b12@example.invalid
follow "$JAR" "$(form_action kc-form-login)" --data-urlencode username=password.alias.b12@example.invalid --data-urlencode "password=$LOCAL_PASSWORD" --data-urlencode credentialId=
[[ $LANDED == app && $(links "$password_id") == 1 ]] || fail 'native password proof failed'
kcadm update "realms/$REALM" -s bruteForceProtected=false >/dev/null
printf '  native password via personalEmail alias: hidden canonical username, wrong-password BF count exactly once (alias and username), correct proof passed\n'

stage 'school address held as a personal alias is suggested without proving the account'
candidate_id=$(local_person school-candidate candidate.primary.b12@example.invalid \
  personalEmail=school-candidate@std.yildiz.edu.tr personalEmailVerifiedAt=2026-10-01T00:00:00Z)
mock_person school-candidate@std.yildiz.edu.tr 'İstatistik'
ytu_login school-candidate "$MOCK_USERNAME"
[[ $BODY == *'data-sky-existing-account-candidate="true"'* && $(links "$candidate_id") == 0 ]] || fail 'school candidate was not safely suggested'
link_action existing
[[ $BODY == *'value="school-candidate@std.yildiz.edu.tr"'* && $BODY != *'candidate.primary.b12@example.invalid'* ]] \
  || fail 'school candidate identifier prefill exposed its primary'
link_action send --data-urlencode username=school-candidate@std.yildiz.edu.tr
code=$(mail_code candidate.primary.b12@example.invalid)
link_action verify --data-urlencode "code=$code"
[[ $LANDED == app && $(links "$candidate_id") == 1 ]] || fail 'school candidate proof did not link'
printf '  Microsoft-proven school personalEmail candidate: suggestion only, primary code proof required passed\n'

stage 'TOTP cannot be bypassed after the code or password'
PROBE="$BASE_URL/realms/$REALM/broker-link-probe"
otp_code() {
  local encoded
  encoded=$(node -e '
    const alphabet="ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"; let bits=0,value=0,out="";
    for (const byte of Buffer.from("b12-fixed-fixture-secret-0123456789")) {
      value=((value<<8)|byte)&65535; bits+=8;
      while(bits>=5) { out+=alphabet[(value>>>(bits-5))&31]; bits-=5; }
    }
    if(bits>0)out+=alphabet[(value<<(5-bits))&31]; process.stdout.write(out);')
  node "$SCRIPT_DIR/totp-code.mjs" "$encoded"
}
for method in code password; do
  otp_id=$(local_person "otp-$method" "otp.$method.b12@example.invalid")
  curl -fsS -X POST "$PROBE/otp-$method/factor?user=otp-$method" >/dev/null
  mock_person "link-otp-$method@std.yildiz.edu.tr" 'Matematik'
  ytu_login "otp-$method" "$MOCK_USERNAME"
  link_action existing
  if [[ $method == code ]]; then
    link_action send --data-urlencode "username=otp-$method"
    code=$(mail_code "otp.$method.b12@example.invalid")
    link_action verify --data-urlencode "code=$code"
  else
    link_action password --data-urlencode "username=otp-$method"
    follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "username=otp-$method" \
      --data-urlencode password=wrong-fixture-password --data-urlencode credentialId=
    [[ $LANDED == page && $(links "$otp_id") == 0 ]] || fail 'wrong password linked an account'
    follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "username=otp-$method" \
      --data-urlencode "password=$LOCAL_PASSWORD" --data-urlencode credentialId=
  fi
  [[ $BODY == *'id="kc-otp-login-form"'* && $(links "$otp_id") == 0 ]] || fail 'TOTP was bypassed'
  follow "$JAR" "$(form_action kc-otp-login-form)" --data-urlencode otp=not-a-code
  [[ $BODY == *'id="kc-otp-login-form"'* && $(links "$otp_id") == 0 ]] || fail 'wrong TOTP linked an account'
  follow "$JAR" "$(form_action kc-otp-login-form)" --data-urlencode "otp=$(otp_code)"
  [[ $LANDED == app && $(links "$otp_id") == 1 ]] || fail 'valid second factor failed'
done
printf '  code/password followed by native TOTP, wrong password/OTP refusals passed\n'

stage 'a link that outlives its ten minutes starts again with a message'
late_id=$(local_person late-link late.link.b12@example.invalid)
curl -fsS -X POST "$PROBE/late-link/factor?user=late-link" >/dev/null
late_totp() {
  link_action password --data-urlencode username=late-link
  follow "$JAR" "$(form_action kc-form-login)" --data-urlencode username=late-link \
    --data-urlencode "password=$LOCAL_PASSWORD" --data-urlencode credentialId=
  [[ $BODY == *'id="kc-otp-login-form"'* && $(links "$late_id") == 0 ]] || fail "the TOTP page did not open ($(page_summary))"
}
age_link() {
  curl -fsS --cookie "$JAR" -X POST "$PROBE/late-link/age-link" | jq -e '.aged == true' >/dev/null \
    || fail 'the fixture did not age the link of this browser'
}
late_start_again() { # late_start_again WHAT: the identifier page with the message and the typed input
  on_link_stage identifier && shows_error link_expired existingAccountExpired && [[ $BODY == *'value="late-link"'* ]] \
    || fail "$1 after the ten minutes did not start again with the message ($(page_summary))"
  [[ $(links "$late_id") == 0 ]] || fail "$1 after the ten minutes linked the account"
}
mock_person link-late@std.yildiz.edu.tr 'Fizik'
ytu_login late "$MOCK_USERNAME"
link_action existing
late_totp
age_link
follow "$JAR" "$(form_action kc-otp-login-form)" --data-urlencode "otp=$(otp_code)"
late_start_again 'the right code'
late_totp
age_link
# A reload: the address of the page, which is the form's without its session code.
follow "$JAR" "$(form_action kc-otp-login-form | sed -E 's/session_code=[^&]*&//')"
late_start_again 'a reload'
late_totp
follow "$JAR" "$(form_action kc-otp-login-form)" --data-urlencode "otp=$(otp_code)"
[[ $LANDED == app && $(links "$late_id") == 1 ]] || fail "the link did not finish after a new start ($(page_summary))"
printf '  after the ten minutes: the right code and a reload start again with a message, then the link finishes passed\n'

stage 'a new start from the TOTP page: another account, a new account, another address'
# The password selected restart-first and its TOTP page is open. Keycloak 26.8.3 keeps a selected
# person until the flow starts again, so each of these choices starts the first broker login again.
restart_first=$(local_person restart-first restart.first.b12@example.invalid)
curl -fsS -X POST "$PROBE/restart-first/factor?user=restart-first" >/dev/null
restart_second=$(local_person restart-second restart.second.b12@example.invalid)
to_totp() {
  link_action existing
  link_action password --data-urlencode username=restart-first
  follow "$JAR" "$(form_action kc-form-login)" --data-urlencode username=restart-first \
    --data-urlencode "password=$LOCAL_PASSWORD" --data-urlencode credentialId=
  [[ $BODY == *'id="kc-otp-login-form"'* && $(links "$restart_first") == 0 ]] || fail "the TOTP page did not open ($(page_summary))"
}
mock_person link-restart@std.yildiz.edu.tr 'Fizik'
ytu_login restart "$MOCK_USERNAME"
# Another address typed on the TOTP page: a new start at the identifier with the try-again error, no mail.
to_totp
follow "$JAR" "$(form_action kc-otp-login-form)" --data-urlencode sky-existing-account-action=send \
  --data-urlencode username=restart.second.b12@example.invalid
on_link_stage identifier && [[ $BODY == *'role="alert"'* ]] || fail "another address did not start again with an error ($(page_summary))"
sleep 1
[[ $(mail_count restart.second.b12@example.invalid) == 0 ]] || fail 'another address typed on the TOTP page was mailed'
[[ $(links "$restart_first") == 0 && $(links "$restart_second") == 0 ]] || fail 'another address linked an account'
# "Another account" on the TOTP page: the identifier page, nobody linked; another account then links.
to_totp
follow "$JAR" "$(form_action kc-otp-login-form)" --data-urlencode sky-existing-account-action=change
on_link_stage identifier || fail "another account did not start again at the identifier ($(page_summary))"
[[ $(links "$restart_first") == 0 ]] || fail 'another account linked the first one'
link_action send --data-urlencode username=restart-second
on_link_stage code || fail "the code stage did not open after a new start ($(page_summary))"
code=$(mail_code restart.second.b12@example.invalid)
link_action verify --data-urlencode "code=$code"
[[ $LANDED == app && $(links "$restart_second") == 1 && $(links "$restart_first") == 0 ]] \
  || fail "another account did not link after a new start ($(page_summary))"
# Mail goes out in the background: one sent for the address typed on the TOTP page would be here by now.
[[ $(mail_count restart.second.b12@example.invalid) == 1 ]] || fail 'the other account got more mail than its one code'
# "New account" on the TOTP page: a new start that creates the account, the first one stays unlinked.
# The new account still gets the one-time Personal e-mail offer the flow's first step scheduled.
reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_PERSONAL_EMAIL_OFFER=on >/dev/null
mock_person link-restart-new@std.yildiz.edu.tr 'Fizik'
ytu_login restart-new "$MOCK_USERNAME"
to_totp
follow "$JAR" "$(form_action kc-otp-login-form)" --data-urlencode sky-existing-account-action=new-account
[[ $BODY == *'id="kc-personal-email-offer-form"'* ]] \
  || fail "a new account from the TOTP page was not offered a personal e-mail ($(page_summary))"
follow "$JAR" "$(form_action kc-personal-email-offer-form)" --data-urlencode sky-offer-action=skip
[[ $LANDED == app ]] || fail "a new account from the TOTP page did not reach the app ($(page_summary))"
user_by_username "$MOCK_USERNAME" | jq -e '.email=="link-restart-new@std.yildiz.edu.tr"' >/dev/null \
  || fail 'a new account from the TOTP page was not created with the school address'
[[ $(links "$restart_first") == 0 ]] || fail 'a new account from the TOTP page linked the existing one'
reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_PERSONAL_EMAIL_OFFER=off >/dev/null
printf '  a new start from the TOTP page: another address (no mail), another account, a new account (with its offer) passed\n'

stage 'A6 native link with feature on'
a6=$(local_person b12-a6 a6.b12@example.invalid)
mock_person link-a6@std.yildiz.edu.tr 'Biyoloji'
JAR="$STATE_DIR/a6.cookies"
follow "$JAR" "$(auth_url '&kc_action=idp_link:OBS')"
follow "$JAR" "$(form_action kc-form-login)" --data-urlencode username=b12-a6 --data-urlencode "password=$LOCAL_PASSWORD" --data-urlencode credentialId=
follow "$JAR" "$(form_action '')" --data-urlencode continue=
follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "username=$MOCK_USERNAME" --data-urlencode "password=$MOCK_PASSWORD" --data-urlencode credentialId=
[[ $LANDED == app && $(links "$a6") == 1 ]] || fail 'feature-on A6 link failed'
kcadm get "users/$a6" -r "$REALM" | jq -e '.email=="a6.b12@example.invalid"' >/dev/null || fail 'A6 primary changed'
printf '  feature-on A6 native link passed\n'

# a6_to_tenant LABEL USERNAME: a fresh browser signs in as the person, asks for the YTÜ link and stops
# at the tenant's sign-in page. a6_at_tenant: the last step, as MOCK_USERNAME; back at the application.
a6_to_tenant() {
  JAR="$STATE_DIR/$1.cookies"
  rm -f "$JAR"
  follow "$JAR" "$(auth_url '&kc_action=idp_link:OBS')"
  follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "username=$2" --data-urlencode "password=$LOCAL_PASSWORD" --data-urlencode credentialId=
  [[ $LANDED == page && $BODY == *'name="continue"'* ]] || fail "$1: the link was not asked for ($(page_summary))"
  follow "$JAR" "$(form_action '')" --data-urlencode continue=
}
a6_at_tenant() {
  follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "username=$MOCK_USERNAME" --data-urlencode "password=$MOCK_PASSWORD" --data-urlencode credentialId=
  [[ $LANDED == app && $LOCATION == *'kc_action=idp_link'* ]] || fail "the link did not come back to the application ($(page_summary))"
}
a6_status() { grep -Eo 'kc_action_status=[a-z_]+' <<<"$LOCATION" | cut -d= -f2; }
# a6_refused USER_ID WHAT: the application got the refusal and nothing of the link was written.
a6_refused() {
  [[ $(a6_status) == school_email_in_use ]] || fail "$2: the link was not refused ($(a6_status))"
  [[ $(links "$1") == 0 ]] || fail "$2: a refused link was written"
  kcadm get "users/$1" -r "$REALM" | jq -e '(.attributes.schoolEmail // []) == [] and (.attributes.university // []) == []' >/dev/null \
    || fail "$2: a refused link left YTÜ attributes behind"
}

stage 'A6 refuses a school address that is proven on another account'
older=$(local_person a6-older taken-primary@std.yildiz.edu.tr)
local_person a6-older-personal a6.older.personal@example.invalid personalEmail=taken-personal@std.yildiz.edu.tr \
  personalEmailVerifiedAt=2026-10-01T00:00:00Z >/dev/null
newer=$(local_person a6-newer a6.newer@example.invalid)
for held in primary personal; do
  mock_person "Taken-$held@std.yildiz.edu.tr" 'Fizik'
  a6_to_tenant "a6-taken-$held" a6-newer
  a6_at_tenant
  a6_refused "$newer" "the address of another account ($held)"
done
[[ $(links "$older") == 0 ]] || fail 'the refusal linked the account that holds the address'
# The YTÜ account that b12-a6 has already linked.
MOCK_USERNAME=link-a6@std.yildiz.edu.tr
a6_to_tenant a6-taken-link a6-newer
a6_at_tenant
a6_refused "$newer" 'a YTÜ account linked to another account'
[[ $(links "$a6") == 1 ]] || fail 'the refusal touched the linked account'
printf '  A6: another account with the address as Primary, as Personal, or with the YTÜ link refuses it, nothing written passed\n'

stage 'A6 is not blocked by an address nobody proved, and accounts that already share one keep working'
squatter=$(local_person a6-squatter unproven-a6@std.yildiz.edu.tr)
kcadm update "users/$squatter" -r "$REALM" -s emailVerified=false >/dev/null
mock_person unproven-a6@std.yildiz.edu.tr 'Fizik'
a6_to_tenant a6-unproven a6-newer
a6_at_tenant
[[ $(a6_status) == success && $(links "$newer") == 1 ]] || fail "an unverified address of somebody else blocked the link ($(a6_status))"
local_person a6-shared-older shared-a6@std.yildiz.edu.tr >/dev/null
mock_person shared-a6@std.yildiz.edu.tr 'Fizik'
shared=$(local_person a6-shared-linked a6.shared.linked@example.invalid schoolEmail=shared-a6@std.yildiz.edu.tr)
kcadm create "users/$shared/federated-identity/OBS" -r "$REALM" \
  -b "{\"identityProvider\":\"OBS\",\"userId\":\"$MOCK_ID\",\"userName\":\"$MOCK_USERNAME\"}" >/dev/null
ytu_login a6-shared "$MOCK_USERNAME"
[[ $LANDED == app && $(links "$shared") == 1 ]] || fail "an account that already shared its address could not sign in ($(page_summary))"
printf '  A6: an unverified address does not block the link; an existing shared address still signs in passed\n'

stage 'two simultaneous A6 links of one YTÜ account: one is linked, the other refused'
for round in 1 2; do
  mock_person "race-$round-a6@std.yildiz.edu.tr" 'Fizik'
  racers=()
  runs=()
  for side in left right; do
    racers+=("$(local_person "a6-race-$round-$side" "a6.race.$round.$side@example.invalid")")
    a6_to_tenant "a6-race-$round-$side" "a6-race-$round-$side"
    (
      STATE_DIR="$STATE_DIR/a6-race-$round-$side"
      mkdir -p "$STATE_DIR"
      # Both browsers are at the tenant's page before either posts.
      for _ in $(seq 1 300); do [[ -e $STATE_DIR/../a6-race-$round.go ]] && break; sleep 0.1; done
      a6_at_tenant
      a6_status >"$STATE_DIR/status"
    ) &
    runs+=("$!")
  done
  : >"$STATE_DIR/a6-race-$round.go"
  for run in "${runs[@]}"; do wait "$run" || fail 'a simultaneous link did not come back to the application'; done
  [[ $(cat "$STATE_DIR/a6-race-$round-left/status" "$STATE_DIR/a6-race-$round-right/status" | sort | paste -sd, -) == school_email_in_use,success ]] \
    || fail 'two simultaneous links did not end as one link and one refusal'
  [[ $(($(links "${racers[0]}") + $(links "${racers[1]}"))) == 1 ]] || fail 'two simultaneous links were both written'
done
printf '  A6: two simultaneous links of one YTÜ account end as one link and one refusal passed\n'

stage 'a waiting "new account" answer opens nothing once the YTÜ account was linked elsewhere'
stale_owner=$(local_person a6-stale a6.stale@example.invalid)
mock_person stale-a6@std.yildiz.edu.tr 'Fizik'
ytu_login a6-stale-first "$MOCK_USERNAME"
on_link_stage question || fail "question missing ($(page_summary))"
stale_jar=$JAR
stale_action=$(form_action '')
a6_to_tenant a6-stale-link a6-stale
a6_at_tenant
[[ $(a6_status) == success && $(links "$stale_owner") == 1 ]] || fail "the link from the other browser failed ($(a6_status))"
request "$stale_jar" "$stale_action" --data-urlencode sky-existing-account-action=new-account
[[ $STATUS == 409 && $BODY == *"$(sed -n 's/^ytuLinkSchoolEmailInUse=//p' "$REPOSITORY_ROOT/spi/src/main/resources/theme-resources/messages/messages_en.properties")"* ]] \
  || fail "the stale answer was not refused with its message (HTTP $STATUS)"
[[ -z $(user_by_username "$MOCK_USERNAME") ]] || fail 'the stale answer opened a second account'
printf '  a stale "new account" answer: refused with a message, no second account passed\n'

# message_en KEY: the SPI's own English text; there is no SKY LAB theme here.
message_en() { sed -n "s/^$1=//p" "$REPOSITORY_ROOT/spi/src/main/resources/theme-resources/messages/messages_en.properties"; }
# ytu_to_tenant LABEL: a fresh browser at the tenant's sign-in page (the YTÜ button).
ytu_to_tenant() {
  JAR="$STATE_DIR/$1.cookies"
  rm -f "$JAR"
  follow "$JAR" "$(auth_url '&kc_idp_hint=OBS')"
  [[ $LANDED == page ]] || fail "$1: the YTÜ button did not reach the tenant's sign-in page ($(page_summary))"
}
# walk URL [curl arguments...]: like follow, but takes a page of any status, and stops before a first
# login's second request, the one that writes the link. WALKED is the last address asked for.
walk() {
  local hops=0
  WALKED=$1
  shift
  request "$JAR" "$WALKED" "$@"
  while [[ $STATUS == 30[1237] && $LOCATION != *'/broker/after-first-broker-login'* && $LOCATION != "$APP_REDIRECT"* ]]; do
    WALKED=$LOCATION
    [[ $WALKED == http* ]] || WALKED="$BASE_URL$WALKED"
    request "$JAR" "$WALKED"
    hops=$((hops + 1))
    ((hops < 25)) || fail 'too many redirects'
  done
}
# paused_before_the_link WHAT: the first login has finished its first request; SECOND_REQUEST is next.
paused_before_the_link() {
  [[ $STATUS == 30[1237] && $LOCATION == *'/broker/after-first-broker-login'* ]] \
    || fail "$1: the first login did not stop before its second request (HTTP $STATUS)"
  SECOND_REQUEST=$LOCATION
  [[ $SECOND_REQUEST == http* ]] || SECOND_REQUEST="$BASE_URL$SECOND_REQUEST"
  FIRST_JAR=$JAR
}

stage 'a YTÜ account linked elsewhere between the two requests of a first login'
# new: "no, my first time" opened an account. chosen: an existing account was proven with a code.
# native: the realm's existing-account prompt is off, Keycloak opened the account without a page.
for kind in new chosen native; do
  if [[ $kind == native ]]; then reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EXISTING_ACCOUNT_PROMPT=off >/dev/null; fi
  mock_person "Between-$kind@std.yildiz.edu.tr" 'Fizik' "between.$kind.mail@std.yildiz.edu.tr"
  other=$(local_person "between-$kind-other" "between.$kind.other@example.invalid")
  if [[ $kind == native ]]; then
    ytu_to_tenant "between-$kind"
    walk "$(form_action kc-form-login)" --data-urlencode "username=$MOCK_USERNAME" --data-urlencode "password=$MOCK_PASSWORD" --data-urlencode credentialId=
  else
    ytu_login "between-$kind" "$MOCK_USERNAME"
    on_link_stage question || fail "$kind: question missing ($(page_summary))"
    if [[ $kind == new ]]; then
      walk "$(form_action '')" --data-urlencode sky-existing-account-action=new-account
    else
      first=$(local_person between-chosen between.chosen@example.invalid)
      link_action existing
      link_action send --data-urlencode username=between-chosen
      code=$(mail_code between.chosen@example.invalid)
      walk "$(form_action '')" --data-urlencode sky-existing-account-action=verify --data-urlencode "code=$code"
    fi
  fi
  paused_before_the_link "$kind"
  if [[ $kind != chosen ]]; then
    first=$(user_by_username "$MOCK_USERNAME" | jq -r '.id // empty')
    [[ -n $first ]] || fail "$kind: the first request opened no account"
  fi
  [[ $(links "$first") == 0 ]] || fail "$kind: the first request already wrote the link"
  a6_to_tenant "between-$kind-other" "between-$kind-other"
  a6_at_tenant
  [[ $(a6_status) == success && $(links "$other") == 1 ]] || fail "$kind: the link in between was not made ($(a6_status))"
  request "$FIRST_JAR" "$SECOND_REQUEST"
  [[ $STATUS == 409 && $BODY == *"$(message_en ytuLinkSchoolEmailInUse)"* ]] \
    || fail "$kind: the late first login was not refused with its message (HTTP $STATUS)"
  [[ $(links "$first") == 0 && $(links "$other") == 1 ]] || fail "$kind: the YTÜ account does not have exactly one owner"
  if [[ $kind == chosen ]]; then
    kcadm get "users/$first" -r "$REALM" | jq -e '(.attributes.schoolEmail // []) == [] and (.attributes.university // []) == [] and .firstName == "Yerel"' >/dev/null \
      || fail 'the refused link changed the chosen account'
  else
    # The account the first request opened stays as Keycloak left it: its address is not verified.
    kcadm get "users/$first" -r "$REALM" | jq -e '.emailVerified == false' >/dev/null || fail "$kind: the refused first login verified an address"
  fi
  # The person is not stuck: the same YTÜ sign-in opens the account that has the link.
  ytu_login "between-$kind-again" "$MOCK_USERNAME"
  [[ $LANDED == app && $(links "$first") == 0 && $(links "$other") == 1 ]] \
    || fail "$kind: the YTÜ sign-in does not open the account with the link ($(page_summary))"
  if [[ $kind == native ]]; then reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EXISTING_ACCOUNT_PROMPT=on >/dev/null; fi
done
# The other way round: the opened account's username is the School e-mail itself, which already counts as
# proven. The link in between is refused and the first login finishes.
mock_person between-name@std.yildiz.edu.tr 'Fizik'
other=$(local_person between-name-other between.name.other@example.invalid)
ytu_login between-name "$MOCK_USERNAME"
walk "$(form_action '')" --data-urlencode sky-existing-account-action=new-account
paused_before_the_link name
a6_to_tenant between-name-other between-name-other
a6_at_tenant
a6_refused "$other" 'a first login that opened its account a moment ago'
follow "$FIRST_JAR" "$SECOND_REQUEST"
[[ $LANDED == app ]] || fail "the first login did not finish ($(page_summary))"
[[ $(links "$(user_by_username "$MOCK_USERNAME" | jq -r .id)") == 1 ]] || fail 'the first login did not write its link'
printf '  between the two requests: one owner, the other is refused with a message; also with the prompt off passed\n'

stage 'a School e-mail or Microsoft account held by another request: try again, nothing written'
keycloak_sql() { docker exec -i "$PG_CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -U keycloak -d keycloak -c "$1"; }
held_keys() {
  keycloak_sql "select count(*) from pg_locks l join pg_stat_activity a using (pid) where a.application_name='held-key' and l.locktype='advisory' and l.granted"
}
wait_held_keys() {
  local count=''
  for _ in $(seq 1 100); do
    count=$(held_keys)
    [[ $count == "$1" ]] && return
    sleep 0.1
  done
  fail "$count locks are held, not $1"
}
# hold_key SCOPE: another database session holds the lock until release_key.
hold_key() {
  docker exec -d -e PGAPPNAME=held-key "$PG_CONTAINER" psql -X -q -U keycloak -d keycloak \
    -c "select pg_advisory_lock(hashtextextended('$1',0)); select pg_sleep(300)"
  wait_held_keys 1
}
release_key() {
  keycloak_sql "select pg_terminate_backend(pid) from pg_stat_activity where application_name='held-key'" >/dev/null
  wait_held_keys 0
}
realm_id=$(kcadm get "realms/$REALM" | jq -r .id)
address_key() { printf 'sky-email-address:%s:%s:%s:%s' "${#realm_id}" "$realm_id" "${#1}" "$1"; }
subject_key() { printf 'sky-broker-subject:%s:%s:3:OBS:%s:%s' "${#realm_id}" "$realm_id" "${#1}" "$1"; }
is_busy_page() { [[ $STATUS == 503 && $BODY == *"$(message_en ytuLinkBusy)"* ]]; }
# A link of a signed-in person: the application is told to offer another try.
busy=$(local_person busy-a6 busy.a6@example.invalid)
mock_person busy-a6@std.yildiz.edu.tr 'Fizik'
busy_subject=$MOCK_ID
a6_to_tenant busy-a6 busy-a6
hold_key "$(address_key busy-a6@std.yildiz.edu.tr)"
a6_at_tenant
[[ $(a6_status) == error && $(links "$busy") == 0 ]] || fail "a link whose address is held did not ask to try again ($(a6_status))"
# Only that address is held: a link of another person is not kept waiting.
other=$(local_person busy-other busy.other@example.invalid)
mock_person busy-other@std.yildiz.edu.tr 'Fizik'
a6_to_tenant busy-other busy-other
a6_at_tenant
[[ $(a6_status) == success && $(links "$other") == 1 ]] || fail "a held address kept another person from linking ($(a6_status))"
release_key
MOCK_USERNAME=busy-a6@std.yildiz.edu.tr
a6_to_tenant busy-a6-again busy-a6
a6_at_tenant
[[ $(a6_status) == success && $(links "$busy") == 1 ]] || fail "the second try did not link ($(a6_status))"
# A first login: its first step, then the answer "no, my first time"; a reload asks again.
mock_person busy-first@std.yildiz.edu.tr 'Fizik'
ytu_to_tenant busy-first
tenant_form=$(form_action kc-form-login)
hold_key "$(subject_key "$MOCK_ID")"
walk "$tenant_form" --data-urlencode "username=$MOCK_USERNAME" --data-urlencode "password=$MOCK_PASSWORD" --data-urlencode credentialId=
is_busy_page || fail "a first login whose Microsoft account is held did not ask to try again (HTTP $STATUS)"
release_key
follow "$JAR" "$WALKED"
on_link_stage question || fail "a reload did not continue the first login ($(page_summary))"
answer=$(form_action '')
hold_key "$(address_key busy-first@std.yildiz.edu.tr)"
walk "$answer" --data-urlencode sky-existing-account-action=new-account
is_busy_page || fail "a new account whose address is held did not ask to try again (HTTP $STATUS)"
[[ -z $(user_by_username "$MOCK_USERNAME") ]] || fail 'an account was opened without the lock'
release_key
follow "$JAR" "$(sed -E 's/session_code=[^&]*&//' <<<"$answer")"
[[ $LANDED == app ]] || fail "a reload did not open the account ($(page_summary))"
[[ $(links "$(user_by_username "$MOCK_USERNAME" | jq -r .id)") == 1 ]] || fail 'the account opened by the reload has no link'
# The second request of a first login waits as well: a lock released in time only delays it.
second=$(local_person busy-second busy.second@example.invalid)
mock_person busy-second@std.yildiz.edu.tr 'Fizik'
to_second_request() {
  local mails
  mails=$(mail_count busy.second@example.invalid)
  ytu_login "$1" "$MOCK_USERNAME"
  link_action existing
  link_action send --data-urlencode username=busy-second
  for _ in $(seq 1 30); do (($(mail_count busy.second@example.invalid) > mails)) && break; sleep 1; done
  code=$(mail_code busy.second@example.invalid)
  walk "$(form_action '')" --data-urlencode sky-existing-account-action=verify --data-urlencode "code=$code"
  paused_before_the_link "$1"
}
to_second_request busy-second-late
hold_key "$(subject_key "$MOCK_ID")"
request "$FIRST_JAR" "$SECOND_REQUEST"
[[ $STATUS == 503 && $BODY == *"$(message_en ytuFirstLoginBusy)"* && $(links "$second") == 0 ]] \
  || fail "a second request whose Microsoft account stays held did not say to sign in again (HTTP $STATUS)"
release_key
to_second_request busy-second-again
hold_key "$(subject_key "$MOCK_ID")"
(sleep 2; release_key) &
release=$!
follow "$FIRST_JAR" "$SECOND_REQUEST"
wait "$release" || fail 'the lock was not released'
[[ $LANDED == app && $(links "$second") == 1 ]] || fail "a lock released in time kept the link from being written ($(page_summary))"
# The login events name the refusal only by its key, never the address or the Microsoft account.
kcadm get events -r "$REALM" -q "user=$busy" -q max=100 | jq -e --arg address busy-a6@std.yildiz.edu.tr --arg subject "$busy_subject" '
  map(select(.error != null)) | length > 0
    and all(.[]; tojson | ascii_downcase | (contains($address) or contains($subject)) | not)' >/dev/null \
  || fail 'the event of a link that ran out of time is missing, or names the address or the Microsoft account'
printf '  held by another request: the link and the first login ask to try again, others do not wait, a reload finishes passed\n'

stage 'the chosen account is refused while a third account has proven the School e-mail'
third=$(local_person third-holder third.holder@example.invalid personalEmail=third-own@std.yildiz.edu.tr \
  personalEmailVerifiedAt=2026-10-01T00:00:00Z)
chosen=$(local_person third-chosen third.chosen@example.invalid)
mock_person third-own@std.yildiz.edu.tr 'Fizik'
ytu_login third "$MOCK_USERNAME"
link_action existing
link_action send --data-urlencode username=third-chosen
code=$(mail_code third.chosen@example.invalid)
link_action verify --data-urlencode "code=$code"
on_link_stage identifier && shows_error school_email_in_use ytuLinkSchoolEmailInUse \
  || fail "the chosen account was not refused with its message ($(page_summary))"
[[ $BODY != *'third.holder@example.invalid'* && $BODY != *'third-holder'* ]] || fail 'the refusal names the other account'
[[ $(links "$chosen") == 0 && $(links "$third") == 0 ]] || fail 'a refused choice linked an account'
link_action send --data-urlencode username=third-own@std.yildiz.edu.tr
code=$(mail_code third.holder@example.invalid)
link_action verify --data-urlencode "code=$code"
[[ $LANDED == app && $(links "$third") == 1 && $(links "$chosen") == 0 ]] \
  || fail "the account that has proven the address could not be linked ($(page_summary))"
printf '  a third account has proven the School e-mail: the chosen one is refused, that one links passed\n'

stage 'the profile page of a first login refuses an address typed as the username'
local_person typed-holder typed.holder@example.invalid personalEmail=typed-own@std.yildiz.edu.tr \
  personalEmailVerifiedAt=2026-10-01T00:00:00Z >/dev/null
mock_person typed-own@std.yildiz.edu.tr 'Fizik'
ytu_login typed "$MOCK_USERNAME"
link_action new-account
name_error=$(message_en usernameWithAtMessage)
[[ -n $name_error && $BODY == *"value=\"$MOCK_USERNAME\""* && $BODY != *"$name_error"* ]] \
  || fail "the profile page does not open with the name Microsoft sent and no error ($(page_summary))"
# profile_page_keeps LABEL FIELD=VALUE...: the page comes back and the typed address opened no account.
typed=somebody.else@std.yildiz.edu.tr
profile_page_keeps() {
  local label=$1 field fields=()
  shift
  for field in "$@"; do fields+=(--data-urlencode "$field"); done
  follow "$JAR" "$(form_action kc-idp-review-profile-form)" "${fields[@]}"
  [[ $LANDED == page && $BODY == *'id="kc-idp-review-profile-form"'* ]] || fail "$label: the profile page did not come back ($(page_summary))"
  [[ -z $(user_by_username "$typed") && -z $(user_by_username "$MOCK_USERNAME") ]] || fail "$label: an account was opened"
}
# Keycloak reads the username from two fields; with this many fields the second one would win.
many=()
for ((n = 1; n <= 500; n++)); do many+=("field$n=x"); done
for other in "username=$typed" "username=typed@example.invalid" "user.attributes.username=$typed" \
  "both" "many"; do
  case $other in
    both) profile_page_keeps "$other" "username=$MOCK_USERNAME" "user.attributes.username=$typed" ;;
    many) profile_page_keeps "$other" "username=$MOCK_USERNAME" "user.attributes.username=$typed" "${many[@]}" ;;
    *) profile_page_keeps "$other" "$other" ;;
  esac
  [[ $BODY == *"$name_error"* ]] || fail "$other: an address typed as the username was not refused ($(page_summary))"
done
# The e-mail is view-only on this page: Keycloak itself refuses another one, under either name.
for field in email user.attributes.email; do
  profile_page_keeps "$field" "username=$MOCK_USERNAME" "$field=$typed" "${many[@]}"
done
follow "$JAR" "$(form_action kc-idp-review-profile-form)" --data-urlencode "username=$MOCK_USERNAME"
[[ $LANDED == app ]] || fail "the name Microsoft sent was not accepted ($(page_summary))"
[[ $(links "$(user_by_username "$MOCK_USERNAME" | jq -r .id)") == 1 ]] || fail 'the account with the name Microsoft sent has no link'
printf '  profile page: an address typed as the username is refused in both fields, the name Microsoft sent is accepted passed\n'

stage 'native resident passkey proof with explicit mediation'
passkey_id=$(local_person b12-passkey passkey.b12@example.invalid)
other_passkey_id=$(local_person b12-other-passkey other.passkey.b12@example.invalid)
mock_person passkey-wrong-target@std.yildiz.edu.tr 'Fizik'
first_passkey_mock=$MOCK_USERNAME
mock_person passkey-right-target@std.yildiz.edu.tr 'Fizik'
second_passkey_mock=$MOCK_USERNAME
kcadm update "realms/$REALM" -s webAuthnPolicyPasswordlessRpId=localhost \
  -s webAuthnPolicyPasswordlessPasskeysEnabled=true -s webAuthnPolicyPasswordlessMediation=conditional \
  -s webAuthnPolicyPasswordlessResidentKey=required -s webAuthnPolicyPasswordlessUserVerificationRequirement=required >/dev/null
jq -n --arg baseUrl "http://localhost:$PORT" --arg realm "$REALM" --arg clientId "$APP" \
  --arg callbackUrl "$BROWSER_REDIRECT" --arg username b12-passkey --arg otherUsername b12-other-passkey \
  --arg password "$LOCAL_PASSWORD" --arg mockUsername "$first_passkey_mock" --arg secondMockUsername "$second_passkey_mock" \
  --arg mockPassword "$MOCK_PASSWORD" \
  '{baseUrl:$baseUrl,realm:$realm,clientId:$clientId,callbackUrl:$callbackUrl,username:$username,
    otherUsername:$otherUsername,password:$password,mockUsername:$mockUsername,
    secondMockUsername:$secondMockUsername,mockPassword:$mockPassword}' >"$STATE_DIR/passkey.json"
chmod 600 "$STATE_DIR/passkey.json"
(
  cd "$REPOSITORY_ROOT/theme"
  B12_PASSKEY_CONFIG="$STATE_DIR/passkey.json" npx --no-install playwright test \
    --config=playwright.integration.config.ts tests/integration/broker-existing-account.spec.ts
)
[[ $(links "$passkey_id") == 1 && $(links "$other_passkey_id") == 0 ]] || fail 'native passkey proof switched the chosen account'
printf '  native resident passkey: wrong target refused, selected target linked passed\n'

stage 'the password page and the forgotten-password page do not depend on the typed address'
kcadm update "realms/$REALM" -s resetPasswordAllowed=true >/dev/null
same_known=$(local_person same-known same.known.b12@example.invalid)
local_person same-other same.other.b12@example.invalid >/dev/null
to_password_page() {
  link_action password --data-urlencode "username=$1"
  [[ $BODY == *'id="kc-form-login"'* ]] || fail "the password page did not open ($(page_summary))"
}
# forgot_password USERNAME: the password page's forgotten-password link, then the username typed there.
# Keycloak then starts a new login, and this harness's YTÜ hint leads that one to its own question page.
forgot_password() {
  local path
  path=$(grep -Eo 'href="[^"]*/login-actions/reset-credentials[^"]*"' <<<"$BODY" | head -n 1 \
    | sed -e 's/^href="//' -e 's/"$//' -e 's/&amp;/\&/g' || true)
  [[ $path == /* ]] || fail 'the password page has no forgotten-password link'
  follow "$JAR" "$BASE_URL$path"
  follow "$JAR" "$(form_action kc-reset-password-form)" --data-urlencode "username=$1"
  on_link_stage question || fail "the forgotten-password page did not end on a new login ($(page_summary))"
}
other_mails=0
for typed in known nobody; do
  mock_person "link-same-$typed@std.yildiz.edu.tr" 'Fizik'
  ytu_login "same-$typed" "$MOCK_USERNAME"
  link_action existing
  # Somebody selected by the passkey step without a credential: the password starts the flow again.
  to_password_page "same.$typed.b12@example.invalid"
  follow "$JAR" "$(form_action kc-form-login)" --data-urlencode username=b12-passkey --data-urlencode authenticatorData=
  follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "username=same.$typed.b12@example.invalid" \
    --data-urlencode "password=$LOCAL_PASSWORD" --data-urlencode credentialId=
  on_link_stage identifier && [[ $BODY == *'role="alert"'* ]] \
    || fail "$typed address: the password did not start again with an error ($(page_summary))"
  # The forgotten-password page has nobody selected yet: whoever is named there gets the mail.
  to_password_page "same.$typed.b12@example.invalid"
  forgot_password same-other
  other_mails=$((other_mails + 1))
  [[ $(mail_count same.other.b12@example.invalid) == "$other_mails" ]] \
    || fail "$typed address: the forgotten-password page did not mail the person named there"
done
# A member who resets the password on the way: the mailed link continues this login and links them.
mock_person link-same-reset@std.yildiz.edu.tr 'Fizik'
ytu_login same-reset "$MOCK_USERNAME"
link_action existing
to_password_page same.known.b12@example.invalid
forgot_password same.known.b12@example.invalid
[[ $(links "$same_known") == 0 ]] || fail 'asking for the reset mail linked the account'
reset_mail=$(curl -fsS "$MAIL_URL/api/v1/messages?limit=200" \
  | jq -r 'first(.messages[]? | select(any(.To[]?; .Address == "same.known.b12@example.invalid")) | .ID) // empty')
reset_link=$(curl -fsS "$MAIL_URL/api/v1/message/$reset_mail" | jq -r '.Text // ""' \
  | grep -Eo 'https?://[^[:space:]]*/login-actions/action-token[^[:space:]]*' | head -n 1 || true)
[[ -n $reset_link ]] || fail 'the reset mail carries no link'
follow "$JAR" "$reset_link"
follow "$JAR" "$(form_action kc-passwd-update-form)" --data-urlencode password-new=harness-reset-password \
  --data-urlencode password-confirm=harness-reset-password
[[ $LANDED == app && $(links "$same_known") == 1 ]] || fail "the reset link did not finish the link ($(page_summary))"
kcadm get "users/$same_known" -r "$REALM" \
  | jq -e '.firstName=="Yeni" and .lastName=="Öğrenci" and .email=="same.known.b12@example.invalid" and .emailVerified==true' >/dev/null \
  || fail 'a link finished by a password reset did not take the Microsoft name, or changed the primary'
printf '  known and unknown address: same restart, same forgotten-password answer; a reset on the way links with the Microsoft name passed\n'
fi

prepare() { local label=$1 user=$2 subject=$3; shift 3; curl -fsS -X POST "$PROBE/$label/prepare?user=$user&subject=$subject$*" >/dev/null; }
wait_state() {
  local label=$1 field=$2 found=''
  for _ in $(seq 1 80); do
    if curl -fsS "$PROBE/$label" | jq -e --arg field "$field" '.[$field]==true' >/dev/null; then found=1; break; fi
    sleep 0.1
  done
  [[ $found == 1 ]] || fail "probe $label did not reach $field"
}
release() { curl -fsS -X POST "$PROBE/$1/release" >/dev/null; }
complete_background() {
  curl -sS -o "$STATE_DIR/$1.body" -w '%{http_code}' -X POST "$PROBE/$1/complete" >"$STATE_DIR/$1.status" &
  PROBE_PID=$!
}
check_managed_entity() {
  stage 'managed callback entity preserves concurrent administrative fields'
  id=$(local_person probe-orm probe.orm.b12@example.invalid)
  prepare orm probe-orm subject-orm '&pause=before'
  complete_background orm; waiter=$PROBE_PID
  wait_state orm waiting
  # Admin REST intentionally ignores notBefore updates; use the same native model methods as
  # administration/account operations, then assert all three committed scalar columns.
  curl -fsS -X POST "$PROBE/orm/admin-fields" >/dev/null
  curl -fsS "$PROBE/orm/admin-fields" >"$STATE_DIR/orm.fields-before.json"
  jq -e 'all(.[]; .==true)' "$STATE_DIR/orm.fields-before.json" >/dev/null \
    || fail 'the concurrent admin fixture did not commit its fields'
  release orm; wait "$waiter"
  [[ $(cat "$STATE_DIR/orm.status") == 200 && $(links "$id") == 1 ]] || fail 'unrelated admin changes rejected the valid proof'
  curl -fsS "$PROBE/orm/admin-fields" >"$STATE_DIR/orm.fields-after.json"
  jq -e 'all(.[]; .==true)' "$STATE_DIR/orm.fields-after.json" >/dev/null \
    || fail 'trusted-name ORM flush overwrote concurrent admin fields'
  printf '  managed callback entity: concurrent verification/username/notBefore preserved passed\n'
}
if [[ ${B12_ORM_ONLY:-0} == 1 ]]; then check_managed_entity; B12_HARNESS_COMPLETE=1; exit; fi

stage 'callback stale primary, disabled, factor and fixed TTL rollback'
for scenario in primary disabled factor rotate remove ttl flow override; do
  id=$(local_person "probe-$scenario" "probe.$scenario.b12@example.invalid")
  if [[ $scenario == rotate || $scenario == remove ]]; then curl -fsS -X POST "$PROBE/$scenario/factor?user=probe-$scenario" >/dev/null; fi
  if [[ $scenario == ttl ]]; then ttl='&ttl=2'; else ttl=''; fi
  # The full operator reconciliation can outlive the default fixture-only 20s barrier on CI.
  # Only this case waits up to 90s; its unchanged proof deadline is 120s and must still be live.
  if [[ $scenario == flow ]]; then barrier='&barrierSeconds=90'; else barrier=''; fi
  prepare "$scenario" "probe-$scenario" "subject-$scenario" "&pause=before$ttl$barrier"
  complete_background "$scenario"; waiter=$PROBE_PID
  wait_state "$scenario" waiting
  case $scenario in
    primary) kcadm update "users/$id" -r "$REALM" -s email=changed.b12@example.invalid >/dev/null ;;
    disabled) kcadm update "users/$id" -r "$REALM" -s enabled=false >/dev/null ;;
    factor) curl -fsS -X POST "$PROBE/$scenario/factor?user=probe-$scenario" >/dev/null ;;
    rotate) curl -fsS -X POST "$PROBE/$scenario/factor?user=probe-$scenario&rotate=true" >/dev/null ;;
    remove) curl -fsS -X POST "$PROBE/$scenario/factor?user=probe-$scenario&remove=true" >/dev/null ;;
    ttl) sleep 3 ;;
    flow)
      operator_started=$SECONDS
      reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EXISTING_ACCOUNT_PROMPT=off >/dev/null
      printf '  pending callback operator OFF: %ss elapsed\n' "$((SECONDS - operator_started))"
      curl -fsS "$PROBE/$scenario" | jq -e '.proofLive == true and .barrierTimedOut == false' >/dev/null \
        || fail 'flow callback fixture exhausted its barrier or proof deadline before release'
      ;;
    override) kcadm update identity-provider/instances/OBS -r "$REALM" -s 'firstBrokerLoginFlowAlias=first broker login' >/dev/null ;;
  esac
  release "$scenario"; wait "$waiter"
  callback_status=$(cat "$STATE_DIR/$scenario.status")
  if [[ $callback_status != 409 ]]; then
    callback_shape=$(curl -fsS "$PROBE/$scenario" | jq -c '{barrierTimedOut,proofLive}' || true)
    fail "$scenario callback did not return the fixed refusal (HTTP$callback_status; fixture=${callback_shape:-unavailable})"
  fi
  [[ $(links "$id") == 0 ]] || fail "$scenario callback committed a refused link"
  if [[ $scenario == flow ]]; then
    printf '  pending callback operator OFF: HTTP409, fixture timeout=false, committed links=0\n'
  fi
  if [[ $scenario == primary ]]; then
    kcadm update "users/$id" -r "$REALM" -s email=probe.primary.b12@example.invalid >/dev/null
    replay_status=$(curl -sS -o "$STATE_DIR/replay.body" -w '%{http_code}' -X POST "$PROBE/$scenario/complete")
    [[ $replay_status == 409 && $(links "$id") == 0 ]] || fail 'restoring primary replayed a consumed proof'
  fi
  if [[ $scenario == flow ]]; then reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EXISTING_ACCOUNT_PROMPT=on >/dev/null; fi
  if [[ $scenario == override ]]; then kcadm update identity-provider/instances/OBS -r "$REALM" -s firstBrokerLoginFlowAlias= >/dev/null; fi
done
id=$(local_person probe-prepare-ttl prepare.ttl.b12@example.invalid)
prepare prepare-ttl probe-prepare-ttl subject-prepare-ttl '&pause=guard&ttl=2'
complete_background prepare-ttl; waiter=$PROBE_PID
wait_state prepare-ttl guarded
sleep 3
release prepare-ttl; wait "$waiter"
[[ $(cat "$STATE_DIR/prepare-ttl.status") == 500 ]] || fail 'pre-commit TTL did not veto transaction preparation'
[[ $(links "$id") == 0 ]] || fail 'TTL expired after hook but before JPA commit was accepted'
printf '  actual callback transactions: primary/disabled/factor/rotation/operator off/override/TTL rollback passed\n'

check_managed_entity

stage 'post-snapshot OTP insert, update and delete stay bounded'
for mutation in add rotate remove; do
  id=$(local_person "hold-$mutation" "hold.$mutation.b12@example.invalid")
  if [[ $mutation != add ]]; then curl -fsS -X POST "$PROBE/hold-$mutation/factor?user=hold-$mutation" >/dev/null; fi
  prepare "hold-$mutation" "hold-$mutation" "subject-hold-$mutation" '&pause=guard'
  complete_background "hold-$mutation"; waiter=$PROBE_PID
  wait_state "hold-$mutation" guarded
  option=''
  [[ $mutation != add ]] && option="&$mutation=true"
  locked_status=$(curl -sS -o "$STATE_DIR/hold-$mutation.factor" -w '%{http_code}' -X POST \
    "$PROBE/hold-$mutation/factor?user=hold-$mutation&bounded=true$option")
  [[ $locked_status == 500 ]] || fail "post-snapshot OTP $mutation bypassed the row locks"
  release "hold-$mutation"; wait "$waiter"
  [[ $(cat "$STATE_DIR/hold-$mutation.status") == 200 && $(links "$id") == 1 ]] || fail 'a blocked OTP mutation broke the valid callback'
  curl -fsS -X POST "$PROBE/hold-$mutation/factor?user=hold-$mutation$option" >/dev/null
done
printf '  post-snapshot OTP insert/update/delete: lock timeout, no deadlock, retry after commit passed\n'

stage 'same subject across proof and native callbacks'
a=$(local_person race-proof race.proof.b12@example.invalid)
b=$(local_person race-native race.native.b12@example.invalid)
prepare race-a race-proof shared-subject '&pause=guard'
prepare race-b race-native shared-subject '&pause=insert&native=true'
complete_background race-a; first=$PROBE_PID
wait_state race-a guarded
complete_background race-b; second=$PROBE_PID
wait_state race-b inserted
release race-b; wait "$second"
[[ $(cat "$STATE_DIR/race-b.status") == 409 ]] || fail 'busy subject did not fail closed immediately'
release race-a; wait "$first"
[[ $(links "$a") == 1 && $(links "$b") == 0 ]] || fail 'same Microsoft subject was linked to two targets'
printf '  proof/native subject race: one committed owner, busy callback rolled back passed\n'

stage 'rollback removes only the new steps'
reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EXISTING_ACCOUNT_PROMPT=off >/dev/null
reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EXISTING_ACCOUNT_PROMPT=off >/dev/null
B12_HARNESS_COMPLETE=1
printf 'existing-account-link: all checks passed\n'
