#!/usr/bin/env bash
# Runs inside a test's Keycloak container (copied to /tmp by tests/kcadm-resident.sh): one JVM that
# answers the test's own kcadm calls, with the image's reconciliation session class
# (config/ReconcileSession.java, which runs each call as a kcadm.sh JVM of its own would: the same
# bytes on stdout and stderr, in the same order, and the same status).
#   start                        compiles the class and becomes that JVM (docker exec -d)
#   ready                        waits until it answers; its log and status 1 when it does not
#   call stdin|no-stdin ARG...   one kcadm call; status 96 when the JVM does not run (nothing was
#                                sent), 97 when it was lost during the call
set -Eeuo pipefail

# Another directory: tests/check-session-answer.sh alone.
DIR=${KCADM_RESIDENT_DIR:-/tmp/kcadm-resident}
BIN=/opt/keycloak/bin

running() {
  [[ -s $DIR/pid && -s $DIR/ready && $(<"$DIR/ready") == ready ]] \
    && grep -q kcadm-resident/classes "/proc/$(<"$DIR/pid")/cmdline" 2>/dev/null
}

case ${1:-} in
  start)
    cd "$DIR"
    exec </dev/null >"$DIR/log" 2>&1
    rm -f "$DIR/ready" "$DIR/requests" "$DIR/pid"
    java=${JAVA_HOME:+$JAVA_HOME/bin/}java
    "$java" -XX:TieredStopAtLevel=1 -XX:+UseSerialGC -m jdk.compiler/com.sun.tools.javac.Main \
      -d "$DIR/classes" "$DIR/ReconcileSession.java"
    mkfifo "$DIR/requests"
    # Held open by the JVM too, so the FIFO always has a writer and the JVM lives as long as the container.
    exec 3<>"$DIR/requests"
    jar=("$BIN"/client/keycloak-admin-cli-*.jar)
    printf '%s\n' "$$" >"$DIR/pid"
    cd /
    # KC_OPTS is split into options, as kcadm.sh splits it.
    # shellcheck disable=SC2086
    exec "$java" ${KC_OPTS:-} -cp "${jar[0]}:$DIR/classes" --add-opens=java.base/java.security=ALL-UNNAMED \
      --enable-native-access=ALL-UNNAMED "-Dkc.lib.dir=$BIN/client/lib" ReconcileSession "$DIR" ''
    ;;
  ready)
    for ((attempt = 0; attempt < 300; attempt++)); do
      [[ ! -s $DIR/ready ]] || break
      sleep 0.2
    done
    running || { cat "$DIR/ready" "$DIR/log" >&2 || true; exit 1; }
    ;;
  call)
    stdin=$2
    shift 2
    running || exit 96
    request=$(mktemp -d "$DIR/call.XXXXXX")
    printf '%s\0' "$@" >"$request/args"
    [[ $stdin == no-stdin ]] || cat >"$request/stdin"
    mkfifo "$request/done"
    exec {done_fd}<>"$request/done"
    printf 'kcadm %s\n' "$request" 1<>"$DIR/requests"
    # A read that ends after its second keeps what it has read so far, as session_call does.
    status='' part=''
    until IFS= read -r -t 1 -u "$done_fd" part; do
      status+=$part
      part=''
      running || { printf 'the resident kcadm JVM exited during a call\n' >&2; exit 97; }
    done
    status+=$part
    [[ $status =~ ^[0-9]+$ ]] || { printf 'the resident kcadm JVM failed: %s\n' "$status" >&2; exit 97; }
    for segment in "$request"/[0-9]*; do
      case $segment in
        *.o) cat -- "$segment" ;;
        *.e) cat -- "$segment" >&2 ;;
      esac
    done
    rm -rf -- "$request"
    exit "$status"
    ;;
  *)
    printf 'usage: kcadm-resident-container.sh start|ready|call stdin|no-stdin ARG...\n' >&2
    exit 2
    ;;
esac
