# shellcheck shell=bash
# Sourced by the stand-alone tests that run operator scripts inside a Keycloak container
# (tests/role-groups.sh, dk-read-only.sh, master-console.sh, site-clients.sh, inscribed-cms-roles.sh,
# skyapp-cms-editor.sh, sandbox-admin-local-client.sh, sandbox-site-clients.sh, place-client.sh,
# forms-skynotify-grants.sh): a whole run of a script with a JVM per kcadm and ReconcileJson call
# (KEYCLOAK_RECONCILE_SESSION=off) and with the reconciliation session (required;
# config/reconcile-session.sh) must print the same bytes, in the same order, and end with the same
# status: the release wizards read these lines. The test runs its container with
# KEYCLOAK_RECONCILE_SESSION=required, so that every other run of a script uses the session too (and a
# session that cannot start stops it); a run with KCADM_BIN (an injected kcadm failure) keeps a JVM
# per call.
#
# Needs CONTAINER (the test's container), fail and SESSION_PARITY_DIR (a directory of the host the
# test removes).
#
#   session_parity LABEL SETUP EXEC_OPTION... -- COMMAND...
# runs COMMAND in the container (docker exec with the options) once with off and once with required,
# SETUP (a function of the test, or :) before each run: a run that writes gets the same drift both
# times. The two logs hold stdout and stderr as one stream, merged inside the container in the order
# written, and a last line "exit STATUS"; their bytes must be equal. Prints both times and the status;
# SESSION_PARITY_LOG is the log of the run with the session.
#
#   session_parity_slow LABEL SETUP EXEC_OPTION... -- COMMAND...
# the same for a comparison whose run with a JVM per call takes minutes (app-assignments --check,
# role-groups --audit): whole only in the nightly and manual full runs (GITHUB_EVENT_NAME schedule
# or workflow_dispatch) and locally; a pull request's or a push's run makes the run with the session
# alone (SESSION_PARITY_LOG, its time). SESSION_PARITY_SLOW=1 or 0 overrides.
#
#   session_parity_begin [--slow] LABEL EXEC_OPTION... -- COMMAND...
#   session_parity_end
# the same comparisons, their runs with a JVM per call at once: begin starts that run and returns; end
# waits for those of every begin before it, then makes the runs with the session (seconds each) one
# after another, as an operator does, and compares each pair. Only for runs that write nothing, and nothing
# else may write between begin and end: every run reads the same realm. Each run gets a kcadm
# configuration of its own (a copy of KCADM_CONFIG, which kcadm rewrites when it renews its token).
# SESSION_PARITY_LOG after begin is the log its run with the session will write (read it after end).
# --slow is session_parity_slow's rule.

SESSION_PARITY_COUNT=0
# Read by the tests that source this file.
# shellcheck disable=SC2034
SESSION_PARITY_LOG=''

# session_files_to_tmp: the session's two files into the container's /tmp, for a test that copies the
# scripts it runs there one by one (a script finds its session next to it; one copied alone has none
# and keeps a JVM per call). Needs REPOSITORY_ROOT.
session_files_to_tmp() {
  docker exec -i "$CONTAINER" sh -c 'cat > /tmp/reconcile-session.sh' <"$REPOSITORY_ROOT/config/reconcile-session.sh"
  docker exec -i "$CONTAINER" sh -c 'cat > /tmp/ReconcileSession.java' <"$REPOSITORY_ROOT/config/ReconcileSession.java"
}

# session_parity_run MODE LOG EXEC_OPTION... -- COMMAND...: one run; SESSION_PARITY_SECONDS its time.
session_parity_run() {
  local mode=$1 log=$2 started=$SECONDS options=()
  shift 2
  while [[ $1 != -- ]]; do
    options+=("$1")
    shift
  done
  shift
  docker exec ${options[@]+"${options[@]}"} -e "KEYCLOAK_RECONCILE_SESSION=$mode" "$CONTAINER" \
    bash -c '"$@" 2>&1; printf "exit %s\n" "$?"' session-parity "$@" >"$log" \
    || fail "docker exec of the session parity run ($mode) failed"
  SESSION_PARITY_SECONDS=$((SECONDS - started))
}

# session_parity_same LABEL OFF ON OFF_SECONDS ON_SECONDS: the two logs' bytes are equal; says so.
session_parity_same() {
  if ! cmp -s "$2" "$3"; then
    diff "$2" "$3" >&2 || true
    fail "$1 printed other bytes with the reconciliation session than with a JVM per call"
  fi
  printf '    session parity: %s: the same %s line(s), %s; %ds with a JVM per call, %ds with the session\n' \
    "$1" "$(($(wc -l <"$3") - 1))" "$(tail -n 1 "$3")" "$4" "$5"
}

# session_parity_alone LABEL LOG SECONDS: the line of a slow comparison's run with the session alone.
session_parity_alone() {
  printf '    session parity: %s: %s line(s), %s; %ds with the session (the run with a JVM per call: nightly and manual full runs)\n' \
    "$1" "$(($(wc -l <"$2") - 1))" "$(tail -n 1 "$2")" "$3"
}

