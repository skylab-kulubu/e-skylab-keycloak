#!/usr/bin/env bash
# Real-Keycloak contract for "E-postayla devam et", sign-in with a Login code (eskylab-login-ux 08,
# ADR-0063 decision 2, CONTEXT "Login code"): the SPI step sky-email-code and the reconciler's e-mail
# code step (config/reconcile-account-center.sh, KEYCLOAK_RECONCILE_ONLY=email-code-login and
# KEYCLOAK_EMAIL_CODE_LOGIN). Stand-alone like tests/ytu-first-login.sh: the stock Keycloak image
# this repository builds on (the Dockerfile's KEYCLOAK_IMAGE) in dev mode with docker run "${pull_arguments[@]}" --rm and no
# volume, this repository's SPI jar in /opt/keycloak/providers and config/ mounted read-only. No
# SKY LAB theme runs here: the pages are Keycloak's own and the SPI's fallback templates, driven
# with curl. Mail leaves as in production, through SkyNotify: the integration harness's SkyNotify
# fixture (tests/skynotify-server.mjs) takes the mail tasks, with a real client-credentials token of
# keycloak-mailer whose endpoint Keycloak derives from the request (no SKYNOTIFY_TOKEN_URL), so the
# background send of the code is proved to reach SkyNotify; the codes are read from its records. One
# recipient the fixture refuses proves the SMTP fallback into the integration harness's Mailpit.
# Keycloak listens on the published port inside its container too, so the derived address works
# from both sides.
#
# The SPI jar: LOGIN_BY_EMAIL_CODE_SPI_JAR names one already built (mvn -f spi/pom.xml package);
# without it the jar is built from spi/ in the Dockerfile's Maven image (tests skipped: the image
# build runs them).
#
# The realm has production's login settings (e-mail login, brute-force protection of
# config/account-center-realm-security.json, the production User Profile, verifyEmail=true) and a
# browser flow in production's shape ('browser plus passkey': forms holds the 'password flow' subflow
# (SKY LAB password form, conditional OTP, passkey offer) and passwordless WebAuthn, both
# ALTERNATIVE). SKY_EMAIL_CODE_DAILY_LIMIT and SKY_EMAIL_CODE_WRONG_CODES_PER_ACCOUNT are small here so
# the operator alarms fire within the run. Login codes have six digits.
#
# What it proves:
#   - keep adds nothing; on, under an identity with exactly the reconciler's realm-management roles,
#     adds the ALTERNATIVE subflow 'sky email code' (sky-email-code, conditional OTP, passkey offer)
#     next to the password flow and touches nothing else; a second on changes nothing;
#   - a person without TOTP signs in with the code typed after their username: the code went to the
#     Primary e-mail through SkyNotify's keycloak.login-code (code, purpose=login, no link), no TOTP page, the token carries the same audience and claims as after a password
#     login, the LOGIN event says sky_method=email_code;
#   - the School e-mail of a Verified YTÜ account, a proven Personal e-mail and the Club e-mail as the
#     identifier: the code goes to the Primary e-mail; without a Primary e-mail it goes to the School
#     e-mail; never to the Club e-mail;
#   - an address that names nobody: the same page and no mail;
#   - a person core's disable_identity closed (the erasure header): marked, the same page, one
#     account.deletion-in-progress notice through SkyNotify (no name; erase_after_send is a unit test) and no second
#     within the hour; Admin REST cannot write or change the mark and a whole-representation PUT keeps
#     it; a person an administrator disabled: no mark, the same page and nothing mailed;
#   - a code does not work in another browser; five wrong codes kill it; a person locked by
#     brute-force protection is not signed in by the right code;
#   - the fourth code to one address within a quarter hour is not mailed, the page is the same, a
#     rate_limited_address event is written; the overall daily budget mails the operator at half
#     and when used up (to the enabled members of /ADMIN), and sign-in codes still go;
#   - an account's wrong codes reach the day's ceiling (SKY_EMAIL_CODE_WRONG_CODES_PER_ACCOUNT, small
#     here): no further code is mailed to it and the page is the same as for nobody, the right code
#     of a code mailed before is not looked at, the members of /ADMIN get one alarm, a log line;
#   - a person with TOTP is asked for it after the code; when the OTP subflow is turned off in the
#     Admin Console, keep warns and exits 3, the right code refuses a person with TOTP (unavailable,
#     an otp_unguarded event and log line) but still signs in a person without, and on repairs it;
#   - a code sign-in is asked "Bu cihazda oturumum açık kalsın mı?" (sky-stay-signed-in) and yes gives a
#     remember-me session; the LOGIN event, written after that page, keeps sky_method=email_code;
#   - when SkyNotify refuses, the code still arrives through Keycloak's SMTP (the SPI's FreeMarker
#     copy: the code on its own line, no link, no code in the subject) and signs the person in;
#   - "Parolanla gir" (Keycloak's execution selection) reaches the password form, and a password
#     login still works with the subflow on;
#   - the failure events carry no IP and no typed identifier; the server log holds no code, no
#     address of the run and not the client's IP;
#   - off makes the subflow DISABLED and Keycloak no longer offers it; on brings it back; a run cut
#     in the middle is finished by the next; a REQUIRED execution next to the password flow is
#     refused with nothing written (and keep, which cannot vouch for the OTP then, exits 3);
#   - a realm bound to Keycloak's built-in browser flow (the sandbox may be): keep reports it, on is
#     refused with nothing written; after runbook §29's copy and binding, an operator session's on
#     adds the subflow next to the copy's forms and the login page offers the step.
# The expiry after ten minutes, the single use of the right code, the per-session and IP class
# budgets and the code for nobody are unit tests (EmailCodeAuthenticatorTest, LoginCodesTest).
# With LOGIN_BY_EMAIL_CODE_THEME_JAR (theme/dist_keycloak/e-skylab-theme-*.jar, npm run
# build-keycloak-theme; the CI job builds it) a last stage proves the SKY LAB login theme's contract
# with the step (eskylab-login-ux 08b): the login page's kcContext lists the step among Keycloak's
# authenticationSelections under sky-email-code-display-name, which its e-mail button switches to, and
# the themed sky-email-code.ftl page gets the stage, the identifier, the resend wait and the errors.
# Requirements on the host: docker, jq, curl, node. LOGIN_BY_EMAIL_CODE_TEST_PORT (default 18099),
# LOGIN_BY_EMAIL_CODE_TEST_MAIL_PORT (default 18100), LOGIN_BY_EMAIL_CODE_TEST_CONTAINER (default
# login-by-email-code-test-<pid>), LOGIN_BY_EMAIL_CODE_TEST_MEMORY (default 2g).
# tests/login-code-persistent.sh reuses only the pinned bootstrap/fixtures for a separate PostgreSQL
# counter regression; it never substitutes for any assertion of this full login regression.
# shellcheck disable=SC2016  # jq programs name jq variables
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=kcadm-jvm.sh
source "$SCRIPT_DIR/kcadm-jvm.sh"
# shellcheck source=kcadm-rest.sh
source "$SCRIPT_DIR/kcadm-rest.sh"
# shellcheck source=club-email-write.sh
source "$SCRIPT_DIR/club-email-write.sh"
REPOSITORY_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
IMAGE=$(sed -n 's/^ARG KEYCLOAK_IMAGE=//p' "$REPOSITORY_ROOT/Dockerfile")
MAVEN_IMAGE=$(sed -n 's/^FROM \(maven:[^ ]*\) AS providers$/\1/p' "$REPOSITORY_ROOT/Dockerfile")
POSTGRES_IMAGE=${LOGIN_BY_EMAIL_CODE_POSTGRES_IMAGE:-}
MAILPIT_IMAGE=$(sed -n 's/^ *image: \(ghcr\.io\/axllent\/mailpit:[^ ]*\)$/\1/p' "$SCRIPT_DIR/docker-compose.integration.yml")
NODE_IMAGE=$(sed -n 's/^ARG NODE_IMAGE=//p' "$REPOSITORY_ROOT/Dockerfile")
PORT=${LOGIN_BY_EMAIL_CODE_TEST_PORT:-18099}
MAIL_PORT=${LOGIN_BY_EMAIL_CODE_TEST_MAIL_PORT:-18100}
BASE_URL="http://127.0.0.1:$PORT"
MAIL_URL="http://127.0.0.1:$MAIL_PORT"
CONTAINER=${LOGIN_BY_EMAIL_CODE_TEST_CONTAINER:-login-by-email-code-test-$$}
MAIL_CONTAINER="$CONTAINER-mail"
SKYNOTIFY_CONTAINER="$CONTAINER-skynotify"
NETWORK="$CONTAINER-net"
DB_CONTAINER="$CONTAINER-db"
REPLICA_CONTAINER="$CONTAINER-replica"
SECOND_PORT=$((PORT + 2))
DB_PASSWORD=harness-postgres-password
PERSISTENT_ONLY=${LOGIN_BY_EMAIL_CODE_PERSISTENT_ONLY:-0}
pull_arguments=("--pull=${LOGIN_BY_EMAIL_CODE_TEST_PULL:-missing}")
MEMORY=${LOGIN_BY_EMAIL_CODE_TEST_MEMORY:-2g}
STATE_DIR=$(mktemp -d)
ADMIN_PASSWORD=harness-admin-password
OPERATOR_PASSWORD=harness-scoped-operator-password
MAILER_SECRET=harness-mailer-client-secret
PASSWORD=harness-person-password
OTP_SECRET='lbec-otp-fixture-secret-0123456789'
ADMIN_CONFIG=/tmp/harness-admin-kcadm.config
SCOPED_CONFIG=/tmp/harness-scoped-kcadm.config
JACKSON_GLOB='/opt/keycloak/lib/lib/main/com.fasterxml.jackson.core.jackson-*.jar'
REALM=e-skylab
APP=email-code-app
APP_REDIRECT=http://127.0.0.1:9/email-code-callback
FLOW='browser plus passkey'
FORMS='browser plus passkey forms'
SUBFLOW='sky email code'
OTP_SUBFLOW='sky email code conditional otp'
STEP=sky-email-code
DAILY_LIMIT=6
# Wrong codes per account a day (security review K2; production default 10): above the five of the
# 'five wrong codes' stage, low enough for the ceiling stage.
WRONG_CEILING=6
ALARM_TO=ops@example.invalid
CURRENT_STAGE=startup
HARNESS_COMPLETE=0
STATUS=''
LOCATION=''
BODY=''
LANDED=''
APP_CODE=''
CODES=()

