#!/usr/bin/env bash
# What a change to config/ would write to the realm, compared with the lines the change itself carries
# (config/beklenen/README.md). Starts this repository's image (KEYCLOAK_TEST_IMAGE) with an empty
# PostgreSQL and a realm e-skylab built from tests/fixture-realm.json, brings it to the state BASE's
# config/ leaves (a released realm: BASE's own dry run afterwards is the baseline), then dry runs the
# working tree's config/ (KEYCLOAK_RECONCILE_CHECK=true, nothing is written) and keeps the lines the
# baseline does not have.
#
#   tests/expected-reconcile-lines.sh compare BASE [RULE_COMMIT]
#       compares them with the config/beklenen/*.txt files added or changed since BASE. RULE_COMMIT is
#       the pull request's own head: a branch cut before the rule (no config/beklenen/README.md in it)
#       gets a warning instead of a failure when it carries no file.
#   tests/expected-reconcile-lines.sh print BASE
#       only prints them (a release: BASE is production).
#
# The steps are the ones a release runs: the whole reconciliation with the reconciler identity, and the
# operator steps in STEPS (sandbox-skyapp in a small realm e-skylab-sandbox). What a script outside them
# would write is not seen here: a change to one, or to a file one reads, gets a warning (unseen_scripts).
# Requires docker, git, jq.
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPOSITORY_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
EXPECTED_DIR=config/beklenen
STEPS=(tam core-roles service-roles role-groups leader-app-roles broker-flows default-roles retired-clients sandbox-skyapp)
# Files of config/ the steps run in full, or that write to no realm; every other script there is one an
# operator runs on its own.
COVERED=(reconcile-account-center.sh reconcile-session.sh ReconcileSession.java ReconcileJson.java account-center-origin.sh
  role-groups.sh leader-app-roles.sh preflight-production.sh validate-production-inputs.sh app-assignments-alarm.sh)

usage() {
  printf 'usage: %s compare BASE [RULE_COMMIT] | print BASE\n' "$0" >&2
  exit 2
}
fail() {
  printf 'expected reconcile lines: %s\n' "$1" >&2
  exit 1
}

# The lines of a run that name a change, a withheld write, a warning, or something the realm does not have
# ("unchanged (absent"); not its counts of pending changes. A value of several lines is one line here,
# joined with " ⏎ ". A line is left out by its verdict (the first one after ": " and outside parentheses),
# so a name or a value that holds the word "unchanged" stays. What varies is masked: ids, the dry run's placeholders for
# things it did not create, times, and the number of roles a list has (it differs when two changes ship
# together).
change_lines() {
  awk '
    function flush(  rest) {
      if (line == "") return
      rest = line
      while (sub(/\([^()]*\)/, "", rest)) { }
      rest = index(rest, ": ") ? substr(rest, index(rest, ": ")) : ""
      if (line ~ /^[^ ]+ (would|WARNING:|PROBLEM:) /) print line
      else if (line ~ /^[^ ]+ (CHECK|NOTE|check): / || line ~ /^[^ ]+ realm=.* mode=check / || line ~ /: none \(verified\)$/) { }
      else if (line !~ /: unchanged \(absent/ && match(rest, /unchanged|verified|created|updated|added|attached|detached|deleted|removed|granted|seeded/) \
        && substr(rest, RSTART, RLENGTH) ~ /^(unchanged|verified)$/) { }
      else print line
      line = ""
    }
    /^\[(reconcile|role-groups|leader-app-roles)\] / { flush(); line = $0; next }
    / nothing was written( \([0-9]+ write\(s\) withheld\))?\.$/ { flush(); next }
    line != "" { line = line " ⏎ " $0 }
    END { flush() }' \
    | sed -E -e 's/ \([0-9]+( resource roles)?\):/ (<n>\1):/' \
      -e 's/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/<id>/g' \
      -e 's/checked-not-created-[A-Za-z0-9-]+/<yeni>/g' \
      -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z?/<zaman>/g'
}

# changed_files REPOSITORY BASE FILTER PATH: the files changed from BASE to HEAD, NUL after each (git
# quotes a name with a letter outside ASCII otherwise).
changed_files() {
  git -C "$1" diff -z --no-renames --name-only --diff-filter="$3" "$2" HEAD -- "$4"
}

# unseen_scripts FILE: the scripts of config/ that FILE (a path in config/) is or that read it, and that
# no step here runs. A file no script reads is its own answer.
unseen_scripts() {
  local name=${1##*/} script reader='' found=''
  [[ " ${COVERED[*]} " != *" $name "* ]] || return 0
  [[ $name != *.sh ]] || found=" $name"
  for script in "$REPOSITORY_ROOT"/config/*.sh; do
    [[ ${script##*/} != "$name" ]] || continue
    grep -qF -- "$name" < <(grep -v '^[[:space:]]*#' "$script") || continue
    reader=yes
    [[ " ${COVERED[*]} " == *" ${script##*/} "* ]] || found="$found ${script##*/}"
  done
  [[ -n $reader || -n $found ]] || found=" $name"
  printf '%s' "${found# }"
}

