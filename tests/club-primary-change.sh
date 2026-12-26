#!/usr/bin/env bash
# Real-Keycloak contract for the step that moves a Primary e-mail off the club's domain (ADR-0100's
# addendum of 2026-12-03, decision 7): the SPI's required action sky-club-primary and
# the reconciler's switch (config/reconcile-account-center.sh, KEYCLOAK_CLUB_PRIMARY_CHANGE, the
# operator step KEYCLOAK_RECONCILE_ONLY=club-primary). Stand-alone like tests/ytu-first-login.sh: the
# stock Keycloak image this repository builds on (the Dockerfile's KEYCLOAK_IMAGE) in dev mode with
# docker run --rm and no volume, this repository's SPI jar in /opt/keycloak/providers and config/
# mounted read-only. No SKY LAB theme runs here: the page is the SPI's fallback template, driven with
# curl. Keycloak's own SMTP sender delivers the code to Mailpit (SkyNotify is off).
#
# The SPI jar: CLUB_PRIMARY_SPI_JAR names one already built (mvn -f spi/pom.xml package); without it
# the jar is built from spi/ in the Dockerfile's Maven image (tests skipped: the image build runs them).
#
# What it proves:
#   - keep registers nothing, and a person whose Primary e-mail is on the club's domain signs in
#     without a page; an unknown flag stops the run;
#   - on, under an identity with exactly the reconciler's realm-management roles, registers and enables
#     the action (defaultAction false) and puts it before every other required action; a second on
#     changes nothing; moved behind another, keep warns and on puts it first again;
#   - an SSO sign-in (the session cookie of a sign-in from before on, no password) meets the page too;
#   - a person with a club-domain Primary e-mail sees the page after the password, before a required
#     action the person already had (Keycloak's CONFIGURE_TOTP); the page never shows the club address,
#     offers the School e-mail of the Verified YTÜ account in a form of its own (Enter in the address
#     field sends the code, Enter in the code field verifies it), has no skip, and a POST of "skip", of no
#     choice or of Keycloak's cancel-aia shows it again with the Primary e-mail unchanged; choosing the
#     School e-mail makes it the verified Primary e-mail (an UPDATE_EMAIL event, the step's
#     sky_club_primary=school event), the next page is the TOTP set-up, and the next sign-in has no
#     page;
#   - a proven Personal e-mail is offered and chosen the same way; a School e-mail without the YTÜ link
#     is not offered;
#   - a person with nothing to offer types an address: a club address is refused (email_club_domain) and
#     not shown back; a code goes to a new address, and the right code proves it as the Personal e-mail
#     and makes it the Primary e-mail, the application gets its code, and the next sign-in has no page;
#   - a person whose Primary e-mail is not on the club's domain never sees the page;
#   - off disables the action and a club-domain Primary e-mail signs in without a page again (the
#     rollback); keep leaves it off.
# Wrong and expired codes, budgets, a chosen address another account took meanwhile and the trigger
# itself are unit tests (ClubPrimaryChangeTest, PersonalEmailOfferTest); the SKY LAB theme's page is
# theme/src/login/ClubPrimary.test.tsx and the visual baselines.
# Requirements on the host: docker, jq, curl. CLUB_PRIMARY_TEST_PORT (default 18111),
# CLUB_PRIMARY_TEST_MAIL_PORT (default 18112), CLUB_PRIMARY_TEST_CONTAINER (default
# club-primary-test-<pid>), CLUB_PRIMARY_TEST_MEMORY (default 2g).
# shellcheck disable=SC2016  # jq programs name jq variables
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=kcadm-jvm.sh
source "$SCRIPT_DIR/kcadm-jvm.sh"
# shellcheck source=kcadm-rest.sh
source "$SCRIPT_DIR/kcadm-rest.sh"
REPOSITORY_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
IMAGE=$(sed -n 's/^ARG KEYCLOAK_IMAGE=//p' "$REPOSITORY_ROOT/Dockerfile")
MAVEN_IMAGE=$(sed -n 's/^FROM \(maven:[^ ]*\) AS providers$/\1/p' "$REPOSITORY_ROOT/Dockerfile")
# The same digest-pinned mail sink as the integration harness.
MAILPIT_IMAGE=$(sed -n 's/^ *image: \(ghcr\.io\/axllent\/mailpit:[^ ]*\)$/\1/p' "$SCRIPT_DIR/docker-compose.integration.yml")
PORT=${CLUB_PRIMARY_TEST_PORT:-18111}
MAIL_PORT=${CLUB_PRIMARY_TEST_MAIL_PORT:-18112}
BASE_URL="http://127.0.0.1:$PORT"
MAIL_URL="http://127.0.0.1:$MAIL_PORT"
CONTAINER=${CLUB_PRIMARY_TEST_CONTAINER:-club-primary-test-$$}
MAIL_CONTAINER="$CONTAINER-mail"
NETWORK="$CONTAINER-net"
MEMORY=${CLUB_PRIMARY_TEST_MEMORY:-2g}
STATE_DIR=$(mktemp -d)
ADMIN_PASSWORD=harness-admin-password
OPERATOR_PASSWORD=harness-scoped-operator-password
PASSWORD=harness-person-password
ADMIN_CONFIG=/tmp/harness-admin-kcadm.config
SCOPED_CONFIG=/tmp/harness-scoped-kcadm.config
JACKSON_GLOB='/opt/keycloak/lib/lib/main/com.fasterxml.jackson.core.jackson-*.jar'
REALM=e-skylab
APP=club-primary-app
APP_REDIRECT=http://127.0.0.1:9/club-primary-callback
ACTION=sky-club-primary
FORM=kc-club-primary-form
VERIFIED_AT='2026-09-21T14:13:20Z'
CURRENT_STAGE=startup
STATUS=''
LOCATION=''
BODY=''
LANDED=''
JAR=''

