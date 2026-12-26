#!/usr/bin/env bash
# The reconciliation session's answers (config/reconcile-session.sh) are read whole on a slow machine
# too: a line that arrives in two parts, the script's one-second read ending between them, is the
# same line. Runs start_session and session_call against a stand-in for the session JVM that writes
# every answer in two parts, more than a second apart. No Keycloak, no kcadm, no Docker; Java for the
# answers config/ReconcileSession.java itself writes.
#
# What it proves:
#   - the "ready" line and an "unavailable REASON" line in two parts are read whole;
#   - so are the statuses: 0 is 0, not an empty answer that stops the run; 10 is 10, not 0;
#   - "failed REASON" in two parts stops the run with its whole reason;
#   - a session that dies in the middle of its answer still stops the run at once;
#   - an answer that arrives whole is read as before;
#   - the tests' own resident kcadm JVM (tests/kcadm-resident-container.sh) reads its answers so too;
#   - a read whose second ends just after it took the line end (bash then says it timed out) does not
#     leave the script waiting for a line that never comes: the session ends each answer with an empty
#     line, which reaches neither the answer nor the next call. Its own signal() writes these.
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
# third argument (after the command and --config FILE); "|" is where the stand-in waits, "||" where it
# waits over two of the script's reads, "!" where it dies.
cat >"$TEST_DIR/bin/java" <<'JAVA'
#!/usr/bin/env bash
set -Eeuo pipefail
unset -f read # late_reads
while [[ $1 != ReconcileSession ]]; do shift; done
session=$2
exec {ready}<>"$session/ready" {requests}<>"$session/requests"
answer() { # answer FD TEXT FIFO
  if [[ ${STAND_IN_SIGNAL:-0} == 1 ]]; then
    "$SIGNAL_JAVA" -cp "$SIGNAL_CLASSES" Signal "$3" "$2"
    return
  fi
  if [[ $2 == *'!'* ]]; then
    printf '%s' "${2%%'!'*}" >&"$1"
    exit 1
  fi
  if [[ $2 == *'|'* ]]; then
    printf '%s' "${2%%'|'*}" >&"$1"
    if [[ $2 == *'||'* ]]; then sleep 2.5; else sleep 1.5; fi
  fi
  printf '%s\n' "${2##*'|'}" >&"$1"
}
answer "$ready" "$STAND_IN_READY" "$session/ready"
[[ ${STAND_IN_READY/'|'/} == ready ]] || exit 0
while IFS= read -r -u "$requests" line; do
  directory=${line#* }
  mapfile -d '' -t arguments <"$directory/args"
  printf 'output of %s\n' "${arguments[0]}" >"$directory/000001.o"
  exec {done}<>"$directory/done"
  answer "$done" "${arguments[3]}" "$directory/done"
  exec {done}>&-
done
JAVA
chmod +x "$TEST_DIR/bin/kcadm.sh" "$TEST_DIR/bin/java"

# With STAND_IN_SIGNAL=1 the stand-in's answers are written by ReconcileSession.signal itself.
# The class needs Java 18 or later (the image has 21); a runner's own java may be older.
SIGNAL_JAVA_HOME=${JAVA_HOME_21_X64:-${JAVA_HOME:-}}
export SIGNAL_JAVA=${SIGNAL_JAVA_HOME:+$SIGNAL_JAVA_HOME/bin/}java SIGNAL_CLASSES="$TEST_DIR/signal"
mkdir "$SIGNAL_CLASSES"
cat >"$SIGNAL_CLASSES/Signal.java" <<'JAVA'
public final class Signal {
    public static void main(String[] args) throws Exception {
        var signal = ReconcileSession.class.getDeclaredMethod("signal", java.nio.file.Path.class, String.class);
        signal.setAccessible(true);
        signal.invoke(null, java.nio.file.Path.of(args[0]), args[1]);
    }
}
JAVA
"$SIGNAL_JAVA" -m jdk.compiler/com.sun.tools.javac.Main -d "$SIGNAL_CLASSES" \
  "$CONFIG_DIR/ReconcileSession.java" "$SIGNAL_CLASSES/Signal.java" || fail 'ReconcileSession.java did not compile'

# late_reads: from here on, in this shell and the bash scripts it starts, a read that took a line says
# that it timed out, once for every line it then gives back: bash's own answer when the read's second
# ends between the line end and its return.
late_reads() {
  # shellcheck disable=SC2317
  read() {
    builtin read "$@" || return
    if [[ ${READ_LATE:-1} == 1 ]]; then
      READ_LATE=0
      return 142
    fi
    READ_LATE=1
  }
  export -f read
}

# run READY ANSWER...: a run of its own that starts the session and makes one call for each ANSWER;
# OUTPUT holds what it printed on both streams, with a line "status N" after each call that came back;
# RUN_STATUS its status (124: it was still waiting after 15 seconds).
RUNS=0
run() {
  local work
  RUNS=$((RUNS + 1))
  work="$TEST_DIR/run-$RUNS"
  mkdir -p "$work/classes"
  : >"$work/classes/ReconcileSession.class"
  RUN_STATUS=0
  OUTPUT=$(
    STAND_IN_READY=$1 JAVA="$TEST_DIR/bin/java" timeout 15 bash -Eeuo pipefail -c '
      CONFIG_DIR=$1 WORK_DIR=$2 KCADM=$3 KCADM_CONFIG=/dev/null SESSION_MODE=required
      source "$CONFIG_DIR/reconcile-session.sh"
      trap stop_session EXIT
      start_session
      for answer in "${@:4}"; do
        status=0
        session_kcadm get "$answer" || status=$?
        printf "status %s\n" "$status"
      done
    ' run "$CONFIG_DIR" "$work" "$TEST_DIR/bin/kcadm.sh" "${@:2}" 2>&1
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
expect_status 'status 10, a whole read without a byte between its parts' 'ready' '1||0' 10
expect_stop 'unavailable REASON in two parts' 'unavail|able: no class' '0' 'the session cannot start: unavailable: no class'
expect_stop 'failed REASON in two parts' 'ready' 'failed disk| full' 'call (failed disk full); the run stops here'
expect_stop 'the session dies in the middle of its answer' 'ready' '1!' \
  'call (the session JVM exited during the call); the run stops here'

# resident ANSWER: one call of tests/kcadm-resident-container.sh to the stand-in, which runs as the
# JVM that script starts would (its pid file, and its class path on its command line).
resident() {
  local directory="$TEST_DIR/resident-$((++RUNS))/kcadm-resident" pid
  mkdir -p "$directory/classes"
  mkfifo "$directory/requests"
  STAND_IN_READY=ready "$TEST_DIR/bin/java" -cp "$directory/classes" ReconcileSession "$directory" '' </dev/null >/dev/null 2>&1 &
  pid=$!
  printf '%s\n' "$pid" >"$directory/pid"
  RUN_STATUS=0
  OUTPUT=$(
    export KCADM_RESIDENT_DIR=$directory
    bash "$SCRIPT_DIR/kcadm-resident-container.sh" ready 2>&1 \
      && timeout 15 bash "$SCRIPT_DIR/kcadm-resident-container.sh" call no-stdin get --config /dev/null "$1" 2>&1
  ) || RUN_STATUS=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# expect_resident LABEL ANSWER STATUS OUTPUT
expect_resident() {
  resident "$2"
  [[ $RUN_STATUS == "$3" && $OUTPUT == "$4" ]] \
    || fail "$1: expected status $3 and \"$4\", got (exit $RUN_STATUS): $OUTPUT"
  printf '    %s\n' "$1"
}

expect_resident 'resident JVM: a whole answer' '0' 0 'output of get'
expect_resident 'resident JVM: status 0, its line end in the second part' '0|' 0 'output of get'
expect_resident 'resident JVM: status 10 in two parts' '1|0' 10 'output of get'
expect_resident 'resident JVM: status 10, a whole read without a byte between its parts' '1||0' 10 'output of get'
expect_resident 'resident JVM: failed REASON in two parts' 'failed disk| full' 97 \
  'the resident kcadm JVM failed: failed disk full'
expect_resident 'resident JVM: it dies in the middle of its answer' '1!' 97 \
  'the resident kcadm JVM exited during a call'

# The answers of ReconcileSession.signal, read in time and by reads that end just after the line end.
export STAND_IN_SIGNAL=1
expect_three() {
  run ready 10 0 7
  [[ $RUN_STATUS == 0 && $OUTPUT == $'output of get\nstatus 10\noutput of get\nstatus 0\noutput of get\nstatus 7' ]] \
    || fail "$1: expected the statuses 10, 0 and 7 of three calls, got (exit $RUN_STATUS): $OUTPUT"
  printf '    %s\n' "$1"
}
expect_three "signal(): three calls in a row, each its own answer"
expect_resident 'signal(): resident JVM' '10' 10 'output of get'
late_reads
expect_three "signal(): three calls in a row, every read ends just after the line end"
expect_stop 'signal(): unavailable REASON, the read ends just after the line end' 'unavailable: no class' '0' \
  'the session cannot start: unavailable: no class'
expect_stop 'signal(): failed REASON, the read ends just after the line end' 'ready' 'failed disk full' \
  'call (failed disk full); the run stops here'
expect_resident 'signal(): resident JVM, the read ends just after the line end' '10' 10 'output of get'
expect_resident 'signal(): resident JVM, failed REASON, the read ends just after the line end' 'failed disk full' 97 \
  'the resident kcadm JVM failed: failed disk full'

printf 'Reconciliation session answers are read whole, in parts and at the end of a read.\n'