# unseen_warnings FILE...: a warning for each file whose effect on a realm this run does not show in full.
unseen_warnings() {
  local file scripts
  for file in "$@"; do
    scripts=$(unseen_scripts "$file")
    [[ -z $scripts ]] \
      || printf '::warning::%s değişti. Burada koşmayan: %s. Realm'"'"'e yazacakları bu sonuçta görünmez; o betiğin kendi kuru koşusuna bakılır.\n' "$file" "${scripts// /, }"
  done
}

# without_baseline BASELINE LINES: LINES in order, less one copy for each line of BASELINE.
without_baseline() {
  awk 'FILENAME == ARGV[1] { seen[$0]++; next } seen[$0] > 0 { seen[$0]--; next } { print }' "$1" "$2"
}

# expected_lines STEP FILE...: the lines the files give for STEP ("== STEP" opens a section; # and empty
# lines do not count).
expected_lines() {
  local step=$1
  shift
  awk -v step="$step" '/^== / { section = substr($0, 4); next } /^#/ || /^[[:space:]]*$/ { next } section == step { print }' "$@"
}

# check_file FILE: only known sections, no line before the first.
check_file() {
  local section line opened=''
  while IFS= read -r line || [[ -n $line ]]; do
    case $line in
      '#'* | '') ;;
      '== '*)
        section=${line#== }
        [[ " ${STEPS[*]} " == *" $section "* ]] || fail "$1: unknown section '$section' (${STEPS[*]})"
        opened=yes
        ;;
      *) [[ -n $opened ]] || fail "$1: a line before the first section (== ${STEPS[0]})" ;;
    esac
  done <"$REPOSITORY_ROOT/$1"
}