fail() {
  printf 'club-primary-change failure during %s: %s\n' "$CURRENT_STAGE" "$1" >&2
  exit 1
}
cleanup() {
  kcadm_rest_cleanup
  docker rm -fv "$CONTAINER" "$MAIL_CONTAINER" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
  rm -rf "$STATE_DIR"
}
trap 'status=$?; trap - EXIT; cleanup; exit "$status"' EXIT
on_error() {
  local status=$?
  printf 'club-primary-change command failed during %s (line %s)\n' "$CURRENT_STAGE" "$1" >&2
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
  kcadm_call "$CONTAINER" "$command" --config "$ADMIN_CONFIG" "$@" \
    2> >(grep -v -e '^Created new ' -e '^$' >&2 || true)
}

# sessions_login: fresh kcadm sessions (the administrator, and the scoped operator once it exists).
# A dev-mode session can expire within a run; every stage starts with new ones.
SCOPED_READY=''
sessions_login() {
  docker exec "$CONTAINER" /opt/keycloak/bin/kcadm.sh config credentials --config "$ADMIN_CONFIG" \
    --server http://localhost:8080 --realm master --user admin --password "$ADMIN_PASSWORD" >/dev/null 2>&1 \
    || fail 'kcadm login failed'
  [[ -n $SCOPED_READY ]] || return 0
  docker exec "$CONTAINER" /opt/keycloak/bin/kcadm.sh config credentials --config "$SCOPED_CONFIG" \
    --server http://localhost:8080 --realm "$REALM" --user cp-scoped-operator --password "$OPERATOR_PASSWORD" >/dev/null 2>&1 \
    || fail 'the scoped operator could not log in'
}

stage() {
  CURRENT_STAGE=$1
  sessions_login
}

