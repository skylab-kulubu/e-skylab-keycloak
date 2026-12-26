#!/usr/bin/env bash
# The reconciliation session's answers (config/reconcile-session.sh) are read whole on a slow machine
# too: a line that arrives in two parts, the script's one-second read ending between them, is the
# same line. Runs start_session and session_call against a stand-in for the session JVM that writes
# every answer in two parts, more than a second apart. No Keycloak, no JVM, no Docker.
#
# What it proves:
#   - the "ready" line and an "unavailable REASON" line in two parts are read whole;
#   - so are the statuses: 0 is 0, not an empty answer that stops the run; 10 is 10, not 0;
#   - "failed REASON" in two parts stops the run with its whole reason;
#   - a session that dies in the middle of its answer still stops the run at once;
#   - an answer that arrives whole is read as before.
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CONFIG_DIR=$(cd -- "$SCRIPT_DIR/../config" && pwd)
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/check-session-answer.XXXXXX")
trap 'rm -rf -- "$TEST_DIR"' EXIT

fail() {
  printf 'check-session-answer: %s\n' "$1" >&2
  exit 1
}

# A kcadm.sh with the launch line start_session knows, its jar, and the stand-in as its java.
mkdir -p "$TEST_DIR/bin/client/lib"
: >"$TEST_DIR/bin/client/keycloak-admin-cli-26.8.3.jar"
cat >"$TEST_DIR/bin/kcadm.sh" <<'KCADM'
#!/bin/sh
exec "$JAVA" $KC_OPTS -cp $DIRNAME/client/keycloak-admin-cli-26.8.3.jar --add-opens=java.base/java.security=ALL-UNNAMED -Dkc.lib.dir=$DIRNAME/client/lib org.keycloak.client.admin.cli.KcAdmMain "$@"
KCADM

# The protocol of config/ReconcileSession.java: one line into ready, then for each request line
# "TOOL DIR" the output as numbered segments and one line into DIR/done. The answer to a call is its
# third argument (after the command and --config FILE); "|" is where the stand-in waits, "!" where it dies.
cat >"$TEST_DIR/bin/java" <<'JAVA'
#!/usr/bin/env bash
set -Eeuo pipefail
while [[ $1 != ReconcileSession ]]; do shift; done
session=$2
exec {ready}<>"$session/ready" {requests}<>"$session/requests"
answer() { # answer FD TEXT
  if [[ $2 == *'!'* ]]; then
    printf '%s' "${2%%'!'*}" >&"$1"
    exit 1
  fi
  if [[ $2 == *'|'* ]]; then
    printf '%s' "${2%%'|'*}" >&"$1"
    sleep 1.5
  fi
  printf '%s\n' "${2#*'|'}" >&"$1"
}
answer "$ready" "$STAND_IN_READY"
[[ ${STAND_IN_READY/'|'/} == ready ]] || exit 0
while IFS= read -r -u "$requests" line; do
  directory=${line#* }
  mapfile -d '' -t arguments <"$directory/args"
  printf 'output of %s\n' "${arguments[0]}" >"$directory/000001.o"
  exec {done}<>"$directory/done"
  answer "$done" "${arguments[3]}"
  exec {done}>&-
done
JAVA
chmod +x "$TEST_DIR/bin/kcadm.sh" "$TEST_DIR/bin/java"

# run READY ANSWER: a run of its own that starts the session and makes one call; OUTPUT holds what it
# printed on both streams and its last line "status N" when the call came back; RUN_STATUS its status.
RUNS=0
run() {
  local work
  RUNS=$((RUNS + 1))
  work="$TEST_DIR/run-$RUNS"
  mkdir -p "$work/classes"
  : >"$work/classes/ReconcileSession.class"
  RUN_STATUS=0
  OUTPUT=$(
    STAND_IN_READY=$1 JAVA="$TEST_DIR/bin/java" timeout 30 bash -Eeuo pipefail -c '
      CONFIG_DIR=$1 WORK_DIR=$2 KCADM=$3 KCADM_CONFIG=/dev/null SESSION_MODE=required
      source "$CONFIG_DIR/reconcile-session.sh"
      trap stop_session EXIT
      start_session
      status=0
      session_kcadm get "$4" || status=$?
      printf "status %s\n" "$status"
    ' run "$CONFIG_DIR" "$work" "$TEST_DIR/bin/kcadm.sh" "$2" 2>&1
  ) || RUN_STATUS=$?
}

# expect_status LABEL READY ANSWER STATUS: the call comes back with its output and STATUS.
expect_status() {
  run "$2" "$3"
  [[ $RUN_STATUS == 0 && $OUTPUT == $'output of get\nstatus '"$4" ]] \
    || fail "$1: expected the call's output and status $4, got (exit $RUN_STATUS): $OUTPUT"
  printf '    %s\n' "$1"
}

# expect_stop LABEL READY ANSWER TEXT: the run stops with status 1 and TEXT among what it says.
expect_stop() {
  run "$2" "$3"
  [[ $RUN_STATUS == 1 && $OUTPUT == *"$4"* && $OUTPUT != *$'\nstatus '* ]] \
    || fail "$1: expected the run to stop with \"$4\", got (exit $RUN_STATUS): $OUTPUT"
  printf '    %s\n' "$1"
}

expect_status 'whole answers' 'ready' '0' 0
expect_status 'ready in two parts' 'rea|dy' '0' 0
expect_status 'status 0, its line end in the second part' 'ready' '0|' 0
expect_status 'status 10 in two parts' 'ready' '1|0' 10
expect_stop 'unavailable REASON in two parts' 'unavail|able: no class' '0' 'the session cannot start: unavailable: no class'
expect_stop 'failed REASON in two parts' 'ready' 'failed disk| full' 'call (failed disk full); the run stops here'
expect_stop 'the session dies in the middle of its answer' 'ready' '1!' \
  'call (the session JVM exited during the call); the run stops here'

printf 'Reconciliation session answers are read whole when they arrive in parts.\n'