# session_parity_slow_runs: whether this run makes the slow comparisons' run with a JVM per call.
session_parity_slow_runs() {
  case ${SESSION_PARITY_SLOW:-${GITHUB_EVENT_NAME:-}} in
    0 | pull_request | push) return 1 ;;
  esac
}

session_parity() {
  local label=$1 setup=$2 off on off_seconds
  shift 2
  SESSION_PARITY_COUNT=$((SESSION_PARITY_COUNT + 1))
  off="$SESSION_PARITY_DIR/parity-$SESSION_PARITY_COUNT-off.log"
  on="$SESSION_PARITY_DIR/parity-$SESSION_PARITY_COUNT-session.log"
  "$setup"
  session_parity_run off "$off" "$@"
  off_seconds=$SESSION_PARITY_SECONDS
  "$setup"
  session_parity_run required "$on" "$@"
  SESSION_PARITY_LOG=$on
  session_parity_same "$label" "$off" "$on" "$off_seconds" "$SESSION_PARITY_SECONDS"
}

session_parity_slow() {
  local label=$1 setup=$2
  if session_parity_slow_runs; then
    session_parity "$@"
    return
  fi
  shift 2
  SESSION_PARITY_COUNT=$((SESSION_PARITY_COUNT + 1))
  SESSION_PARITY_LOG="$SESSION_PARITY_DIR/parity-$SESSION_PARITY_COUNT-session.log"
  "$setup"
  session_parity_run required "$SESSION_PARITY_LOG" "$@"
  session_parity_alone "$label" "$SESSION_PARITY_LOG" "$SESSION_PARITY_SECONDS"
}

# The comparisons begun and not ended: label, log name without its ending, the process id of the run
# with a JVM per call (empty when a slow comparison does not make it), and the options and command of
# the run with the session (all of them in one array, each with its place and length).
SESSION_PARITY_LABELS=()
SESSION_PARITY_BASES=()
SESSION_PARITY_OFF_PIDS=()
SESSION_PARITY_ARGUMENTS=()
SESSION_PARITY_PLACES=()
SESSION_PARITY_LENGTHS=()

# session_parity_own MODE BASE EXEC_OPTION... -- COMMAND...: one run with its own copy of KCADM_CONFIG;
# its log is BASE-MODE.log, its time BASE-MODE.seconds.
session_parity_own() {
  local mode=$1 base=$2 config argument arguments=()
  shift 2
  config="$KCADM_CONFIG.${base##*/}-$mode"
  docker exec "$CONTAINER" cp -p "$KCADM_CONFIG" "$config"
  for argument in "$@"; do
    arguments+=("${argument//"$KCADM_CONFIG"/$config}")
  done
  session_parity_run "$mode" "$base-$mode.log" "${arguments[@]}"
  printf '%s\n' "$SESSION_PARITY_SECONDS" >"$base-$mode.seconds"
}

session_parity_begin() {
  local slow=0 base off_pid=''
  if [[ $1 == --slow ]]; then
    slow=1
    shift
  fi
  SESSION_PARITY_COUNT=$((SESSION_PARITY_COUNT + 1))
  base="$SESSION_PARITY_DIR/parity-$SESSION_PARITY_COUNT"
  SESSION_PARITY_LABELS+=("$1")
  SESSION_PARITY_BASES+=("$base")
  shift
  if ((slow == 0)) || session_parity_slow_runs; then
    session_parity_own off "$base" "$@" &
    off_pid=$!
  fi
  SESSION_PARITY_OFF_PIDS+=("$off_pid")
  SESSION_PARITY_PLACES+=("${#SESSION_PARITY_ARGUMENTS[@]}")
  SESSION_PARITY_LENGTHS+=("$#")
  SESSION_PARITY_ARGUMENTS+=("$@")
  SESSION_PARITY_LOG="$base-required.log"
}

session_parity_end() {
  local index label base off_pid
  for index in "${!SESSION_PARITY_LABELS[@]}"; do
    off_pid=${SESSION_PARITY_OFF_PIDS[$index]}
    [[ -z $off_pid ]] || wait "$off_pid" \
      || fail "${SESSION_PARITY_LABELS[$index]}: the run with a JVM per call did not end"
  done
  for index in "${!SESSION_PARITY_LABELS[@]}"; do
    label=${SESSION_PARITY_LABELS[$index]}
    base=${SESSION_PARITY_BASES[$index]}
    off_pid=${SESSION_PARITY_OFF_PIDS[$index]}
    session_parity_own required "$base" \
      "${SESSION_PARITY_ARGUMENTS[@]:${SESSION_PARITY_PLACES[$index]}:${SESSION_PARITY_LENGTHS[$index]}}"
    if [[ -z $off_pid ]]; then
      session_parity_alone "$label" "$base-required.log" "$(<"$base-required.seconds")"
      continue
    fi
    session_parity_same "$label" "$base-off.log" "$base-required.log" \
      "$(<"$base-off.seconds")" "$(<"$base-required.seconds")"
  done
  SESSION_PARITY_LABELS=()
  SESSION_PARITY_BASES=()
  SESSION_PARITY_OFF_PIDS=()
  SESSION_PARITY_ARGUMENTS=()
  SESSION_PARITY_PLACES=()
  SESSION_PARITY_LENGTHS=()
}