# compare_lines GENERATED_DIR RULE(on|off) FILE...: the verdict, on stdout; returns 1 when the files and
# the generated lines differ. GENERATED_DIR holds one file a step.
compare_lines() {
  local generated=$1 rule=$2 step differs='' total=0 count
  shift 2
  for step in "${STEPS[@]}"; do
    count=$(grep -c . "$generated/$step" || true)
    total=$((total + count))
  done
  if [[ $# == 0 ]]; then
    if [[ $total == 0 ]]; then
      printf 'The steps run here would not change the realm and no expected file is given: nothing to compare.\n'
      return 0
    fi
    printf 'This change would write to the realm and carries no %s/<konu>.txt. Its content:\n\n' "$EXPECTED_DIR"
    print_lines "$generated"
    if [[ $rule == off ]]; then
      printf '\n::warning::Realm değişiyor, %s altında beklenen satır dosyası yok. Bu dal kuraldan önce açıldığı için geçti; içerik koşu özetinde.\n' "$EXPECTED_DIR"
      return 0
    fi
    printf '\n::error::Realm değişiyor, %s altında beklenen satır dosyası yok. İçerik koşu özetinde.\n' "$EXPECTED_DIR"
    return 1
  fi
  for step in "${STEPS[@]}"; do
    # The order of the lines is the script's own business; a line too many, too few or changed is not.
    if ! diff -U0 <(cd "$REPOSITORY_ROOT" && expected_lines "$step" "$@" | LC_ALL=C sort) <(LC_ALL=C sort "$generated/$step") \
      | sed -E '1,2d; /^@@/d' >"$generated/$step.diff"; then
      printf '== %s (- expected by the file, + generated)\n' "$step"
      cat "$generated/$step.diff"
      differs=yes
    fi
  done
  if [[ -n $differs ]]; then
    printf '\nAll generated lines:\n\n'
    print_lines "$generated"
    printf '\n::error::%s altındaki satırlar üretilenle aynı değil. Fark ve üretilen içerik koşu özetinde.\n' "$EXPECTED_DIR"
    return 1
  fi
  printf 'The %s generated line(s) are the ones the files give.\n' "$total"
}

print_lines() {
  local step
  for step in "${STEPS[@]}"; do
    [[ -s $1/$step ]] || continue
    printf '== %s\n' "$step"
    cat "$1/$step"
  done
}

# The comparison against files made up here, without Keycloak.
self_test() {
  local step verdict generated="$1/self-test"
  mkdir -p "$generated"
  for step in "${STEPS[@]}"; do : >"$generated/$step"; done
  expect() {
    local wanted=$1 label=$2 status=0
    shift 2
    verdict=$(compare_lines "$@") || status=$?
    [[ $status == "$wanted" ]] || { printf '%s\n' "$verdict" >&2; fail "self test: $label (exit $status)"; }
  }
  expect 0 'no change, no file' "$generated" on
  printf '[reconcile] would kcadm update clients/<id> (body)\n[reconcile] client x: updated (a)\n' >"$generated/tam"
  expect 1 'a change without a file' "$generated" on
  expect 0 'a change without a file on a branch older than the rule' "$generated" off
  local relative
  relative=$(mktemp "$REPOSITORY_ROOT/tests/.beklenen-self-test.XXXXXX")
  SELF_TEST_FILE=$relative
  printf '# not\n== tam\n[reconcile] client x: updated (a)\n[reconcile] would kcadm update clients/<id> (body)\n' >"$relative"
  expect 0 'the same lines in another order' "$generated" on "${relative#"$REPOSITORY_ROOT"/}"
  printf '== core-roles\n[reconcile] client x: updated (a)\n' >>"$relative"
  expect 1 'a line in a step that has none' "$generated" on "${relative#"$REPOSITORY_ROOT"/}"
  printf '== tam\n[reconcile] client x: updated (a)\n' >"$relative"
  expect 1 'a missing line' "$generated" on "${relative#"$REPOSITORY_ROOT"/}"
  : >"$generated/tam"
  expect 1 'a file for a change that writes nothing' "$generated" on "${relative#"$REPOSITORY_ROOT"/}"
  rm -f "$relative"
  SELF_TEST_FILE=''
  printf 'x\nx\ny\n' >"$generated/lines"; printf 'x\n' >"$generated/baseline"
  [[ $(without_baseline "$generated/baseline" "$generated/lines" | tr '\n' ' ') == 'x y ' ]] || fail 'self test: baseline'
  : >"$generated/baseline"
  [[ $(without_baseline "$generated/baseline" "$generated/lines" | tr '\n' ' ') == 'x x y ' ]] || fail 'self test: empty baseline'
  # masks WANTED LINE...: what change_lines makes of the lines (a wanted "" is none).
  masks() {
    local wanted=$1 got
    shift
    got=$(printf '%s\n' "$@" | change_lines)
    [[ $got == "$wanted" ]] || { printf '%s\n' "$got" >&2; fail "self test: masks: $wanted"; }
  }
  masks '[reconcile] b/<id>: updated (t=<zaman>)' '[reconcile] a: unchanged' '[reconcile] check: 1 change(s) pending; nothing was written' \
    '[reconcile] b/0a1b2c3d-0000-4000-8000-000000000000: updated (t=2026-01-02T03:04:05Z)' 'X is checked; nothing was written (2 write(s) withheld).' 'other'
  masks '' '[reconcile] client roles of core (18 resource roles): unchanged' "[reconcile] SkyNotify's old names: none (verified)" \
    '[reconcile] service account x: a:b unchanged (held)' '[reconcile] client y: service account only, verified (a b false)' '[role-groups] realm=x mode=check root=/R'
  masks '[reconcile] client roles of core (<n> resource roles): created (a:b)' '[reconcile] client roles of core (18 resource roles): created (a:b)'
  masks '[reconcile] would kcadm create x (-s description=ilk ⏎ stays unchanged ⏎ son)' \
    '[reconcile] would kcadm create x (-s description=ilk' 'stays unchanged' 'son)' '[reconcile] z: unchanged'
  masks '[reconcile] email verified mapper: updated (x)' '[reconcile] email verified mapper: updated (x)'
  masks '[reconcile] mapper c/m: unchanged (absent; no client c)' '[reconcile] mapper c/m: unchanged (absent; no client c)'

  local repository="$generated/repository" changed=()
  git init -q "$repository"
  mkdir -p "$repository/$EXPECTED_DIR"
  test_commit() { git -C "$repository" add . && git -C "$repository" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m x; }
  test_commit
  : >"$repository/$EXPECTED_DIR/üyelik rolü.txt"
  test_commit
  while IFS= read -r -d '' relative; do changed+=("$relative"); done < <(changed_files "$repository" HEAD^ AMR "$EXPECTED_DIR")
  [[ ${#changed[@]} == 1 && ${changed[0]} == "$EXPECTED_DIR/üyelik rolü.txt" ]] || fail 'self test: a file name outside ASCII'

  [[ -z $(unseen_warnings config/reconcile-account-center.sh config/role-groups.sh config/account-center-user-profile.json) ]] \
    || fail 'self test: a warning for what the steps run'
  [[ $(unseen_scripts config/site-clients.sh) == *site-clients.sh* && $(unseen_scripts config/master-console.json) == master-console.sh \
    && $(unseen_scripts config/reset-email-code-failures.sql) == reset-email-code-failures.sql \
    && $(unseen_scripts config/not-there.sh) == not-there.sh ]] || fail 'self test: scripts the steps do not run'
}

MODE=${1:-}
SELF_TEST_FILE=''
WORK=$(mktemp -d "${TMPDIR:-/tmp}/expected-reconcile-lines.XXXXXX")
NAME=expected-lines-$$
# shellcheck disable=SC2329  # the EXIT trap calls it
cleanup() {
  docker rm -f -v "$NAME-keycloak" "$NAME-postgres" >/dev/null 2>&1 || true
  docker network rm "$NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
  [[ -z $SELF_TEST_FILE ]] || rm -f "$SELF_TEST_FILE"
}
trap 'status=$?; trap - EXIT; cleanup; exit "$status"' EXIT
case $MODE/$# in
  self-test/1) self_test "$WORK"; printf 'The comparison rules hold.\n'; exit 0 ;;
  compare/2 | compare/3 | print/2) ;;
  *) usage ;;
esac
self_test "$WORK"

BASE=$(git -C "$REPOSITORY_ROOT" rev-parse --verify "$2^{commit}")
RULE=on
if [[ -n ${3:-} ]] && ! git -C "$REPOSITORY_ROOT" cat-file -e "$3:$EXPECTED_DIR/README.md" 2>/dev/null; then
  RULE=off
fi
FILES=()
while IFS= read -r -d '' file; do
  [[ $file == *.txt ]] || continue
  check_file "$file"
  FILES+=("$file")
done < <(changed_files "$REPOSITORY_ROOT" "$BASE" AM "$EXPECTED_DIR")
CHANGED=()
while IFS= read -r -d '' file; do
  [[ $file == "$EXPECTED_DIR"/* ]] || CHANGED+=("$file")
done < <(changed_files "$REPOSITORY_ROOT" "$BASE" AMDT config)

IMAGE=${KEYCLOAK_TEST_IMAGE:?set KEYCLOAK_TEST_IMAGE to the already-built image}
POSTGRES_IMAGE=$(sed -nE 's/^[[:space:]]*image: (postgres:.*)$/\1/p' "$SCRIPT_DIR/docker-compose.integration.yml")
PASSWORD=$(openssl rand -hex 16)
CONFIG_SECRET=$(openssl rand -hex 16)
OPERATOR=/tmp/expected-lines-kcadm.config

# The realm: the integration fixture under production's name, with the clients, roles and groups that
# production has and the reconciler does not make (a missing one would only be skipped, and a change to
# it would not be seen). keycloak-mailer and core-erasure stay out: the reconciler only verifies them.
jq '
  def client($id; $extra): {clientId: $id, enabled: true, publicClient: false, standardFlowEnabled: false} + $extra;
  def site($id): client($id; {standardFlowEnabled: true, serviceAccountsEnabled: true,
    redirectUris: ["https://\($id).example.invalid/*"]});
  def roles($names): [$names[] | {name: .}];
  def merge($more): [(. // [])[], $more[]] | unique_by(.name);
  def group($name; $children): {name: $name, subGroups: $children};
  .realm = "e-skylab"
  | .clients += [client("forms"; {serviceAccountsEnabled: true}), site("frontend-main"), site("frontend-arge"),
      client("skycms"; {}), client("place"; {}), client("cloudflare-zero-trust"; {}), client("skycloud"; {})]
  | .roles.client.forms |= merge(roles(["skyforms:access", "skyforms:*", "skyforms:form:manage", "skyforms:response:manage"]))
  | .roles.client.skynotify |= merge(roles(["skynotify:access", "skynotify:templates:read", "skynotify:templates:write",
      "skynotify:lists:read", "skynotify:lists:write", "skynotify:mails:read", "skynotify:mails:write",
      "skynotify:mails:approve", "skynotify:mails:send"]))
  | .roles.client.place |= merge(roles(["place:admin", "place:moderator"]))
  | .roles.client.skycms |= merge(roles(["cms:access", "cms:account:erase"]))
  | .roles.client["cloudflare-zero-trust"] |= merge(roles(["cloudflare:zero-trust:access"]))
  | .roles.client.skycloud |= merge(roles(["skycloud:access", "admin"]))
  | .identityProviders = [{alias: "OBS", providerId: "microsoft", enabled: true,
      config: {clientId: "fixture-client", clientSecret: "fixture-secret", syncMode: "LEGACY"}}]
  | .groups = [group("ADMIN"; [group("handoff-admin-subgroup-fixture"; [])]),
      group("UYELER"; [group("YK"; []), group("DK"; []),
        group("ARGE"; [group("WEBLAB"; [group("LIDERLER"; []), group("KOORDINATORLER"; [])])])])]
' "$SCRIPT_DIR/fixture-realm.json" >"$WORK/realm.json"
chmod 0644 "$WORK/realm.json"

docker network create "$NAME" >/dev/null
docker run -d --name "$NAME-postgres" --network "$NAME" --network-alias postgres --tmpfs /var/lib/postgresql/data \
  -e POSTGRES_DB=keycloak -e POSTGRES_USER=keycloak -e "POSTGRES_PASSWORD=$PASSWORD" "$POSTGRES_IMAGE" >/dev/null
for _ in $(seq 1 60); do
  docker exec "$NAME-postgres" pg_isready -q -h 127.0.0.1 -U keycloak -d keycloak && break
  sleep 1
done
docker run -d --name "$NAME-keycloak" --network "$NAME" \
  -v "$WORK/realm.json:/opt/keycloak/data/import/e-skylab-realm.json:ro" \
  -e KC_HOSTNAME=http://localhost:8080 -e KC_HTTP_ENABLED=true -e KC_DB=postgres \
  -e KC_DB_URL=jdbc:postgresql://postgres:5432/keycloak -e KC_DB_USERNAME=keycloak -e "KC_DB_PASSWORD=$PASSWORD" \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e "KC_BOOTSTRAP_ADMIN_PASSWORD=$PASSWORD" \
  "$IMAGE" start --optimized --import-realm >/dev/null
# The management port listens on the container's loopback only (Dockerfile): bash asks from inside, and
# Quarkus answers 400 there to a request without a local Host.
ready=''
for _ in $(seq 1 90); do
  ready=$(docker exec "$NAME-keycloak" bash -c \
    '{ printf "HEAD /health/ready HTTP/1.0\r\nHost: localhost\r\n\r\n" >&0; IFS= read -r line; printf "%s" "$line"; } 0<>/dev/tcp/127.0.0.1/9000' 2>&1 || true)
  [[ $ready != HTTP/1.?' 200 '* ]] || break
  sleep 2
done
[[ $ready == HTTP/1.?' 200 '* ]] || { docker logs --tail 60 "$NAME-keycloak" >&2; fail "Keycloak did not become ready: $ready"; }

mkdir "$WORK/base" "$WORK/head"
git -C "$REPOSITORY_ROOT" archive "$BASE" config | tar -x -C "$WORK/base"
git -C "$REPOSITORY_ROOT" archive HEAD config | tar -x -C "$WORK/head"
chmod -R a+rX "$WORK/base" "$WORK/head"
docker cp -q "$WORK/base/config" "$NAME-keycloak:/tmp/base-config"
docker cp -q "$WORK/head/config" "$NAME-keycloak:/tmp/head-config"

in_keycloak() {
  docker exec -e KEYCLOAK_ADMIN_URL=http://localhost:8080 -e KEYCLOAK_REALM=e-skylab \
    -e ACCOUNT_CENTER_REQUIRE_PRODUCTION_HOST=true -e KEYCLOAK_RECONCILE_SESSION=required "$@"
}
in_keycloak -e KEYCLOAK_BOOTSTRAP_ADMIN_USERNAME=admin -e "KEYCLOAK_BOOTSTRAP_ADMIN_PASSWORD=$PASSWORD" \
  -e "KEYCLOAK_CONFIG_CLIENT_SECRET=$CONFIG_SECRET" "$NAME-keycloak" bash /tmp/base-config/bootstrap-reconciler.sh >/dev/null
docker exec -e "KC_CLI_PASSWORD=$PASSWORD" "$NAME-keycloak" /opt/keycloak/bin/kcadm.sh config credentials --config "$OPERATOR" \
  --server http://localhost:8080 --realm master --user admin >/dev/null 2>&1

kcadm() {
  local command=$1
  shift
  docker exec -i "$NAME-keycloak" /opt/keycloak/bin/kcadm.sh "$command" --config "$OPERATOR" -r e-skylab "$@"
}
# add_execution PARENT KIND NAME PRIORITY REQUIREMENT: a step (KIND execution, NAME its provider) or a
# subflow (KIND flow, NAME its alias) of the flow PARENT.
add_execution() {
  local path="authentication/flows/${1// /%20}/executions" body
  if [[ $2 == flow ]]; then body=$(jq -nc --arg name "$3" --argjson p "$4" '{alias: $name, type: "basic-flow", priority: $p}')
  else body=$(jq -nc --arg name "$3" --argjson p "$4" '{provider: $name, priority: $p}'); fi
  kcadm create "$path/$2" -b "$body" >/dev/null 2>&1 || fail "the browser flow has no $3"
  body=$(kcadm get "$path" | jq -c --arg name "$3" --arg requirement "$5" \
    'first(.[] | select(.providerId == $name or (.authenticationFlow == true and .displayName == $name))) | {id, requirement: $requirement, priority}')
  kcadm update "$path" -n -b "$body" >/dev/null || fail "the browser flow could not set $3 $5"
}
# Production's browser flow, which the reconciler reads but does not make (docs/v2-identity-reconcile-runbook.md §15).
FLOW='browser plus passkey'
kcadm create authentication/flows -s "alias=$FLOW" -s providerId=basic-flow -s topLevel=true -s builtIn=false >/dev/null 2>&1
add_execution "$FLOW" execution auth-cookie 10 ALTERNATIVE
add_execution "$FLOW" execution identity-provider-redirector 25 ALTERNATIVE
add_execution "$FLOW" flow "$FLOW forms" 30 ALTERNATIVE
add_execution "$FLOW forms" flow 'password flow' 0 ALTERNATIVE
add_execution "$FLOW forms" execution webauthn-authenticator-passwordless 1 ALTERNATIVE
add_execution 'password flow' execution sky-username-password-form 0 REQUIRED
add_execution 'password flow' flow 'conditional 2fa' 1 CONDITIONAL
add_execution 'conditional 2fa' execution conditional-user-configured 0 REQUIRED
add_execution 'conditional 2fa' execution auth-otp-form 1 REQUIRED
add_execution 'password flow' execution passkey-offer-authenticator 2 REQUIRED
docker exec "$NAME-keycloak" /opt/keycloak/bin/kcadm.sh update realms/e-skylab --config "$OPERATOR" -s "browserFlow=$FLOW" >/dev/null
# Its flow after a YTÜ login, in the shape the broker-flows step keeps, bound to the identity provider.
FLOW=post-broker-passkey-offer
kcadm create authentication/flows -s "alias=$FLOW" -s providerId=basic-flow -s topLevel=true -s builtIn=false >/dev/null 2>&1
add_execution "$FLOW" execution passkey-offer-authenticator 0 REQUIRED
kcadm update identity-provider/instances/OBS -s "postBrokerLoginFlowAlias=$FLOW" >/dev/null

# The sandbox realm, for its own step: the resource clients SkyApp's token names, no account-center.
docker exec "$NAME-keycloak" /opt/keycloak/bin/kcadm.sh create realms --config "$OPERATOR" -s realm=e-skylab-sandbox -s enabled=true >/dev/null 2>&1
for client in core skynotify; do
  docker exec "$NAME-keycloak" /opt/keycloak/bin/kcadm.sh create clients --config "$OPERATOR" -r e-skylab-sandbox \
    -s "clientId=$client" -s publicClient=false -s standardFlowEnabled=false >/dev/null 2>&1
done

# run_step CONFIG STEP CHECK LOG [docker exec options]: one step of CONFIG (base or head).
run_step() {
  local config=$1 step=$2 check=$3 log=$4 status=0
  shift 4
  if [[ $step == tam ]]; then
    set -- "$@" -e "KEYCLOAK_CONFIG_CLIENT_SECRET=$CONFIG_SECRET"
  else
    set -- "$@" -e "KEYCLOAK_RECONCILE_ONLY=$step" -e "KEYCLOAK_RECONCILE_KCADM_CONFIG=$OPERATOR"
  fi
  [[ $step != sandbox-* ]] || set -- "$@" -e KEYCLOAK_REALM=e-skylab-sandbox
  # One stream: docker keeps no order between two.
  in_keycloak -e "KEYCLOAK_RECONCILE_CHECK=$check" "$@" "$NAME-keycloak" \
    bash -c 'exec bash "$1" 2>&1' run-step "/tmp/$config-config/reconcile-account-center.sh" >"$log" 2>&1 || status=$?
  [[ $status == 0 ]] || { tail -n 60 "$log" >&2; fail "step $step of the $config config (dry run: $check) exited $status"; }
  printf '%s %s (dry run: %s) finished after %ds\n' "$config" "$step" "$check" "$SECONDS" >&2
}

# The realm features production has on; a full run keeps what it finds (their default is keep).
run_step base tam false "$WORK/base-first.log" -e KEYCLOAK_YTU_FIRST_LOGIN=on -e KEYCLOAK_PERSONAL_EMAIL_OFFER=on \
  -e KEYCLOAK_STAY_SIGNED_IN=on -e KEYCLOAK_EMAIL_CODE_LOGIN=on -e KEYCLOAK_EMAIL_CODE_SIGN_UP=on \
  -e KEYCLOAK_EXISTING_ACCOUNT_PROMPT=on -e KEYCLOAK_AFTER_SIGN_UP=on -e KEYCLOAK_CLUB_PRIMARY_CHANGE=on
for step in "${STEPS[@]:1}"; do run_step base "$step" false "$WORK/base-$step.log"; done
# The steps above made roles the whole reconciliation maps into scopes.
run_step base tam false "$WORK/base-second.log"

mkdir "$WORK/baseline" "$WORK/run" "$WORK/generated"
for step in "${STEPS[@]}"; do
  run_step base "$step" true "$WORK/base-check-$step.log"
  change_lines <"$WORK/base-check-$step.log" >"$WORK/baseline/$step"
  run_step head "$step" true "$WORK/head-check-$step.log"
  change_lines <"$WORK/head-check-$step.log" >"$WORK/run/$step"
  without_baseline "$WORK/baseline/$step" "$WORK/run/$step" >"$WORK/generated/$step"
done
printf 'Lines the fixture realm also gives with the base config (not counted):\n' >&2
print_lines "$WORK/baseline" >&2

status=0
if [[ $MODE == print ]]; then
  print_lines "$WORK/generated" >"$WORK/verdict"
  [[ -s $WORK/verdict ]] || printf 'The steps run here would not change the realm.\n' >"$WORK/verdict"
else
  compare_lines "$WORK/generated" "$RULE" ${FILES[@]+"${FILES[@]}"} >"$WORK/verdict" || status=$?
fi
unseen_warnings ${CHANGED[@]+"${CHANGED[@]}"} >>"$WORK/verdict"
cat "$WORK/verdict"
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  # A line a role description brings is data, not Markdown: indented code.
  { printf '### Realm satırları\n\n'; sed -E -e 's/^::error::/HATA: /' -e 's/^::warning::/UYARI: /' -e 's/^/    /' "$WORK/verdict"; } >>"$GITHUB_STEP_SUMMARY"
fi
exit "$status"