fail() {
  [[ -z ${LOGIN_BY_EMAIL_CODE_TEST_PAGE_DUMP:-} ]] || printf '%s\n' "$BODY" >"$LOGIN_BY_EMAIL_CODE_TEST_PAGE_DUMP"
  printf 'login-by-email-code failure during %s: %s\n' "$CURRENT_STAGE" "$1" >&2
  exit 1
}
cleanup() {
  kcadm_rest_cleanup
  docker rm -fv "$CONTAINER" "$MAIL_CONTAINER" "$SKYNOTIFY_CONTAINER" "$DB_CONTAINER" "$REPLICA_CONTAINER" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
  rm -rf "$STATE_DIR"
}
trap 'status=$?; trap - EXIT; if [[ $HARNESS_COMPLETE != 1 && $status == 0 ]]; then status=1; fi; cleanup; exit "$status"' EXIT
on_error() {
  local status=$?
  printf 'login-by-email-code command failed during %s (line %s)\n' "$CURRENT_STAGE" "$1" >&2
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

SCOPED_READY=''
sessions_login() {
  docker exec "$CONTAINER" /opt/keycloak/bin/kcadm.sh config credentials --config "$ADMIN_CONFIG" \
    --server "http://localhost:$PORT" --realm master --user admin --password "$ADMIN_PASSWORD" >/dev/null 2>&1 \
    || fail 'kcadm login failed'
  [[ -n $SCOPED_READY ]] || return 0
  docker exec "$CONTAINER" /opt/keycloak/bin/kcadm.sh config credentials --config "$SCOPED_CONFIG" \
    --server "http://localhost:$PORT" --realm "$REALM" --user lbec-scoped-operator --password "$OPERATOR_PASSWORD" >/dev/null 2>&1 \
    || fail 'the scoped operator could not log in'
}

stage() {
  CURRENT_STAGE=$1
  sessions_login
}

# reconcile CONFIG WANTED_STATUS [ENV=VALUE ...]: the reconciler's e-mail code step inside the
# container, with a kcadm session as an operator runs it; prints its output.
reconcile() {
  local config=$1 wanted=$2 output status=0
  shift 2
  local environment=(-e "KEYCLOAK_ADMIN_URL=http://localhost:$PORT" -e "KEYCLOAK_REALM=${RECONCILE_REALM:-$REALM}"
    -e KEYCLOAK_RECONCILE_ONLY=email-code-login -e "KEYCLOAK_RECONCILE_KCADM_CONFIG=$config")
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

expect_line() {
  grep -Fxq -- "$2" <<<"$1" || { printf '%s\n' "$1" >&2; fail "$3: $2"; }
}

flow() {
  kcadm get "authentication/flows/${1// /%20}/executions" -r "$REALM"
}

# The id of the one execution of the browser flow with that provider or subflow alias.
exec_id() {
  flow "$FLOW" | jq -er --arg name "$1" '[.[] | select(.providerId == $name or (.authenticationFlow == true and .displayName == $name))] | if length == 1 then .[0].id else error("not exactly one") end'
}

# set_requirement FLOW_ALIAS PROVIDER_OR_ALIAS REQUIREMENT: one execution of the flow, its priority kept.
set_requirement() {
  local body
  body=$(flow "$1" | jq -ce --arg name "$2" --arg requirement "$3" \
    'first(.[] | select(.providerId == $name or (.authenticationFlow == true and .displayName == $name)))
     | {id, requirement: $requirement, priority}')
  kcadm update "authentication/flows/${1// /%20}/executions" -r "$REALM" -n -b "$body" >/dev/null
}

# add_execution PARENT_ALIAS PROVIDER PRIORITY REQUIREMENT / add_subflow PARENT_ALIAS ALIAS PRIORITY REQUIREMENT
add_execution() {
  kcadm create "authentication/flows/${1// /%20}/executions/execution" -r "$REALM" -b "{\"provider\":\"$2\",\"priority\":$3}" >/dev/null
  set_requirement "$1" "$2" "$4"
}
add_subflow() {
  kcadm create "authentication/flows/${1// /%20}/executions/flow" -r "$REALM" \
    -b "{\"alias\":\"$2\",\"type\":\"basic-flow\",\"priority\":$3}" >/dev/null
  set_requirement "$1" "$2" "$4"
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
# (LANDED=page) or the application's redirect URI (LANDED=app; APP_CODE is its code).
follow() {
  local jar=$1 url=$2 hops=0
  shift 2
  request "$jar" "$url" "$@"
  while [[ $STATUS == 30[1237] ]]; do
    if [[ $LOCATION == "$APP_REDIRECT"* ]]; then
      [[ $LOCATION == *'code='* ]] || fail "the application was sent back without a code: ${LOCATION%%\?*}?…"
      APP_CODE=$(sed -E 's/.*[?&]code=([^&]*).*/\1/' <<<"$LOCATION")
      LANDED=app
      return 0
    fi
    [[ $LOCATION == http* ]] || LOCATION="$BASE_URL$LOCATION"
    request "$jar" "$LOCATION"
    hops=$((hops + 1))
    ((hops < 25)) || fail 'too many redirects'
  done
  LANDED=page
}

# The action of the page's form whose id is $1.
form_action() {
  local action
  action=$(tr '\n' ' ' <<<"$BODY" | grep -Eo "<form[^>]*id=\"$1\"[^>]*>" | grep -Eo 'action="[^"]*"' | head -n 1 \
    | sed -e 's/^action="//' -e 's/"$//' -e 's/&amp;/\&/g')
  [[ -n $action ]] || { printf '%s\n' "$BODY" | head -c 3000 >&2; fail "the page has no form #$1 ($(page_summary))"; }
  printf '%s\n' "$action"
}

on_form() {
  [[ $LANDED == page ]] && grep -Eq "<form[^>]*id=\"$1\"" <<<"$BODY"
}

# What the browser is looking at, for a failure message: no address or code, only the page's shape.
page_summary() {
  local title forms errors
  title=$(tr '\n' ' ' <<<"$BODY" | grep -Eo '<title>[^<]*</title>' | head -n 1 | sed -e 's/<[^>]*>//g' || true)
  forms=$(grep -Eo '<form[^>]*id="[^"]*"' <<<"$BODY" | grep -Eo 'id="[^"]*"' | paste -sd, - || true)
  errors=$(grep -Eo 'data-sky-email-code-error="[a-z_]*"' <<<"$BODY" | paste -sd, - || true)
  printf 'landed=%s HTTP %s title=%s forms=%s errors=%s' "$LANDED" "$STATUS" "${title:-?}" "${forms:-none}" "${errors:-none}"
}

# The page's element ids and data attributes, without anything that carries a URL (session codes).
# A resend wait of 59 or 60 seconds reads as fresh: the page counts it from the send in whole seconds
# (Time.currentTime), so a request answered across a second boundary says 59 where another says 60
# (#238's pull request run, 2026-12-05). Any other wait stays a number: 0 against 60, or a wait
# shortened by the time a mail took, still tells two pages apart.
page_shape() {
  grep -Eo ' (id|data-[a-z-]+)="[^"]*"' <<<"$BODY" | grep -v -e 'http' -e 'session_code' \
    | sed -E 's/(-resend-after=")(59|60)"/\1fresh"/' | sort | paste -sd' ' -
}

code_error() {
  grep -Eo 'data-sky-email-code-error="[a-z_]*"' <<<"$BODY" | head -n 1 | sed -e 's/^data-sky-email-code-error="//' -e 's/"$//' || true
}

expect_error() { # expect_error FORM_ID ERROR LABEL
  on_form "$1" || fail "$3: not the page with #$1 ($(page_summary))"
  [[ $(code_error) == "$2" ]] || fail "$3: the page shows error '$(code_error)', not '$2'"
}

auth_url() {
  printf '%s/realms/%s/protocol/openid-connect/auth?client_id=%s&response_type=code&scope=openid&redirect_uri=%s&state=s%s\n' \
    "$BASE_URL" "$REALM" "$APP" "$(jq -rn --arg u "$APP_REDIRECT" '$u | @uri')" "$RANDOM"
}

# open_code_page LABEL: a fresh browser at the application's sign-in, switched to the e-mail code
# step as the theme's "E-postayla devam et" does (Keycloak's authenticationExecution selection).
open_code_page() {
  JAR="$STATE_DIR/$1.cookies"
  rm -f "$JAR"
  follow "$JAR" "$(auth_url)"
  on_form kc-form-login || fail "$1: the sign-in did not start at the password form ($(page_summary))"
  follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "authenticationExecution=$STEP_ID"
  on_form kc-email-code-identifier-form || fail "$1: the e-mail code page did not open ($(page_summary))"
}

# ask_code IDENTIFIER: "Kod gönder" on the identifier page; must land on the code page.
ask_code() {
  follow "$JAR" "$(form_action kc-email-code-identifier-form)" --data-urlencode "username=$1" \
    --data-urlencode sky-email-code-action=send
  on_form kc-email-code-form || fail "asking a code for an identifier did not show the code page ($(page_summary))"
  [[ -z $(code_error) ]] || fail "asking a code showed error '$(code_error)'"
}

type_code() { # type_code CODE
  LAST_CODE_ACTION=$(form_action kc-email-code-form)
  follow "$JAR" "$LAST_CODE_ACTION" --data-urlencode "code=$1" --data-urlencode sky-email-code-action=verify
}

# finish: the pages after the code that are not asked about (the passkey offer: "30 gün sorma").
finish() {
  if on_form kc-passkey-offer-form; then
    follow "$JAR" "$(form_action kc-passkey-offer-form)" --data-urlencode passkey-choice=no
  fi
}

# mail_count ADDRESS: how many mails Mailpit holds for the address (the SMTP fallback).
mail_count() {
  curl -fsS "$MAIL_URL/api/v1/messages?limit=500" \
    | jq --arg to "$1" '[.messages[]? | select(any(.To[]?; .Address == $to))] | length'
}

# The SkyNotify fixture's records, one JSON object per line.
skynotify_records() {
  docker logs "$SKYNOTIFY_CONTAINER" 2>/dev/null | sed -n 's/^SKYNOTIFY_FIXTURE //p'
}

# code_count ADDRESS: how many Login code mail tasks SkyNotify got for the address.
code_count() {
  skynotify_records | jq -s --arg to "$1" \
    '[.[] | select(.event == "mail_task" and .template_key == "keycloak.login-code" and .recipient_email == $to)] | length'
}

# notice_count ADDRESS: how many Account erasure notices SkyNotify got for the address.
notice_count() {
  skynotify_records | jq -s --arg to "$1" \
    '[.[] | select(.event == "mail_task" and .template_key == "account.deletion-in-progress" and .recipient_email == $to)] | length'
}

# await_code ADDRESS BEFORE [PURPOSE]: waits for a code mail task beyond BEFORE (the code
# leaves after the request, in the background) and prints its code. The task must carry the code,
# purpose=login, the ten minutes and no link. Nothing is printed on failure.
await_code() {
  local task code purpose=${3:-login} subject_key=skyLoginCodeSubject
  [[ $purpose != signup ]] || subject_key=skySignUpCodeSubject
  for _ in $(seq 1 30); do
    (($(code_count "$1") > $2)) && break
    sleep 1
  done
  (($(code_count "$1") > $2)) || fail 'no code reached SkyNotify for the address'
  task=$(skynotify_records | jq -s -c --arg to "$1" \
    '[.[] | select(.event == "mail_task" and .template_key == "keycloak.login-code" and .recipient_email == $to)] | last')
  jq -e --arg purpose "$purpose" --arg subject "$subject_key" '.body_variables | .purpose == $purpose
      and .link == "" and .codeExpirationMinutes == "10" and .subjectKey == $subject
      and (.code | test("^[0-9]{6}$"))' <<<"$task" >/dev/null \
    || fail 'the code mail task does not carry the expected purpose, subject and ten minutes without a link'
  jq -e '.missing_variables == [] and (.roles | index("skynotify:mails:send")) != null' <<<"$task" >/dev/null \
    || fail 'the Login code mail task lacks a variable or the send role'
  code=$(jq -r '.body_variables.code' <<<"$task")
  printf '%s\n' "$code"
}

# await_smtp_code ADDRESS BEFORE: the same from a mail Keycloak's own SMTP delivered to Mailpit (the
# fallback): the code on its own line, no link, no code in the subject.
await_smtp_code() {
  local id message code subject
  for _ in $(seq 1 30); do
    (($(mail_count "$1") > $2)) && break
    sleep 1
  done
  (($(mail_count "$1") > $2)) || fail 'no code reached the address through the SMTP fallback'
  id=$(curl -fsS "$MAIL_URL/api/v1/messages?limit=500" \
    | jq -r --arg to "$1" 'first(.messages[]? | select(any(.To[]?; .Address == $to)) | .ID)')
  message=$(curl -fsS "$MAIL_URL/api/v1/message/$id")
  jq -e '((.Text // "") + (.HTML // "")) | test("https?://[^ ]*(login-actions|action-token)") | not' <<<"$message" >/dev/null \
    || fail 'the code mail carries a link'
  code=$(jq -r '.Text // "" | split("\n")[] | select(test("^\\s*[0-9]{6}\\s*$")) | gsub("\\s"; "")' <<<"$message" | head -n 1)
  [[ $code =~ ^[0-9]{6}$ ]] || fail 'the code mail carries no six-digit code'
  subject=$(jq -r '.Subject // ""' <<<"$message")
  [[ $subject != *"$code"* ]] || fail 'the code is in the subject line'
  printf '%s\n' "$code"
}

other_code() {
  [[ $1 == 000000 ]] && printf '000001\n' || printf '000000\n'
}

# token_claims: redeems APP_CODE and prints the access token's claims that must not depend on how
# the person signed in.
token_claims() {
  local response
  response=$(curl -fsS -X POST "$BASE_URL/realms/$REALM/protocol/openid-connect/token" \
    --data-urlencode grant_type=authorization_code --data-urlencode "client_id=$APP" \
    --data-urlencode "code=$APP_CODE" --data-urlencode "redirect_uri=$APP_REDIRECT")
  jq -r '.access_token' <<<"$response" | cut -d. -f2 | tr '_-' '/+' | awk '{ while (length($0) % 4) $0 = $0 "="; print }' \
    | base64 -d 2>/dev/null \
    | jq -S -c '{aud, azp, typ, scope, acr, preferred_username, email, email_verified, given_name, family_name, name, realm_access, resource_access, sub}'
}

user_by_username() {
  kcadm get users -r "$REALM" -q "username=$1" -q exact=true -q briefRepresentation=false | jq -c '.[0] // empty'
}

# person USERNAME EMAIL [JSON attributes] -> id; an account with a password.
person() {
  local attributes=${3:-'{}'}
  jq -n --arg username "$1" --arg email "$2" --arg password "$PASSWORD" --argjson attributes "$attributes" '{
      username: $username, enabled: true, firstName: "Kod", lastName: "Kişi", emailVerified: true,
      attributes: $attributes, credentials: [{type: "password", value: $password, temporary: false}]}
      + (if $email == "" then {} else {email: $email} end)' \
    | kcadm create users -r "$REALM" -i -f -
}

link_ytu() { # link_ytu USER_ID: the YTÜ Microsoft link that makes the School e-mail an identifier
  kcadm create "users/$1/federated-identity/OBS" -r "$REALM" \
    -b "{\"identityProvider\":\"OBS\",\"userId\":\"ms-$1\",\"userName\":\"ms-$1\"}" >/dev/null
}

login_events() { # login_events USER_ID: the user's LOGIN events, newest first
  kcadm get events -r "$REALM" -q type=LOGIN -q "user=$1"
}

# The Base32 form of a raw OTP secret, as an authenticator app gets it.
base32() {
  node -e '
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    let bits = 0, value = 0, out = "";
    for (const byte of Buffer.from(process.argv[1], "utf8")) {
      value = ((value << 8) | byte) & 0xffff;
      bits += 8;
      while (bits >= 5) { out += alphabet[(value >>> (bits - 5)) & 31]; bits -= 5; }
    }
    if (bits > 0) out += alphabet[(value << (5 - bits)) & 31];
    console.log(out);' "$1"
}

# ---------------------------------------------------------------------------------------------------
CURRENT_STAGE='SPI jar'
[[ -n $IMAGE ]] || fail 'Dockerfile has no ARG KEYCLOAK_IMAGE'
command -v jq >/dev/null || fail 'jq is required'
command -v node >/dev/null || fail 'node is required (TOTP codes)'
SPI_JAR=${LOGIN_BY_EMAIL_CODE_SPI_JAR:-}
if [[ -z $SPI_JAR ]]; then
  [[ -n $MAVEN_IMAGE ]] || fail 'Dockerfile has no Maven providers stage'
  mkdir -p "$STATE_DIR/spi"
  docker run "${pull_arguments[@]}" --rm -v "$REPOSITORY_ROOT/spi:/src:ro" -v "$STATE_DIR/spi:/out" "$MAVEN_IMAGE" \
    sh -ec 'cp -R /src /build && cd /build && mvn --batch-mode --no-transfer-progress -q -DskipTests package && cp target/e-skylab-spi-*.jar /out/' >&2
  SPI_JAR=$(find "$STATE_DIR/spi" -name 'e-skylab-spi-*.jar' | head -n 1)
fi
[[ -f $SPI_JAR ]] || fail "no SPI jar at ${SPI_JAR:-(unset)}"
SPI_JAR=$(cd -- "$(dirname -- "$SPI_JAR")" && pwd)/$(basename -- "$SPI_JAR")
THEME_JAR=${LOGIN_BY_EMAIL_CODE_THEME_JAR:-}
theme_mount=()
if [[ -n $THEME_JAR ]]; then
  [[ -f $THEME_JAR ]] || fail "no theme jar at $THEME_JAR"
  THEME_JAR=$(cd -- "$(dirname -- "$THEME_JAR")" && pwd)/$(basename -- "$THEME_JAR")
  theme_mount=(-v "$THEME_JAR:/opt/keycloak/providers/e-skylab-theme.jar:ro")
fi
spi_listing=$(unzip -l "$SPI_JAR")
grep -q 'com/skylab/account/EmailCodeAuthenticator.class' <<<"$spi_listing" \
  || fail "the SPI jar does not hold the $STEP step"

# ---------------------------------------------------------------------------------------------------
CURRENT_STAGE='Keycloak start'
[[ -n $MAILPIT_IMAGE ]] || fail 'tests/docker-compose.integration.yml has no Mailpit image'
docker network create "$NETWORK" >/dev/null
[[ -n $NODE_IMAGE ]] || fail 'Dockerfile has no ARG NODE_IMAGE'
docker run "${pull_arguments[@]}" --rm -d --name "$MAIL_CONTAINER" --network "$NETWORK" --memory 256m -p "127.0.0.1:$MAIL_PORT:8025" \
  "$MAILPIT_IMAGE" >/dev/null
docker run "${pull_arguments[@]}" --rm -d --name "$SKYNOTIFY_CONTAINER" --network "$NETWORK" --memory 128m --read-only \
  -e SKYNOTIFY_HTTP_PORT=8080 -e SKYNOTIFY_SMTP_PORT=1025 \
  -v "$SCRIPT_DIR/skynotify-server.mjs:/fixture/skynotify-server.mjs:ro" \
  "$NODE_IMAGE" node /fixture/skynotify-server.mjs >/dev/null
# PostgreSQL is shared by the separate counter regression's two independent Keycloak instances.
database_arguments=()
if [[ $PERSISTENT_ONLY == 1 ]]; then
  [[ -n $POSTGRES_IMAGE ]] || fail 'the persistent counter entrypoint has no pinned PostgreSQL image'
  docker run "${pull_arguments[@]}" --rm -d --name "$DB_CONTAINER" --network "$NETWORK" --memory 512m \
    --tmpfs /var/lib/postgresql:rw,size=512m \
    -e POSTGRES_DB=keycloak -e POSTGRES_USER=keycloak -e "POSTGRES_PASSWORD=$DB_PASSWORD" \
    --entrypoint /bin/sh "$POSTGRES_IMAGE" -ec '
      docker-entrypoint.sh postgres &
      # Keep PID 1 alive when pg_ctl restarts the postgres child; tmpfs stays mounted.
      while :; do sleep 60 & wait $! || true; done' >/dev/null
  # The image's entrypoint first runs a temporary server that listens on the Unix socket only
  # (initdb, POSTGRES_DB), stops it, then starts the real one. A probe over the socket could pass on
  # the temporary server and the next one fall into the gap between the two ("PostgreSQL did not
  # start"). Keycloak connects over TCP, so the server is ready when it answers on TCP; the loop's
  # own probe decides, and a server that never answers leaves its log in the output.
  postgres_ready=''
  for _ in $(seq 1 120); do
    if docker exec "$DB_CONTAINER" pg_isready -h 127.0.0.1 -p 5432 -U keycloak -d keycloak >/dev/null 2>&1; then
      postgres_ready=1
      break
    fi
    sleep 1
  done
  if [[ -z $postgres_ready ]]; then
    docker logs --tail 40 "$DB_CONTAINER" >&2 || true
    fail 'PostgreSQL did not start'
  fi
  database_arguments=(--cache=local --db=postgres "--db-url=jdbc:postgresql://$DB_CONTAINER:5432/keycloak"
    --db-username=keycloak "--db-password=$DB_PASSWORD")
fi

# No SKYNOTIFY_TOKEN_URL: as in production, the token endpoint comes from the request's issuer.
# The second instance deliberately has its own local user/code cache; counter decisions must use DB.
start_keycloak() {
  local instance=$1 port=$2
  docker run "${pull_arguments[@]}" --rm -d --name "$instance" --network "$NETWORK" --memory "$MEMORY" -p "127.0.0.1:$port:$port" \
    -e KC_OPTS="$KCADM_JVM_STANDALONE_OPTS" \
    -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PASSWORD" \
    -e SKY_EMAIL_CODE_DAILY_LIMIT="$DAILY_LIMIT" -e SKY_EMAIL_CODE_WRONG_CODES_PER_ACCOUNT="$WRONG_CEILING" \
    -e SKY_HARNESS=1 -e SKYNOTIFY_ENABLED=true -e "SKYNOTIFY_BASE_URL=http://$SKYNOTIFY_CONTAINER:8080" \
    -e SKYNOTIFY_CLIENT_ID=keycloak-mailer -e "SKYNOTIFY_CLIENT_SECRET=$MAILER_SECRET" -e SKYNOTIFY_TIMEOUT_MILLISECONDS=3000 \
    -v "$SPI_JAR:/opt/keycloak/providers/e-skylab-spi.jar:ro" ${theme_mount[@]+"${theme_mount[@]}"} \
    -v "$REPOSITORY_ROOT/config:/opt/keycloak/sky-config:ro" \
    "$IMAGE" start-dev --http-port "$port" ${database_arguments[@]+"${database_arguments[@]}"} >/dev/null
}
start_keycloak "$CONTAINER" "$PORT"
for _ in $(seq 1 120); do
  curl -fsS "$BASE_URL/realms/master" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "$BASE_URL/realms/master" >/dev/null || { docker logs "$CONTAINER" 2>&1 | tail -n 40 >&2; fail "Keycloak did not start ($IMAGE)"; }
sessions_login
kcadm_jvm_dump "$CONTAINER" "$ADMIN_CONFIG"
kcadm_resident_start "$CONTAINER"
docker logs "$CONTAINER" >"$STATE_DIR/server.log" 2>&1
grep -Fq 'skynotify_enabled client=keycloak-mailer' "$STATE_DIR/server.log" || fail 'the SkyNotify provider is not on'
printf '    stock Keycloak in dev mode with the SPI jar (%s), daily limit %s, SkyNotify fixture\n' "$(basename -- "$SPI_JAR")" "$DAILY_LIMIT"

# ---------------------------------------------------------------------------------------------------
stage 'e-skylab fixture'
security=$(jq -c 'del(.passwordPolicy)' "$REPOSITORY_ROOT/config/account-center-realm-security.json")
kcadm create realms -s "realm=$REALM" -s enabled=true -s loginWithEmailAllowed=true -s duplicateEmailsAllowed=false \
  -s verifyEmail=true -s registrationAllowed=false -s eventsEnabled=true -s adminEventsEnabled=true \
  -s internationalizationEnabled=true -s 'supportedLocales=["tr","en"]' -s defaultLocale=tr >/dev/null
kcadm update "realms/$REALM" -f - <<<"$security" >/dev/null
kcadm update "realms/$REALM" -s "smtpServer.host=$MAIL_CONTAINER" -s smtpServer.port=1025 \
  -s smtpServer.from=keycloak@example.invalid >/dev/null
docker exec "$CONTAINER" bash -c 'jars=('"$JACKSON_GLOB"'); IFS=:; mkdir -p /tmp/rj
  java -m jdk.compiler/com.sun.tools.javac.Main -d /tmp/rj -cp "${jars[*]}" /opt/keycloak/sky-config/ReconcileJson.java' >/dev/null
desired=$(kcadm get users/profile -r "$REALM" | docker exec -i "$CONTAINER" bash -c 'jars=('"$JACKSON_GLOB"'); IFS=:
  java -cp "/tmp/rj:${jars[*]}" ReconcileJson user-profile /opt/keycloak/sky-config/account-center-user-profile.json; [ $? = 3 ]')
kcadm update users/profile -r "$REALM" -n -f - <<<"$desired" >/dev/null
# YTÜ's identity provider: only its links matter here (a School e-mail is an identifier and a code
# destination only for a Verified YTÜ account); nobody signs in through it.
kcadm create identity-provider/instances -r "$REALM" -f - >/dev/null <<JSON
{"alias": "OBS", "providerId": "oidc", "enabled": true, "trustEmail": true,
 "config": {"clientId": "unused", "clientSecret": "unused", "authorizationUrl": "http://127.0.0.1:9/auth",
   "tokenUrl": "http://127.0.0.1:9/token", "defaultScope": "openid", "disableUserInfo": "true", "validateSignature": "false"}}
JSON
kcadm create clients -r "$REALM" -s "clientId=$APP" -s publicClient=true -s standardFlowEnabled=true \
  -s directAccessGrantsEnabled=false -s "redirectUris=[\"$APP_REDIRECT\"]" >/dev/null
# SkyNotify's roles and Keycloak's mailer service account (config/create-mailer-client.sh in production).
skynotify_client=$(kcadm create clients -r "$REALM" -i -s clientId=skynotify -s publicClient=false -s bearerOnly=true)
for role in skynotify:access skynotify:mails:send; do
  kcadm create "clients/$skynotify_client/roles" -r "$REALM" -s "name=$role" >/dev/null
done
kcadm create clients -r "$REALM" -s clientId=keycloak-mailer -s publicClient=false -s serviceAccountsEnabled=true \
  -s standardFlowEnabled=false -s directAccessGrantsEnabled=false -s "secret=$MAILER_SECRET" >/dev/null
kcadm add-roles -r "$REALM" --uusername service-account-keycloak-mailer --cclientid skynotify \
  --rolename skynotify:access --rolename skynotify:mails:send >/dev/null
# The operator alarm goes to the members of /ADMIN (SKY_EMAIL_CODE_ALARM_GROUP's default): two who
# get it, one disabled and one without an address who do not.
admin_group=$(kcadm create groups -r "$REALM" -i -s name=ADMIN)
for member in "ops $ALARM_TO true" "ops2 ops2@example.invalid true" "ops-off ops-off@example.invalid false" "ops-none - true"; do
  read -r member_name member_email member_enabled <<<"$member"
  member_arguments=(-s "username=$member_name" -s "enabled=$member_enabled" -s firstName=Kod -s lastName=Yönetici)
  [[ $member_email == - ]] || member_arguments+=(-s "email=$member_email" -s emailVerified=true)
  member_id=$(kcadm create users -r "$REALM" -i "${member_arguments[@]}")
  kcadm update "users/$member_id/groups/$admin_group" -r "$REALM" -n >/dev/null
done

# Production's browser flow shape (runbook §15): forms -> password flow (SKY LAB password form,
# conditional OTP, passkey offer) and passwordless WebAuthn, both ALTERNATIVE.
kcadm create authentication/flows -r "$REALM" -s "alias=$FLOW" -s providerId=basic-flow -s topLevel=true \
  -s builtIn=false -s 'description=production shape' >/dev/null
add_execution "$FLOW" auth-cookie 10 ALTERNATIVE
add_execution "$FLOW" identity-provider-redirector 25 ALTERNATIVE
add_subflow "$FLOW" "$FORMS" 30 ALTERNATIVE
add_subflow "$FORMS" 'password flow' 0 ALTERNATIVE
add_execution "$FORMS" webauthn-authenticator-passwordless 1 ALTERNATIVE
add_execution 'password flow' sky-username-password-form 0 REQUIRED
add_subflow 'password flow' 'conditional 2fa' 1 CONDITIONAL
add_execution 'conditional 2fa' conditional-user-configured 0 REQUIRED
add_execution 'conditional 2fa' auth-otp-form 1 REQUIRED
add_execution 'password flow' passkey-offer-authenticator 2 REQUIRED
kcadm update "realms/$REALM" -s "browserFlow=$FLOW" >/dev/null
password_flow_before=$(flow 'password flow' | jq -S -c 'map(del(.index))')

# An identity with exactly the reconciler's realm-management roles (config/bootstrap-reconciler.sh).
operator_id=$(kcadm create users -r "$REALM" -i -s username=lbec-scoped-operator -s enabled=true \
  -s firstName=Scoped -s lastName=Operator -s email=lbec-scoped-operator@example.invalid -s emailVerified=true)
kcadm set-password -r "$REALM" --userid "$operator_id" --new-password "$OPERATOR_PASSWORD" --temporary=false >/dev/null
kcadm add-roles -r "$REALM" --uid "$operator_id" --cclientid realm-management \
  --rolename manage-clients --rolename view-clients --rolename manage-realm --rolename view-realm >/dev/null
SCOPED_READY=1
sessions_login
printf '    e-skylab with the production login settings, User Profile and browser flow shape\n'

# A separate CI job runs every persistent-counter gate without extending the 75-minute full job.
# The normal path below retains all existing keep/on/TOTP/budget/theme assertions.
if [[ $PERSISTENT_ONLY == 1 ]]; then
  reconcile "$SCOPED_CONFIG" 0 KEYCLOAK_EMAIL_CODE_LOGIN=on >/dev/null
  STEP_ID=$(exec_id "$STEP")
  PASSWORD_FORM_ID=$(exec_id sky-username-password-form)
  source "$SCRIPT_DIR/login-code-persistent-checks.sh"
  HARNESS_COMPLETE=1
  printf 'login-code-persistent: all checks passed (%s assertions, %ss total)\n' "$COUNTER_ASSERTIONS" "$SECONDS"
  exit 0
fi

# ---------------------------------------------------------------------------------------------------
stage 'reconciler: keep, then on'
output=$(reconcile "$SCOPED_CONFIG" 0)
expect_line "$output" "[reconcile] e-mail code sign-in of flow '$FLOW': unchanged (no subflow; KEYCLOAK_EMAIL_CODE_LOGIN=on adds it)" \
  'keep did not report the missing subflow'
flow "$FLOW" | jq -e --arg step "$STEP" 'all(.[]; .providerId != $step)' >/dev/null || fail 'keep added the step'

output=$(reconcile "$SCOPED_CONFIG" 0 KEYCLOAK_EMAIL_CODE_LOGIN=on)
grep -Fq "[reconcile] e-mail code sign-in of flow '$FLOW': updated (added subflow '$SUBFLOW' to '$FORMS' at priority 11; added $STEP; added subflow '$OTP_SUBFLOW'; added passkey-offer-authenticator; added conditional-user-configured; added auth-otp-form;" <<<"$output" \
  || { printf '%s\n' "$output" >&2; fail 'on did not add the subflow and its parts'; }
grep -Fq "subflow '$SUBFLOW' DISABLED -> ALTERNATIVE)" <<<"$output" || { printf '%s\n' "$output" >&2; fail 'on did not turn the subflow on last'; }
shape=$(flow "$FLOW" | jq -c '[.[] | {level, requirement, what: (if .authenticationFlow then .displayName else .providerId end)}]')
jq -e --arg forms "$FORMS" --arg subflow "$SUBFLOW" --arg otp "$OTP_SUBFLOW" --arg step "$STEP" '
  . as $all
  | ($all | map(.what) | index($subflow)) as $at
  | $all[$at] == {level: 1, requirement: "ALTERNATIVE", what: $subflow}
    and $all[$at + 1] == {level: 2, requirement: "REQUIRED", what: $step}
    and $all[$at + 2] == {level: 2, requirement: "CONDITIONAL", what: $otp}
    and $all[$at + 3] == {level: 3, requirement: "REQUIRED", what: "conditional-user-configured"}
    and $all[$at + 4] == {level: 3, requirement: "REQUIRED", what: "auth-otp-form"}
    and $all[$at + 5] == {level: 2, requirement: "REQUIRED", what: "passkey-offer-authenticator"}' <<<"$shape" >/dev/null \
  || { printf '%s\n' "$shape" >&2; fail 'the subflow is not in the expected shape'; }
[[ $(flow 'password flow' | jq -S -c 'map(del(.index))') == "$password_flow_before" ]] || fail 'on changed the password flow'
output=$(reconcile "$SCOPED_CONFIG" 0 KEYCLOAK_EMAIL_CODE_LOGIN=on)
expect_line "$output" "[reconcile] e-mail code sign-in of flow '$FLOW': unchanged (subflow '$SUBFLOW' ALTERNATIVE)" 'a second on changed something'
output=$(reconcile "$SCOPED_CONFIG" 0)
expect_line "$output" "[reconcile] e-mail code sign-in of flow '$FLOW': unchanged (subflow '$SUBFLOW' ALTERNATIVE; KEYCLOAK_EMAIL_CODE_LOGIN=on or off changes it)" \
  'keep did not report the subflow'
STEP_ID=$(exec_id "$STEP")
PASSWORD_FORM_ID=$(exec_id sky-username-password-form)
printf '    keep adds nothing; on adds the ALTERNATIVE subflow next to the password flow (untouched); again unchanged\n'

# ---------------------------------------------------------------------------------------------------
stage 'a code instead of a password'
ada=$(person ada ada@example.invalid)
JAR="$STATE_DIR/ada-password.cookies"
rm -f "$JAR"
follow "$JAR" "$(auth_url)"
follow "$JAR" "$(form_action kc-form-login)" --data-urlencode username=ada --data-urlencode "password=$PASSWORD" \
  --data-urlencode credentialId=
finish
[[ $LANDED == app ]] || fail "the password login did not reach the application ($(page_summary))"
password_claims=$(token_claims)

open_code_page ada-code
before=$(code_count ada@example.invalid)
ask_code ada
code=$(await_code ada@example.invalid "$before")
CODES+=("$code")
type_code "$code"
on_form kc-otp-login-form && fail 'a person without TOTP was asked for it'
finish
[[ $LANDED == app ]] || fail "the code did not sign the person in ($(page_summary))"
code_claims=$(token_claims)
jq -e '.preferred_username == "ada" and .email == "ada@example.invalid" and .azp == "email-code-app" and .sub != null' \
  <<<"$password_claims" >/dev/null || fail "the password login's token is not the person's ($password_claims)"
[[ $code_claims == "$password_claims" ]] || { printf 'password: %s\ncode:     %s\n' "$password_claims" "$code_claims" >&2; fail 'the token differs from the password login'; }
login_events "$ada" | jq -e '.[0].details.sky_method == "email_code" and .[0].details.username == "ada"' >/dev/null \
  || fail 'the LOGIN event does not say sky_method=email_code'
printf '    username -> code at the Primary e-mail -> application; no TOTP page; same token claims; LOGIN sky_method=email_code\n'

# ---------------------------------------------------------------------------------------------------
stage 'which address the code goes to'
ytu=$(person ytu ytu.personal@example.invalid '{"schoolEmail":["Ytu.Okul@STD.yildiz.edu.tr"],"personalEmail":["ytu.personal@example.invalid"],"personalEmailVerifiedAt":["2026-10-01T10:00:00Z"]}')
link_ytu "$ytu"
for typed in Ytu.Okul@std.yildiz.edu.tr YTU.PERSONAL@example.invalid; do
  open_code_page "ytu-$typed"
  before=$(code_count ytu.personal@example.invalid)
  ask_code "$typed"
  code=$(await_code ytu.personal@example.invalid "$before")
  CODES+=("$code")
  type_code "$code"
  finish
  [[ $LANDED == app ]] || fail "the code for '$typed' did not sign in ($(page_summary))"
done
(($(code_count ytu.okul@std.yildiz.edu.tr) == 0 && $(code_count Ytu.Okul@STD.yildiz.edu.tr) == 0)) \
  || fail 'a code went to the School e-mail of an account with a Primary e-mail'
school_only=$(person school-only '' '{"schoolEmail":["only.okul@std.yildiz.edu.tr"]}')
link_ytu "$school_only"
open_code_page school-only
ask_code school-only
code=$(await_code only.okul@std.yildiz.edu.tr 0)
CODES+=("$code")
type_code "$code"
finish
[[ $LANDED == app ]] || fail "the School e-mail code did not sign in ($(page_summary))"
# The Club e-mail (ortak-kutu 29) is an identifier too, and never where a code goes: the Primary
# e-mail, or without one the School e-mail of a Verified YTÜ account.
club_email_write "$REALM" "$ytu" kod.kulup@yildizskylab.com
club_email_write "$REALM" "$school_only" kod.okullu@yildizskylab.com
open_code_page club-primary
before=$(code_count ytu.personal@example.invalid)
ask_code Kod.Kulup@YildizSkyLab.com
code=$(await_code ytu.personal@example.invalid "$before")
CODES+=("$code")
type_code "$code"
finish
[[ $LANDED == app ]] || fail "the Club e-mail code did not sign in ($(page_summary))"
open_code_page club-school
before=$(code_count only.okul@std.yildiz.edu.tr)
ask_code kod.okullu@yildizskylab.com
code=$(await_code only.okul@std.yildiz.edu.tr "$before")
CODES+=("$code")
type_code "$code"
finish
[[ $LANDED == app ]] || fail "the Club e-mail code without a Primary e-mail did not sign in ($(page_summary))"
skynotify_records | jq -s -e '[.[] | select(.event == "mail_task" and ((.recipient_email // "") | ascii_downcase | endswith("@yildizskylab.com")))] | length == 0' >/dev/null \
  || fail 'a code went to a Club e-mail'
(($(mail_count kod.kulup@yildizskylab.com) == 0 && $(mail_count kod.okullu@yildizskylab.com) == 0)) \
  || fail 'a code reached a Club e-mail through the SMTP fallback'
printf '    School and Personal e-mail as identifiers -> the Primary e-mail; no Primary -> the School e-mail; the Club e-mail the same, never to itself\n'

# ---------------------------------------------------------------------------------------------------
stage 'an address that names nobody'
open_code_page known
ask_code ada@example.invalid
known_page=$(page_shape)
open_code_page nobody
ask_code nobody@example.invalid
nobody_page=$(page_shape)
[[ $known_page == *'id="kc-email-code-form"'* && $known_page == *'data-sky-email-code-resend-after="fresh"'* ]] \
  || fail "the code page has not the expected shape ($known_page)"
[[ $known_page == "$nobody_page" ]] || { printf 'known:  %s\nnobody: %s\n' "$known_page" "$nobody_page" >&2; fail 'the page tells an unknown address apart'; }
sleep 5
(($(code_count nobody@example.invalid) == 0 && $(mail_count nobody@example.invalid) == 0)) \
  || fail 'a code was mailed for an address that names nobody'
printf '    same page (ids, data attributes) for a known and an unknown address; nothing mailed to the unknown one\n'

# ---------------------------------------------------------------------------------------------------
stage 'a person whose Account erasure runs'
erased=$(person erased erased@example.invalid)
closed=$(person closed closed@example.invalid)
# core's disable_identity: exactly {"enabled":false} and the erasure header (core-backend
# internal/identity/keycloak.go DisableUser); an administrator's disable has no header.
kcadm_rest_token
status=$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' --request PUT \
  -H @"$KCADM_REST_DIR/header" -H 'Content-Type: application/json' -H 'X-Sky-Account-Erasure: disable_identity' \
  --data-binary '{"enabled":false}' "$BASE_URL/admin/realms/$REALM/users/$erased")
[[ $status == 204 ]] || fail "core's disable returned HTTP $status"
kcadm update "users/$closed" -r "$REALM" -s enabled=false
kcadm get "users/$erased" -r "$REALM" \
  | jq -e '.enabled == false and (.attributes.skyAccountErasureDisabledAt[0] // "" | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$"))' >/dev/null \
  || fail "core's disable left no erasure mark"
kcadm get "users/$closed" -r "$REALM" \
  | jq -e '.enabled == false and ((.attributes // {}) | has("skyAccountErasureDisabledAt") | not)' >/dev/null \
  || fail "an administrator's disable left an erasure mark"
# The mark under the realm's ADMIN_VIEW policy: Admin REST cannot write or change it (refused or
# ignored), and a whole-representation PUT, with or without it in the attributes, keeps it.
mark=$(kcadm get "users/$erased" -r "$REALM" | jq -r '.attributes.skyAccountErasureDisabledAt[0]')
admin_put() { # admin_put USER_ID JQ_EDIT: the user as read, edited, PUT back; prints the HTTP status
  local body
  body=$(kcadm get "users/$1" -r "$REALM" | jq -c "$2")
  kcadm_rest_token
  curl --silent --show-error --output /dev/null --write-out '%{http_code}' --request PUT \
    -H @"$KCADM_REST_DIR/header" -H 'Content-Type: application/json' \
    --data-binary "$body" "$BASE_URL/admin/realms/$REALM/users/$1"
}
status=$(admin_put "$closed" '.attributes = ((.attributes // {}) + {skyAccountErasureDisabledAt: ["2026-01-01T00:00:00Z"]})')
[[ $status == 204 || $status == 400 ]] || fail "writing the mark through Admin REST returned HTTP $status"
kcadm get "users/$closed" -r "$REALM" | jq -e '(.attributes // {}) | has("skyAccountErasureDisabledAt") | not' >/dev/null \
  || fail 'Admin REST wrote an erasure mark'
status=$(admin_put "$erased" '.attributes.skyAccountErasureDisabledAt = ["2026-01-01T00:00:00Z"]')
[[ $status == 204 || $status == 400 ]] || fail "changing the mark through Admin REST returned HTTP $status"
status=$(admin_put "$erased" '.firstName = "Silinen"')
[[ $status == 204 ]] || fail "a whole-representation PUT of a person being erased returned HTTP $status"
status=$(admin_put "$erased" 'del(.attributes.skyAccountErasureDisabledAt)')
[[ $status == 204 || $status == 400 ]] || fail "a PUT without the mark returned HTTP $status"
kcadm get "users/$erased" -r "$REALM" \
  | jq -e --arg mark "$mark" '.enabled == false and .firstName == "Silinen" and .attributes.skyAccountErasureDisabledAt == [$mark]' >/dev/null \
  || fail 'an Admin REST PUT changed or removed the erasure mark'
for who in erased@example.invalid closed; do
  open_code_page "disabled-$who"
  ask_code "$who"
  [[ $(page_shape) == "$known_page" ]] || { printf 'known: %s\nthis:  %s\n' "$known_page" "$(page_shape)" >&2; fail "the page tells '$who' apart"; }
done
for _ in $(seq 1 30); do
  (($(notice_count erased@example.invalid) > 0)) && break
  sleep 1
done
(($(notice_count erased@example.invalid) == 1)) || fail 'no erasure notice reached SkyNotify'
skynotify_records | jq -s -c --arg to erased@example.invalid \
  '[.[] | select(.event == "mail_task" and .template_key == "account.deletion-in-progress" and .recipient_email == $to)] | last' \
  | jq -e '.missing_variables == [] and (.roles | index("skynotify:mails:send")) != null
      and .recipient_full_name == ""
      and (.body_variables | .code == "" and .link == "" and .purpose == "" and .firstName == "" and .username == ""
        and .subjectKey == "skyAccountErasureNoticeSubject")' >/dev/null \
  || fail 'the erasure notice carries a name, a code or a link, or has the wrong subject'
# Within the hour: the same page again, no second notice.
open_code_page erased-again
ask_code erased
[[ $(page_shape) == "$known_page" ]] || fail 'the page tells a second request for an account being erased apart'
sleep 5
(($(notice_count erased@example.invalid) == 1)) || fail 'a second erasure notice within the hour'
(($(code_count erased@example.invalid) == 0 && $(mail_count erased@example.invalid) == 0)) \
  || fail 'a code was mailed to an account being erased'
(($(notice_count closed@example.invalid) == 0 && $(code_count closed@example.invalid) == 0 && $(mail_count closed@example.invalid) == 0)) \
  || fail "the account an administrator disabled was mailed"
printf '    an account being erased: the same page, one deletion notice an hour through SkyNotify; an administrator-disabled one: nothing\n'

# ---------------------------------------------------------------------------------------------------
stage 'the code works only where it was asked for'
person bea bea@example.invalid >/dev/null
open_code_page bea-first
first_jar=$JAR
ask_code bea
first_action=$(form_action kc-email-code-form)
code=$(await_code bea@example.invalid 0)
CODES+=("$code")
open_code_page bea-second
ask_code nobody@example.invalid
type_code "$code"
[[ $LANDED != app ]] || fail 'a code worked in another browser'
expect_error kc-email-code-form wrong_code 'a code from another browser'
JAR=$first_jar
follow "$JAR" "$first_action" --data-urlencode "code=$code" --data-urlencode sky-email-code-action=verify
finish
[[ $LANDED == app ]] || fail "the other browser's attempt cost this one its code ($(page_summary))"
printf '    a code from one browser is a wrong code in another and still works where it was asked for\n'

# ---------------------------------------------------------------------------------------------------
stage 'five wrong codes, and a locked person'
cem=$(person cem cem@example.invalid)
open_code_page cem
ask_code cem
code=$(await_code cem@example.invalid 0)
CODES+=("$code")
for attempt in 1 2 3 4; do
  type_code "$(other_code "$code")"
  expect_error kc-email-code-form wrong_code "wrong code $attempt"
done
type_code "$(other_code "$code")"
expect_error kc-email-code-identifier-form too_many_tries 'the fifth wrong code'
follow "$JAR" "$LAST_CODE_ACTION" --data-urlencode "code=$code" --data-urlencode sky-email-code-action=verify
[[ $LANDED != app ]] || fail 'the right code worked after five wrong ones'
kcadm get events -r "$REALM" -q type=LOGIN_ERROR -q "user=$cem" \
  | jq -e 'length >= 5 and all(.[]; .details.sky_method == "email_code" and .ipAddress == null and (.details.username // "") == "")' >/dev/null \
  || fail 'the wrong-code events name the IP or the typed identifier, or are missing'
dila=$(person dila dila@example.invalid)
open_code_page dila
ask_code dila
code=$(await_code dila@example.invalid 0)
CODES+=("$code")
# Two failures within quickLoginCheckMilliSeconds lock the person for minimumQuickLoginWaitSeconds.
type_code "$(other_code "$code")"
type_code "$(other_code "$code")"
for _ in $(seq 1 20); do
  kcadm get "attack-detection/brute-force/users/$dila" -r "$REALM" | jq -e '.disabled == true' >/dev/null && break
  sleep 1
done
kcadm get "attack-detection/brute-force/users/$dila" -r "$REALM" | jq -e '.disabled == true' >/dev/null \
  || fail 'wrong codes did not reach the brute-force protector'
type_code "$code"
[[ $LANDED != app ]] || fail 'a locked person signed in with the right code'
expect_error kc-email-code-identifier-form account_locked 'the right code of a locked person'
printf '    five wrong codes kill the code; failures count toward the lock; a locked person is refused\n'

# ---------------------------------------------------------------------------------------------------
stage 'sending budgets'
eda=$(person eda eda@example.invalid)
pages=()
for attempt in 1 2 3 4; do
  open_code_page "eda-$attempt"
  ask_code eda
  pages+=("$(page_shape)")
done
[[ ${pages[3]} == "${pages[0]}" ]] || fail 'the fourth request shows another page'
sleep 5
(($(code_count eda@example.invalid) == 3)) || fail "the address got $(code_count eda@example.invalid) codes in a quarter hour, not 3"
kcadm get events -r "$REALM" -q type=LOGIN_ERROR -q "user=$eda" \
  | jq -e 'any(.[]; .details.sky_email_code == "rate_limited_address")' >/dev/null || fail 'no event for the address budget'
alarm_subjects() { # alarm_subjects ADDRESS: the alarm mail tasks SkyNotify got for the address, by subjectKey
  skynotify_records | jq -s -c --arg to "$1" \
    '[.[] | select(.event == "mail_task" and .template_key == "keycloak.login-code-alarm" and .recipient_email == $to)
      | .body_variables.subjectKey] | sort'
}
for _ in $(seq 1 30); do
  [[ $(alarm_subjects "$ALARM_TO") == '["skyLoginCodeAlarmFullSubject","skyLoginCodeAlarmHalfSubject"]' ]] && break
  sleep 1
done
for address in "$ALARM_TO" ops2@example.invalid; do
  [[ $(alarm_subjects "$address") == '["skyLoginCodeAlarmFullSubject","skyLoginCodeAlarmHalfSubject"]' ]] \
    || fail "a member of /ADMIN did not get the half and full alarms through SkyNotify: $(alarm_subjects "$address")"
done
[[ $(alarm_subjects ops-off@example.invalid) == '[]' ]] || fail 'a disabled member of /ADMIN got the alarm'
(($(skynotify_records | jq -s '[.[] | select(.event == "mail_task" and .template_key == "keycloak.login-code-alarm")] | length') == 4)) \
  || fail 'the alarm went to someone outside the enabled members of /ADMIN'
open_code_page after-limit
before=$(code_count ada@example.invalid)
ask_code ada
code=$(await_code ada@example.invalid "$before")
CODES+=("$code")
printf '    a fourth code to one address is not mailed (same page, event); the operator alarm at half and full; codes go on\n'

# ---------------------------------------------------------------------------------------------------
stage 'the wrong-code ceiling of an account'
# Security review K2: WRONG_CEILING wrong codes in a day, then no code is mailed to the account, the
# page stays the same, a code mailed before is no longer looked at, and /ADMIN hears it once.
hakan=$(person hakan hakan@example.invalid)
open_code_page hakan-first
ask_code hakan
code=$(await_code hakan@example.invalid 0)
CODES+=("$code")
for attempt in 1 2 3 4 5; do
  type_code "$(other_code "$code")"
done
expect_error kc-email-code-identifier-form too_many_tries 'five wrong codes'
open_code_page hakan-second
ask_code hakan
code=$(await_code hakan@example.invalid 1)
CODES+=("$code")
for _ in $(seq 1 $((WRONG_CEILING - 5))); do
  type_code "$(other_code "$code")"
  expect_error kc-email-code-form wrong_code 'a wrong code up to the ceiling'
done
type_code "$code"
[[ $LANDED != app ]] || fail 'the right code worked past the ceiling'
expect_error kc-email-code-form wrong_code 'the right code past the ceiling (no account_locked: it was not looked at)'
kcadm get events -r "$REALM" -q type=LOGIN_ERROR -q "user=$hakan" \
  | jq -e '.[0].details.sky_email_code == "wrong_code_ceiling"' >/dev/null || fail 'no wrong_code_ceiling event'
open_code_page hakan-third
ask_code hakan
ceiling_page=$(page_shape)
open_code_page nobody-ceiling
ask_code nobody-ceiling@example.invalid
[[ $ceiling_page == "$(page_shape)" ]] || fail 'the page tells an account past its ceiling apart'
sleep 5
(($(code_count hakan@example.invalid) == 2)) || fail "a code was mailed past the ceiling ($(code_count hakan@example.invalid) mails)"
for _ in $(seq 1 30); do
  [[ $(alarm_subjects "$ALARM_TO") == *skyLoginCodeAlarmCeilingSubject* ]] && break
  sleep 1
done
for address in "$ALARM_TO" ops2@example.invalid; do
  [[ $(alarm_subjects "$address") == '["skyLoginCodeAlarmCeilingSubject","skyLoginCodeAlarmFullSubject","skyLoginCodeAlarmHalfSubject"]' ]] \
    || fail "a member of /ADMIN did not get the ceiling alarm once: $(alarm_subjects "$address")"
done
docker logs "$CONTAINER" >"$STATE_DIR/server.log" 2>&1
grep -Fq "sky_email_code_wrong_ceiling accounts=1 ceiling=$WRONG_CEILING realm=$REALM" "$STATE_DIR/server.log" \
  || fail 'the ceiling left no log line'
printf '    %s wrong codes: no further code mailed (same page), the right code of a mailed one is not looked at, one alarm to /ADMIN\n' "$WRONG_CEILING"

# ---------------------------------------------------------------------------------------------------
stage 'SkyNotify refuses: the SMTP fallback'
person fallback skynotify-fallback@example.invalid >/dev/null
open_code_page fallback
before=$(mail_count skynotify-fallback@example.invalid)
ask_code fallback
code=$(await_smtp_code skynotify-fallback@example.invalid "$before")
CODES+=("$code")
type_code "$code"
finish
[[ $LANDED == app ]] || fail "the code from the SMTP fallback did not sign in ($(page_summary))"
docker logs "$CONTAINER" >"$STATE_DIR/server.log" 2>&1
grep -Fq 'skynotify_fallback reason=unavailable template=keycloak.login-code' "$STATE_DIR/server.log" \
  || fail 'the fallback left no skynotify_fallback line'
! grep -Eq 'skynotify_fallback reason=(config|token|disabled)' "$STATE_DIR/server.log" \
  || fail 'a mail fell back for want of a token or a configuration (the background send lost the request)'
printf '    SkyNotify refused: the code still came through SMTP (no link, not in the subject) and signed in; no config/token fallbacks\n'

# ---------------------------------------------------------------------------------------------------
stage 'TOTP after the code'
totp_person=$(jq -n --arg password "$PASSWORD" --arg secret "$OTP_SECRET" '{
    username: "fikret", enabled: true, emailVerified: true, firstName: "Kod", lastName: "TOTP", email: "fikret@example.invalid",
    credentials: [{type: "password", value: $password, temporary: false},
      {type: "otp", userLabel: "lbec fixture authenticator", secretData: ({value: $secret} | tojson),
       credentialData: ({subType: "totp", digits: 6, counter: 0, period: 30, algorithm: "HmacSHA1"} | tojson)}]}' \
  | kcadm create users -r "$REALM" -i -f -)
open_code_page fikret
ask_code fikret
code=$(await_code fikret@example.invalid 0)
CODES+=("$code")
type_code "$code"
on_form kc-otp-login-form || fail "a person with TOTP was not asked for it after the code ($(page_summary))"
follow "$JAR" "$(form_action kc-otp-login-form)" --data-urlencode "otp=$(node "$SCRIPT_DIR/totp-code.mjs" "$(base32 "$OTP_SECRET")")"
finish
[[ $LANDED == app ]] || fail "TOTP after the code did not reach the application ($(page_summary))"
login_events "$totp_person" | jq -e '.[0].details.sky_method == "email_code"' >/dev/null \
  || fail 'the LOGIN event after TOTP does not say sky_method=email_code'
printf '    a person with TOTP types it after the code; the LOGIN event still says sky_method=email_code\n'

# ---------------------------------------------------------------------------------------------------
stage 'the OTP after the code turned off in the Admin Console'
# Security review K1: the drift stops a release (exit 3) and, until it is repaired, the code itself
# refuses a person with TOTP.
set_requirement "$SUBFLOW" "$OTP_SUBFLOW" DISABLED
output=$(reconcile "$SCOPED_CONFIG" 3)
grep -Fq "WARNING: subflow '$SUBFLOW' of flow '$FLOW' runs without all its parts ($STEP REQUIRED, subflow '$OTP_SUBFLOW' DISABLED," <<<"$output" \
  || { printf '%s\n' "$output" >&2; fail 'keep did not warn about the OTP subflow'; }
expect_line "$output" "E-mail code sign-in is reconciled except the OTP after the code (subflow '$SUBFLOW' of flow '$FLOW' runs without all its parts); run again with KEYCLOAK_EMAIL_CODE_LOGIN=on (or off), or fix the subflow in the Admin Console" \
  'keep did not stop on the drift'
open_code_page fikret-drift
before=$(code_count fikret@example.invalid)
ask_code fikret
code=$(await_code fikret@example.invalid "$before")
CODES+=("$code")
type_code "$code"
[[ $LANDED != app ]] || fail 'a person with TOTP signed in by the code alone'
on_form kc-otp-login-form && fail 'Keycloak asked for TOTP although the subflow is off'
expect_error kc-email-code-identifier-form unavailable 'the right code of a person with TOTP while the OTP subflow is off'
kcadm get events -r "$REALM" -q type=LOGIN_ERROR -q "user=$totp_person" \
  | jq -e '.[0].details.sky_email_code == "otp_unguarded" and .[0].ipAddress == null' >/dev/null \
  || fail 'no otp_unguarded event'
docker logs "$CONTAINER" >"$STATE_DIR/server.log" 2>&1
grep -Fq "sky_email_code_otp_unguarded realm=$REALM:" "$STATE_DIR/server.log" || fail 'the refusal left no log line'
person gul gul@example.invalid >/dev/null
open_code_page gul-drift
ask_code gul
code=$(await_code gul@example.invalid 0)
CODES+=("$code")
type_code "$code"
finish
[[ $LANDED == app ]] || fail "a person without TOTP lost the code login to the drift ($(page_summary))"
output=$(reconcile "$SCOPED_CONFIG" 0 KEYCLOAK_EMAIL_CODE_LOGIN=on)
expect_line "$output" "[reconcile] e-mail code sign-in of flow '$FLOW': updated (subflow '$OTP_SUBFLOW' DISABLED -> CONDITIONAL)" \
  'on did not repair the OTP subflow'
reconcile "$SCOPED_CONFIG" 0 >/dev/null
open_code_page fikret-repaired
before=$(code_count fikret@example.invalid)
ask_code fikret
code=$(await_code fikret@example.invalid "$before")
CODES+=("$code")
type_code "$code"
on_form kc-otp-login-form || fail "after the repair a person with TOTP was not asked for it ($(page_summary))"
printf '    OTP subflow off: keep warns and exits 3, the code refuses a person with TOTP (otp_unguarded), others sign in; on repairs it\n'

# ---------------------------------------------------------------------------------------------------
stage 'the password form stays one choice away'
open_code_page to-password
follow "$JAR" "$(form_action kc-email-code-identifier-form)" --data-urlencode "authenticationExecution=$PASSWORD_FORM_ID"
on_form kc-form-login || fail "Parolanla gir did not reach the password form ($(page_summary))"
follow "$JAR" "$(form_action kc-form-login)" --data-urlencode username=ada@example.invalid --data-urlencode "password=$PASSWORD" \
  --data-urlencode credentialId=
finish
[[ $LANDED == app ]] || fail "the password login from the code page did not reach the application ($(page_summary))"
printf '    the identifier page switches to the password form; a password login works with the subflow on\n'

# ---------------------------------------------------------------------------------------------------
stage 'stay signed in after a code (sky-stay-signed-in)'
kcadm update "realms/$REALM" -s rememberMe=true >/dev/null
kcadm create authentication/register-required-action -r "$REALM" \
  -b '{"providerId":"sky-stay-signed-in","name":"SKY LAB stay signed in"}' >/dev/null
kcadm update authentication/required-actions/sky-stay-signed-in -r "$REALM" -s enabled=true >/dev/null
ilker=$(person ilker ilker@example.invalid)
open_code_page ilker
ask_code ilker
code=$(await_code ilker@example.invalid 0)
CODES+=("$code")
type_code "$code"
finish
on_form kc-stay-signed-in-form || fail "a code sign-in was not asked whether to stay signed in ($(page_summary))"
follow "$JAR" "$(form_action kc-stay-signed-in-form)" --data-urlencode sky-stay-signed-in=yes
[[ $LANDED == app ]] || fail "the answer did not reach the application ($(page_summary))"
login_events "$ilker" | jq -e '.[0].details | .sky_method == "email_code" and .remember_me == "true" and .sky_stay_signed_in == "yes"' \
  >/dev/null || fail 'the LOGIN event after the question lost sky_method or the remember-me answer'
kcadm update authentication/required-actions/sky-stay-signed-in -r "$REALM" -s enabled=false >/dev/null
printf '    a code sign-in is asked to stay signed in (remember-me session); the LOGIN event keeps sky_method=email_code\n'

# ---------------------------------------------------------------------------------------------------
stage 'the server log'
remote=$(login_events "$ada" | jq -r '.[0].ipAddress // ""')
docker logs "$CONTAINER" >"$STATE_DIR/server.log" 2>&1
for code in "${CODES[@]}"; do
  ! grep -Fq "$code" "$STATE_DIR/server.log" || fail 'a code reached the server log'
done
for address in ada@example.invalid ytu.personal@example.invalid ytu.okul@std.yildiz.edu.tr only.okul@std.yildiz.edu.tr \
  nobody@example.invalid bea@example.invalid cem@example.invalid dila@example.invalid eda@example.invalid fikret@example.invalid \
  skynotify-fallback@example.invalid hakan@example.invalid gul@example.invalid ilker@example.invalid \
  erased@example.invalid closed@example.invalid kod.kulup@yildizskylab.com kod.okullu@yildizskylab.com; do
  ! grep -Fiq "$address" "$STATE_DIR/server.log" || fail 'an address of the run reached the server log'
done
[[ -n $remote ]] || fail 'no client IP in the LOGIN event to look for'
! grep -Fq "$remote" "$STATE_DIR/server.log" || fail "the client's IP reached the server log"
grep -Fq "sky_email_code_budget level=half daily_limit=$DAILY_LIMIT realm=$REALM" "$STATE_DIR/server.log" \
  || fail 'the alarm left no log line'
printf '    no code, no address of the run and not the client IP in the log; the alarm line is there\n'

# ---------------------------------------------------------------------------------------------------
stage 'off, on, a cut run and a refusal'
output=$(reconcile "$SCOPED_CONFIG" 0 KEYCLOAK_EMAIL_CODE_LOGIN=off)
expect_line "$output" "[reconcile] e-mail code sign-in of flow '$FLOW': updated (subflow '$SUBFLOW' ALTERNATIVE -> DISABLED)" 'off did not turn the subflow off'
JAR="$STATE_DIR/off.cookies"
rm -f "$JAR"
follow "$JAR" "$(auth_url)"
follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "authenticationExecution=$STEP_ID"
on_form kc-email-code-identifier-form && fail 'Keycloak still offered the e-mail code after off'
output=$(reconcile "$SCOPED_CONFIG" 0 KEYCLOAK_EMAIL_CODE_LOGIN=off)
expect_line "$output" "[reconcile] e-mail code sign-in of flow '$FLOW': unchanged (subflow '$SUBFLOW' DISABLED)" 'a second off changed something'
offer_id=$(flow "$FLOW" | jq -r --arg subflow "$SUBFLOW" '
  (map(.authenticationFlow == true and .displayName == $subflow) | index(true)) as $at | .[$at + 5].id')
kcadm delete "authentication/executions/$offer_id" -r "$REALM" >/dev/null
output=$(reconcile "$SCOPED_CONFIG" 0 KEYCLOAK_EMAIL_CODE_LOGIN=on)
expect_line "$output" "[reconcile] e-mail code sign-in of flow '$FLOW': updated (added passkey-offer-authenticator; passkey-offer-authenticator DISABLED -> REQUIRED; subflow '$SUBFLOW' DISABLED -> ALTERNATIVE)" \
  'on did not finish a cut subflow'
open_code_page back-on
set_requirement "$FORMS" webauthn-authenticator-passwordless REQUIRED
flow_before=$(flow "$FLOW" | jq -S -c .)
output=$(reconcile "$SCOPED_CONFIG" 1 KEYCLOAK_EMAIL_CODE_LOGIN=off)
grep -Fq 'webauthn-authenticator-passwordless next to the password form'"'"'s subflow is REQUIRED: an ALTERNATIVE beside it would never run' <<<"$output" \
  || { printf '%s\n' "$output" >&2; fail 'a REQUIRED neighbour was not refused'; }
[[ $(flow "$FLOW" | jq -S -c .) == "$flow_before" ]] || fail 'the refused run wrote something'
output=$(reconcile "$SCOPED_CONFIG" 3)
grep -Fq "WARNING: e-mail code sign-in of flow '$FLOW' could not be planned (webauthn-authenticator-passwordless next to the password form's subflow is REQUIRED" <<<"$output" \
  || { printf '%s\n' "$output" >&2; fail 'keep did not report the flow it could not plan'; }
expect_line "$output" "E-mail code sign-in is reconciled except the OTP after the code (flow '$FLOW' holds $STEP but could not be planned); run again with KEYCLOAK_EMAIL_CODE_LOGIN=on (or off), or fix the subflow in the Admin Console" \
  'keep did not stop on a flow it cannot vouch for'
set_requirement "$FORMS" webauthn-authenticator-passwordless ALTERNATIVE
printf '    off turns it off (and Keycloak stops offering it); on finishes a cut subflow and turns it back on; a REQUIRED neighbour is refused (keep warns and exits 3)\n'

# ---------------------------------------------------------------------------------------------------
stage "a realm bound to Keycloak's built-in browser flow"
SANDBOX=e-skylab-sandbox
kcadm create realms -s "realm=$SANDBOX" -s enabled=true -s loginWithEmailAllowed=true >/dev/null
kcadm create clients -r "$SANDBOX" -s "clientId=$APP" -s publicClient=true -s standardFlowEnabled=true \
  -s directAccessGrantsEnabled=false -s "redirectUris=[\"$APP_REDIRECT\"]" >/dev/null
# The sandbox realm has no reconciler identity: an operator session (here the administrator's) runs the step.
RECONCILE_REALM=$SANDBOX
output=$(reconcile "$ADMIN_CONFIG" 0)
expect_line "$output" "[reconcile] e-mail code sign-in of flow 'browser': unchanged (Keycloak's built-in flow)" \
  'keep did not report the built-in flow'
output=$(reconcile "$ADMIN_CONFIG" 1 KEYCLOAK_EMAIL_CODE_LOGIN=on)
grep -Fq "Realm $SANDBOX is bound to Keycloak's built-in browser flow 'browser', which cannot be edited; nothing was changed" <<<"$output" \
  || { printf '%s\n' "$output" >&2; fail 'on was not refused on the built-in flow'; }
# Runbook §29, sandbox: copy the built-in flow under production's name, bind the realm to it, then on.
kcadm create authentication/flows/browser/copy -r "$SANDBOX" -s "newName=$FLOW" >/dev/null
kcadm update "realms/$SANDBOX" -s "browserFlow=$FLOW" >/dev/null
output=$(reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EMAIL_CODE_LOGIN=on)
grep -Fq "[reconcile] e-mail code sign-in of flow '$FLOW': updated (added subflow '$SUBFLOW' to '$FLOW' at priority " <<<"$output" \
  || { printf '%s\n' "$output" >&2; fail 'on did not add the subflow to the copied flow'; }
output=$(reconcile "$ADMIN_CONFIG" 0 KEYCLOAK_EMAIL_CODE_LOGIN=on)
expect_line "$output" "[reconcile] e-mail code sign-in of flow '$FLOW': unchanged (subflow '$SUBFLOW' ALTERNATIVE)" \
  'a second on changed the copied flow'
RECONCILE_REALM=$REALM
sandbox_step=$(kcadm get "authentication/flows/${FLOW// /%20}/executions" -r "$SANDBOX" \
  | jq -er --arg step "$STEP" '[.[] | select(.providerId == $step)] | if length == 1 then .[0].id else error("not one") end')
JAR="$STATE_DIR/sandbox.cookies"
rm -f "$JAR"
follow "$JAR" "$(printf '%s/realms/%s/protocol/openid-connect/auth?client_id=%s&response_type=code&scope=openid&redirect_uri=%s&state=s%s' \
  "$BASE_URL" "$SANDBOX" "$APP" "$(jq -rn --arg u "$APP_REDIRECT" '$u | @uri')" "$RANDOM")"
on_form kc-form-login || fail "the copied flow does not start at the password form ($(page_summary))"
follow "$JAR" "$(form_action kc-form-login)" --data-urlencode "authenticationExecution=$sandbox_step"
on_form kc-email-code-identifier-form || fail "the copied flow does not offer the e-mail code ($(page_summary))"
printf "    built-in flow: keep reports, on refused; after copy and binding (runbook §29) on adds the subflow and the login page offers it\n"

# ---------------------------------------------------------------------------------------------------
# themed_page: the pageId and the kcContext of the SKY LAB theme's page in BODY (THEMED_PAGE_ID,
# THEMED_CONTEXT as JSON); Keycloakify writes the context as a script literal.
themed_page() {
  THEMED_PAGE_ID=$(grep -Eo 'kcContext\.pageId = "[^"]+"' <<<"$BODY" | head -n 1 | sed -E 's/.*"([^"]+)"$/\1/' || true)
  THEMED_CONTEXT=$(node -e '
    const html = require("fs").readFileSync(0, "utf8");
    const marker = "const kcContext = ";
    const start = html.indexOf(marker);
    const end = html.indexOf("kcContext.keycloakifyVersion", start);
    if (start < 0 || end < 0) process.exit(3);
    const literal = html.slice(start + marker.length, end).trim().replace(/;$/, "");
    process.stdout.write(JSON.stringify(new Function("return (" + literal + ");")()));' <<<"$BODY") \
    || fail "the page is not a SKY LAB theme page ($(page_summary))"
}

if [[ -n $THEME_JAR ]]; then
  stage 'the SKY LAB login theme'
  kcadm update "realms/$REALM" -s loginTheme=e-skylab-theme >/dev/null
  JAR="$STATE_DIR/themed.cookies"
  rm -f "$JAR"
  follow "$JAR" "$(auth_url)"
  themed_page
  [[ $THEMED_PAGE_ID == login.ftl ]] || fail "the themed sign-in did not start at login.ftl ($THEMED_PAGE_ID)"
  jq -e --arg step "$STEP_ID" --arg password "$PASSWORD_FORM_ID" '
      [.auth.authenticationSelections[]? | {authExecId, displayName}] as $offered
      | ($offered | any(. == {authExecId: $step, displayName: "sky-email-code-display-name"}))
        and ($offered | any(. == {authExecId: $password, displayName: "sky-username-password-form-display-name"}))' \
    <<<"$THEMED_CONTEXT" >/dev/null \
    || fail "the login page's kcContext does not offer the step and the password form as the theme looks for them"
  follow "$JAR" "$(jq -r '.url.loginAction' <<<"$THEMED_CONTEXT")" --data-urlencode "authenticationExecution=$STEP_ID"
  themed_page
  [[ $THEMED_PAGE_ID == sky-email-code.ftl ]] || fail "the switch did not render the themed sky-email-code.ftl ($THEMED_PAGE_ID)"
  jq -e '.skyEmailCodeStage == "identifier" and .skyEmailCodeMinutes == "10"
      and ([.auth.authenticationSelections[]? | .displayName] | index("sky-username-password-form-display-name")) != null' \
    <<<"$THEMED_CONTEXT" >/dev/null || fail 'the themed identifier stage lacks its attributes or the password switch'
  person hale hale@example.invalid >/dev/null
  follow "$JAR" "$(jq -r '.url.loginAction' <<<"$THEMED_CONTEXT")" --data-urlencode username=hale \
    --data-urlencode sky-email-code-action=send
  themed_page
  jq -e '.skyEmailCodeStage == "code" and .skyEmailCodeIdentifier == "hale" and (.skyEmailCodeResendAfter | tonumber) >= 59 and (.skyEmailCodeResendAfter | tonumber) <= 60
      and (has("skyEmailCodeError") | not)' <<<"$THEMED_CONTEXT" >/dev/null \
    || fail "the themed code stage lacks the identifier or the resend wait: $(jq -c '{skyEmailCodeStage, skyEmailCodeResendAfter}' <<<"$THEMED_CONTEXT")"
  code=$(await_code hale@example.invalid 0)
  follow "$JAR" "$(jq -r '.url.loginAction' <<<"$THEMED_CONTEXT")" --data-urlencode "code=$(other_code "$code")" \
    --data-urlencode sky-email-code-action=verify
  themed_page
  jq -e '.skyEmailCodeError == "wrong_code" and .skyEmailCodeAttemptsLeft == "4"' <<<"$THEMED_CONTEXT" >/dev/null \
    || fail 'the themed page does not get the wrong code and the tries left'
  follow "$JAR" "$(jq -r '.url.loginAction' <<<"$THEMED_CONTEXT")" --data-urlencode "code=$code" \
    --data-urlencode sky-email-code-action=verify
  while [[ $LANDED == page ]]; do
    themed_page
    case $THEMED_PAGE_ID in
      passkey-offer.ftl) follow "$JAR" "$(jq -r '.url.loginAction' <<<"$THEMED_CONTEXT")" --data-urlencode passkey-choice=no ;;
      sky-stay-signed-in.ftl) follow "$JAR" "$(jq -r '.url.loginAction' <<<"$THEMED_CONTEXT")" --data-urlencode sky-stay-signed-in=no ;;
      *) fail "the themed code sign-in stopped at $THEMED_PAGE_ID" ;;
    esac
  done
  kcadm update "realms/$REALM" -s loginTheme= >/dev/null
  printf '    SKY LAB theme: login.ftl offers the step under sky-email-code-display-name; the themed page gets stage, identifier, wait and errors; the code signs in\n'
fi

HARNESS_COMPLETE=1
printf 'login-by-email-code: all checks passed\n'