# reconcile WANTED_STATUS [ENV=VALUE ...]: the reconciler's club-primary step inside the container
# with the scoped operator's kcadm session, as an operator runs it; prints its output.
reconcile() {
  local wanted=$1 output status=0 assignment
  shift
  local environment=(-e KEYCLOAK_ADMIN_URL=http://localhost:8080 -e "KEYCLOAK_REALM=$REALM"
    -e KEYCLOAK_RECONCILE_ONLY=club-primary -e "KEYCLOAK_RECONCILE_KCADM_CONFIG=$SCOPED_CONFIG")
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

expect_line() {
  grep -Fxq -- "$2" <<<"$1" || { printf '%s\n' "$1" >&2; fail "$3: $2"; }
}

# Every [reconcile] line of a run that must change nothing says unchanged.
expect_quiet() {
  if grep -E '^\[reconcile\] ' <<<"$1" | grep -v 'unchanged' >/dev/null; then
    printf '%s\n' "$1" >&2
    fail "$2"
  fi
}

# action_state: "enabled,defaultAction" of the realm's sky-club-primary, empty when not registered.
action_state() {
  kcadm get authentication/required-actions -r "$REALM" -c \
    | jq -r --arg a "$ACTION" '.[] | select(.alias == $a) | "\(.enabled),\(.defaultAction)"'
}

# runs_first: true when sky-club-primary has a lower priority than every other required action.
runs_first() {
  kcadm get authentication/required-actions -r "$REALM" -c \
    | jq -e --arg a "$ACTION" '(map(select(.alias == $a))[0].priority) as $mine
      | $mine != null and all(.[] | select(.alias != $a); .priority > $mine)' >/dev/null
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

# follow JAR URL [curl arguments...]: the request, then every redirect inside Keycloak by hand until
# a page (LANDED=page) or the application (LANDED=app).
follow() {
  local jar=$1 url=$2 hops=0
  shift 2
  request "$jar" "$url" "$@"
  while [[ $STATUS == 30[1237] ]]; do
    if [[ $LOCATION == "$APP_REDIRECT"* ]]; then
      [[ $LOCATION == *'code='* ]] || fail "the application was sent back without a code: ${LOCATION%%\?*}?…"
      LANDED=app
      return 0
    fi
    [[ $LOCATION == http* ]] || LOCATION="$BASE_URL$LOCATION"
    request "$jar" "$LOCATION"
    hops=$((hops + 1))
    ((hops < 25)) || fail 'too many redirects'
  done
  [[ $STATUS == 200 ]] || { printf '%s\n' "$BODY" | head -c 2000 >&2; fail "unexpected HTTP $STATUS"; }
  LANDED=page
}

# The action of the page's form whose id is $1.
form_action() {
  local action
  action=$(tr '\n' ' ' <<<"$BODY" | grep -Eo "<form[^>]*id=\"$1\"[^>]*>" | grep -Eo 'action="[^"]*"' | head -n 1 \
    | sed -e 's/^action="//' -e 's/"$//' -e 's/&amp;/\&/g')
  [[ -n $action ]] || { printf '%s\n' "$BODY" | head -c 3000 >&2; fail "the page has no form #$1"; }
  printf '%s\n' "$action"
}

auth_url() {
  printf '%s/realms/%s/protocol/openid-connect/auth?client_id=%s&response_type=code&scope=openid&redirect_uri=%s&state=s%s\n' \
    "$BASE_URL" "$REALM" "$APP" "$(jq -rn --arg u "$APP_REDIRECT" '$u | @uri')" "$RANDOM"
}

# sign_in LABEL USERNAME: a fresh browser (JAR) through the password form; LANDED says where it went.
sign_in() {
  JAR="$STATE_DIR/$1.cookies"
  rm -f "$JAR"
  follow "$JAR" "$(auth_url)"
  [[ $LANDED == page ]] || fail "$1: no login page"
  follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "username=$2" \
    --data-urlencode "password=$PASSWORD" --data-urlencode credentialId=
}

# The value of the first submit button of the page's form whose id is $1: what Enter in one of the
# form's fields submits (HTML's implicit submission).
first_button_value() {
  tr '\n' ' ' <<<"$BODY" | sed -n "s/.*<form[^>]*id=\"$1\"//p" | sed 's#</form>.*##' \
    | grep -Eo '<button[^>]*type="submit"[^>]*>' | head -n 1 | grep -Eo 'value="[^"]*"' \
    | sed -e 's/^value="//' -e 's/"$//' || true
}

on_step() {
  [[ $LANDED == page ]] && grep -q "id=\"$FORM\"" <<<"$BODY"
}

# The page in one line, for failure messages: its title or first heading.
page_summary() {
  tr '\n' ' ' <<<"$BODY" | grep -Eo '<title>[^<]*</title>|<h1[^>]*>[^<]*' | head -n 2 | sed -e 's/<[^>]*>//g' | paste -sd'|' - || true
}

# post_step [curl --data-urlencode arguments...]: one POST to the page's form.
post_step() {
  follow "$JAR" "$(form_action "$FORM")" "$@"
}

# expect_step LABEL: the page is the step's, and nothing on it names a club address.
expect_step() {
  on_step || fail "$1: not the step's page (landed=$LANDED, $(page_summary))"
  if grep -Eiq '[a-z0-9._+-]+@([a-z0-9-]+\.)*yildizskylab\.com' <<<"$BODY"; then
    fail "$1: the page shows a club address"
  fi
}

person() { # person USERNAME EMAIL [attribute=value ...] -> id; an account with a password
  local username=$1 email=$2 attribute id
  shift 2
  local arguments=(-s "username=$username" -s enabled=true -s firstName=Kulup -s lastName=Kisi
    -s "email=$email" -s emailVerified=true)
  for attribute in "$@"; do
    arguments+=(-s "attributes.${attribute%%=*}=[\"${attribute#*=}\"]")
  done
  id=$(kcadm create users -r "$REALM" -i "${arguments[@]}")
  kcadm set-password -r "$REALM" --userid "$id" --new-password "$PASSWORD" --temporary=false >/dev/null
  printf '%s\n' "$id"
}

user_json() {
  kcadm get "users/$1" -r "$REALM" -c
}

step_events() { # step_events USER_ID WHAT: the step's CUSTOM_REQUIRED_ACTION events with that detail
  kcadm get events -r "$REALM" -q type=CUSTOM_REQUIRED_ACTION -q "user=$1" -c \
    | jq --arg what "$2" '[.[] | select(.details.sky_club_primary == $what)] | length'
}

# mail_code ADDRESS: the six-digit code of the newest mail to the address.
mail_code() {
  local id message code
  for _ in $(seq 1 30); do
    id=$(curl -fsS "$MAIL_URL/api/v1/messages?limit=200" \
      | jq -r --arg to "$1" 'first(.messages[]? | select(any(.To[]?; .Address == $to)) | .ID) // empty')
    [[ -n $id ]] && break
    sleep 1
  done
  [[ -n $id ]] || fail "no code reached $1"
  message=$(curl -fsS "$MAIL_URL/api/v1/message/$id")
  code=$(jq -r '.Text // "" | split("\n")[] | select(test("^\\s*[0-9]{6}\\s*$")) | gsub("\\s"; "")' <<<"$message" | head -n 1)
  [[ $code =~ ^[0-9]{6}$ ]] || fail 'the code mail carries no six-digit code'
  printf '%s\n' "$code"
}

mailed_to_club() { # how many mails went to a club address
  curl -fsS "$MAIL_URL/api/v1/messages?limit=200" \
    | jq '[.messages[]? | select(any(.To[]?; (.Address | ascii_downcase | endswith("yildizskylab.com"))))] | length'
}

# ---------------------------------------------------------------------------------------------------
CURRENT_STAGE='SPI jar'
[[ -n $IMAGE ]] || fail 'Dockerfile has no ARG KEYCLOAK_IMAGE'
command -v jq >/dev/null || fail 'jq is required'
SPI_JAR=${CLUB_PRIMARY_SPI_JAR:-}
if [[ -z $SPI_JAR ]]; then
  [[ -n $MAVEN_IMAGE ]] || fail 'Dockerfile has no Maven providers stage'
  mkdir -p "$STATE_DIR/spi"
  docker run --rm -v "$REPOSITORY_ROOT/spi:/src:ro" -v "$STATE_DIR/spi:/out" "$MAVEN_IMAGE" \
    sh -ec 'cp -R /src /build && cd /build && mvn --batch-mode --no-transfer-progress -q -DskipTests package && cp target/e-skylab-spi-*.jar /out/' >&2
  SPI_JAR=$(find "$STATE_DIR/spi" -name 'e-skylab-spi-*.jar' | head -n 1)
fi
[[ -f $SPI_JAR ]] || fail "no SPI jar at ${SPI_JAR:-(unset)}"
SPI_JAR=$(cd -- "$(dirname -- "$SPI_JAR")" && pwd)/$(basename -- "$SPI_JAR")
unzip -l "$SPI_JAR" | grep -q 'com/skylab/account/ClubPrimaryChange.class' \
  || fail "the SPI jar does not hold the $ACTION required action"

# ---------------------------------------------------------------------------------------------------
CURRENT_STAGE='Keycloak start'
[[ -n $MAILPIT_IMAGE ]] || fail 'tests/docker-compose.integration.yml has no Mailpit image'
docker network create "$NETWORK" >/dev/null
docker run --rm -d --name "$MAIL_CONTAINER" --network "$NETWORK" --memory 256m --tmpfs /tmp:rw,size=64m,mode=1777 \
  -p "127.0.0.1:$MAIL_PORT:8025" "$MAILPIT_IMAGE" >/dev/null
docker run --rm -d --name "$CONTAINER" --network "$NETWORK" --memory "$MEMORY" \
  --tmpfs /opt/keycloak/data:rw,size=512m,mode=1777 -p "127.0.0.1:$PORT:8080" \
  -e KC_OPTS="$KCADM_JVM_STANDALONE_OPTS" \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PASSWORD" \
  -v "$SPI_JAR:/opt/keycloak/providers/e-skylab-spi.jar:ro" \
  -v "$REPOSITORY_ROOT/config:/opt/keycloak/sky-config:ro" \
  "$IMAGE" start-dev >/dev/null
for _ in $(seq 1 120); do
  curl -fsS "$BASE_URL/realms/master" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "$BASE_URL/realms/master" >/dev/null || { docker logs "$CONTAINER" 2>&1 | tail -n 40 >&2; fail "Keycloak did not start ($IMAGE)"; }
sessions_login
kcadm_jvm_dump "$CONTAINER" "$ADMIN_CONFIG"
kcadm_resident_start "$CONTAINER"
printf '    stock Keycloak in dev mode with the SPI jar (%s)\n' "$(basename -- "$SPI_JAR")"

# ---------------------------------------------------------------------------------------------------
stage 'e-skylab fixture'
kcadm create realms -s "realm=$REALM" -s enabled=true -s loginWithEmailAllowed=true -s duplicateEmailsAllowed=false \
  -s eventsEnabled=true -s registrationAllowed=false >/dev/null
# The production User Profile (schoolEmail, personalEmail, clubEmail and their permissions).
docker exec "$CONTAINER" bash -c 'jars=('"$JACKSON_GLOB"'); IFS=:; mkdir -p /tmp/rj
  java -m jdk.compiler/com.sun.tools.javac.Main -d /tmp/rj -cp "${jars[*]}" /opt/keycloak/sky-config/ReconcileJson.java' >/dev/null
desired=$(kcadm get users/profile -r "$REALM" | docker exec -i "$CONTAINER" bash -c 'jars=('"$JACKSON_GLOB"'); IFS=:
  java -cp "/tmp/rj:${jars[*]}" ReconcileJson user-profile /opt/keycloak/sky-config/account-center-user-profile.json; [ $? = 3 ]')
kcadm update users/profile -r "$REALM" -n -f - <<<"$desired" >/dev/null
# Keycloak's own SMTP sender delivers to Mailpit.
kcadm update "realms/$REALM" -s "smtpServer.host=$MAIL_CONTAINER" -s smtpServer.port=1025 \
  -s smtpServer.from=keycloak@example.invalid >/dev/null
kcadm create clients -r "$REALM" -s "clientId=$APP" -s publicClient=true -s standardFlowEnabled=true \
  -s directAccessGrantsEnabled=false -s "redirectUris=[\"$APP_REDIRECT\"]" >/dev/null
# YTÜ's identity provider, only so that a School e-mail can stand on a Verified YTÜ account.
kcadm create identity-provider/instances -r "$REALM" -s alias=OBS -s providerId=oidc -s enabled=true \
  -s config.clientId=harness-ytu -s config.clientSecret=harness-not-a-secret \
  -s config.authorizationUrl=http://127.0.0.1:9/authorize -s config.tokenUrl=http://127.0.0.1:9/token >/dev/null
# An identity with exactly the reconciler's realm-management roles (config/bootstrap-reconciler.sh).
operator_id=$(kcadm create users -r "$REALM" -i -s username=cp-scoped-operator -s enabled=true \
  -s firstName=Scoped -s lastName=Operator -s email=cp-scoped-operator@example.invalid -s emailVerified=true)
kcadm set-password -r "$REALM" --userid "$operator_id" --new-password "$OPERATOR_PASSWORD" --temporary=false >/dev/null
kcadm add-roles -r "$REALM" --uid "$operator_id" --cclientid realm-management \
  --rolename manage-clients --rolename view-clients --rolename manage-realm --rolename view-realm >/dev/null
SCOPED_READY=1
sessions_login
printf '    e-skylab with the production User Profile, OBS, Mailpit, a scoped operator\n'

# ---------------------------------------------------------------------------------------------------
stage 'keep changes nothing'
keep_person=$(person cp-keep cp.keep@yildizskylab.com)
output=$(reconcile 0)
expect_line "$output" '[reconcile] club-domain Primary e-mail required action: unchanged (not registered; KEYCLOAK_CLUB_PRIMARY_CHANGE=on registers and enables it)' \
  'keep did not report the unregistered action'
[[ -z $(action_state) ]] || fail 'keep registered the action'
sign_in keep cp-keep
[[ $LANDED == app ]] || fail "with keep a club-domain Primary e-mail did not reach the application ($(page_summary))"
reconcile 1 KEYCLOAK_CLUB_PRIMARY_CHANGE=maybe >/dev/null
printf '    keep registers nothing, no page; an unknown flag stops the run\n'

# ---------------------------------------------------------------------------------------------------
stage 'on: registered, enabled, first'
output=$(reconcile 0 KEYCLOAK_CLUB_PRIMARY_CHANGE=on)
expect_line "$output" '[reconcile] club-domain Primary e-mail required action: updated (registered and enabled)' 'on did not register the action'
grep -Eq '^\[reconcile\] club-domain Primary e-mail required action order: (unchanged|updated) \(priority (-> )?-?[0-9]+, before every other required action\)$' <<<"$output" \
  || { printf '%s\n' "$output" >&2; fail 'on did not report the order'; }
[[ $(action_state) == true,false ]] || fail "the action is '$(action_state)' after on"
runs_first || fail 'the action does not run before every other required action'
output=$(reconcile 0 KEYCLOAK_CLUB_PRIMARY_CHANGE=on)
expect_quiet "$output" 'a second on changed something'
expect_line "$output" '[reconcile] club-domain Primary e-mail required action: unchanged (enabled)' 'a second on did not report the action'
kcadm update "authentication/required-actions/$ACTION" -r "$REALM" -s priority=5000 >/dev/null
output=$(reconcile 0)
grep -Fq "[reconcile] WARNING: the club-domain Primary e-mail step does not run first (priority 5000" <<<"$output" \
  || { printf '%s\n' "$output" >&2; fail 'keep did not warn about the order'; }
runs_first && fail 'keep moved the action'
output=$(reconcile 0 KEYCLOAK_CLUB_PRIMARY_CHANGE=on)
grep -Eq '^\[reconcile\] club-domain Primary e-mail required action order: updated \(priority -> -?[0-9]+, before every other required action\)$' <<<"$output" \
  || { printf '%s\n' "$output" >&2; fail 'on did not put the action first again'; }
runs_first || fail 'on did not put the action first again'
output=$(reconcile 0)
expect_quiet "$output" 'keep after on changed something'
printf '    on registers and enables it first (reconciler identity); second runs change nothing; moved, keep warns and on repairs\n'

# ---------------------------------------------------------------------------------------------------
stage 'an SSO sign-in without a password'
# The browser of the keep stage still holds its session cookie: the application's next sign-in is
# Keycloak's cookie authenticator alone, and the step comes all the same.
JAR="$STATE_DIR/keep.cookies"
follow "$JAR" "$(auth_url)"
expect_step 'an SSO sign-in'
user_json "$keep_person" | jq -e '.email == "cp.keep@yildizskylab.com"' >/dev/null || fail 'the SSO sign-in changed the Primary e-mail'
printf '    an SSO sign-in (session cookie, no password) meets the page\n'

# ---------------------------------------------------------------------------------------------------
stage 'School e-mail: before every other required action, no skip'
school_person=$(person cp-okul cp.okul@yildizskylab.com schoolEmail=CP.Okul@STD.Yildiz.edu.tr)
kcadm create "users/$school_person/federated-identity/OBS" -r "$REALM" \
  -b "{\"identityProvider\":\"OBS\",\"userId\":\"ms-$school_person\",\"userName\":\"cp.okul@std.yildiz.edu.tr\"}" >/dev/null
# A required action the person already has: the step comes before it.
kcadm update "users/$school_person" -r "$REALM" -s 'requiredActions=["CONFIGURE_TOTP"]' >/dev/null
sign_in school cp-okul
expect_step 'after the password'
grep -q 'name="sky-club-primary-action" value="school"' <<<"$BODY" || fail 'the School e-mail is not offered'
grep -q 'cp.okul@std.yildiz.edu.tr' <<<"$BODY" || fail 'the page does not name the School e-mail'
if grep -q 'value="personal"' <<<"$BODY"; then fail 'a Personal e-mail the person does not have is offered'; fi
if grep -Eq 'value="skip"|name="cancel-aia"' <<<"$BODY"; then fail 'the page offers a skip'; fi
grep -q 'id="kc-club-primary-choices-form"' <<<"$BODY" || fail 'the choices are not a form of their own'
[[ $(first_button_value "$FORM") == send ]] \
  || fail "Enter in the address field would submit '$(first_button_value "$FORM")', not send"
post_step --data-urlencode sky-club-primary-action=skip
expect_step 'a POST of skip'
post_step --data-urlencode address=
expect_step 'a POST of no choice'
post_step --data-urlencode cancel-aia=true
expect_step "a POST of Keycloak's cancel-aia"
json_after_skips=$(user_json "$school_person")
jq -e '.email == "cp.okul@yildizskylab.com"' <<<"$json_after_skips" >/dev/null || fail 'a skip attempt changed the Primary e-mail'
post_step --data-urlencode sky-club-primary-action=school
[[ $LANDED == page ]] && grep -q 'id="kc-totp-settings-form"' <<<"$BODY" \
  || fail "the person's own required action did not come after the step ($(page_summary))"
user_json "$school_person" | jq -e '.email == "cp.okul@std.yildiz.edu.tr" and .emailVerified == true' >/dev/null \
  || fail "the School e-mail is not the verified Primary e-mail: $(user_json "$school_person" | jq -c '{email, emailVerified}')"
kcadm get events -r "$REALM" -q type=UPDATE_EMAIL -q "user=$school_person" -c \
  | jq -e 'length == 1 and .[0].details.updated_email == "cp.okul@std.yildiz.edu.tr" and .[0].details.custom_required_action == "sky-club-primary"' >/dev/null \
  || fail 'no UPDATE_EMAIL event of the step'
[[ $(step_events "$school_person" school) -ge 1 ]] || fail 'no sky_club_primary=school event'
kcadm update "users/$school_person" -r "$REALM" -s 'requiredActions=[]' >/dev/null
sign_in school-again cp.okul@std.yildiz.edu.tr
[[ $LANDED == app ]] || fail "the next sign-in still has a page ($(page_summary))"
printf '    the page before CONFIGURE_TOTP, no club address, choices in their own form (Enter sends the code), no skip (skip, empty, cancel-aia); School e-mail chosen; next sign-in has no page\n'

# ---------------------------------------------------------------------------------------------------
stage 'proven Personal e-mail'
personal_person=$(person cp-kisisel cp.kisisel@yildizskylab.com personalEmail=cp.kisisel@example.org \
  "personalEmailVerifiedAt=$VERIFIED_AT" schoolEmail=cp.bagsiz@std.yildiz.edu.tr)
sign_in personal cp-kisisel
expect_step 'a proven Personal e-mail'
grep -q 'name="sky-club-primary-action" value="personal"' <<<"$BODY" || fail 'the proven Personal e-mail is not offered'
if grep -q 'value="school"' <<<"$BODY"; then fail 'a School e-mail without the YTÜ link is offered'; fi
post_step --data-urlencode sky-club-primary-action=personal
[[ $LANDED == app ]] || fail "choosing the Personal e-mail did not reach the application ($(page_summary))"
user_json "$personal_person" | jq -e '.email == "cp.kisisel@example.org" and .emailVerified == true' >/dev/null \
  || fail 'the Personal e-mail is not the verified Primary e-mail'
sign_in personal-again cp-kisisel
[[ $LANDED == app ]] || fail "the next sign-in still has a page ($(page_summary))"
printf '    proven Personal e-mail offered and chosen; a School e-mail without the YTÜ link is not offered\n'

# ---------------------------------------------------------------------------------------------------
stage 'a new Personal e-mail with a code'
new_person=$(person cp-yeni cp.yeni@yildizskylab.com)
sign_in new cp-yeni
expect_step 'nothing to offer'
if grep -Eq 'value="(school|personal)"' <<<"$BODY"; then fail 'an address is offered to a person with none'; fi
grep -q 'name="address"' <<<"$BODY" || fail 'the page has no address field'
post_step --data-urlencode sky-club-primary-action=send --data-urlencode address=cp.baska@yildizskylab.com
expect_step 'a club address typed'
grep -q 'data-sky-club-primary-error="email_club_domain"' <<<"$BODY" || fail 'a club address was not refused'
post_step --data-urlencode sky-club-primary-action=send --data-urlencode address=CP.Yeni@Example.ORG
expect_step 'the code stage'
grep -q 'name="code"' <<<"$BODY" || fail 'no code stage after Kod gönder'
[[ $(first_button_value "$FORM") == verify ]] \
  || fail "Enter in the code field would submit '$(first_button_value "$FORM")', not verify"
user_json "$new_person" | jq -e '.email == "cp.yeni@yildizskylab.com" and ((.attributes.personalEmail // []) == [])' >/dev/null \
  || fail 'something was written before the code'
code=$(mail_code cp.yeni@example.org)
post_step --data-urlencode sky-club-primary-action=verify --data-urlencode "code=$code"
[[ $LANDED == app ]] || fail "the right code did not reach the application ($(page_summary))"
user_json "$new_person" | jq -e '.email == "cp.yeni@example.org" and .emailVerified == true
  and .attributes.personalEmail == ["cp.yeni@example.org"] and ((.attributes.personalEmailVerifiedAt // []) | length == 1)' >/dev/null \
  || fail "the new address is not the proven Personal and Primary e-mail: $(user_json "$new_person" | jq -c '{email, emailVerified, attributes}')"
[[ $(step_events "$new_person" added) -ge 1 ]] || fail 'no sky_club_primary=added event'
[[ $(step_events "$new_person" code_sent) == 1 ]] || fail 'no sky_club_primary=code_sent event'
[[ $(mailed_to_club) == 0 ]] || fail 'a mail of this run went to a club address'
sign_in new-again cp-yeni
[[ $LANDED == app ]] || fail "the next sign-in still has a page ($(page_summary))"
printf '    a club address refused and not shown back; a new address proven with the code becomes the Primary e-mail\n'

# ---------------------------------------------------------------------------------------------------
stage 'a Primary e-mail off the club domain'
person cp-disari cp.disari@example.org >/dev/null
sign_in outside cp-disari
[[ $LANDED == app ]] || fail "a Primary e-mail off the club's domain saw a page ($(page_summary))"
printf '    no page for a Primary e-mail off the club domain\n'

# ---------------------------------------------------------------------------------------------------
stage 'off is the rollback'
output=$(reconcile 0 KEYCLOAK_CLUB_PRIMARY_CHANGE=off)
expect_line "$output" '[reconcile] club-domain Primary e-mail required action: updated (enabled=true -> disabled)' 'off did not disable the action'
[[ $(action_state) == false,false ]] || fail "the action is '$(action_state)' after off"
sign_in keep-off cp-keep
[[ $LANDED == app ]] || fail "with off a club-domain Primary e-mail saw a page ($(page_summary))"
user_json "$keep_person" | jq -e '.email == "cp.keep@yildizskylab.com"' >/dev/null || fail 'off changed the Primary e-mail'
output=$(reconcile 0)
expect_line "$output" '[reconcile] club-domain Primary e-mail required action: unchanged (enabled=false; KEYCLOAK_CLUB_PRIMARY_CHANGE=on or off changes it)' \
  'keep did not leave the action off'
[[ $(action_state) == false,false ]] || fail 'keep turned the action on'
printf '    off disables it, a club-domain Primary e-mail signs in without a page; keep leaves it off\n'

printf 'club-primary-change: ok\n'
