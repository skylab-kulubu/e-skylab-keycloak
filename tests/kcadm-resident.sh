# shellcheck shell=bash
# Sourced by tests/kcadm-rest.sh: the tests' own kcadm calls that are not REST reads (their fixtures,
# drifts and clean-ups) in one JVM a container instead of a JVM a call.
#
# A kcadm.sh call is a docker exec and a new JVM (about a second on a CI runner), and a test writes
# tens to hundreds of times. kcadm_resident_start starts one JVM in the test's Keycloak container
# that runs kcadm's own classes for each call (tests/kcadm-resident-container.sh, with the image's
# config/ReconcileSession.java); kcadm_call sends a call there.
#
# Only a test's own kcadm function calls kcadm_call. The operator scripts and the reconciler
# (config/*.sh), the injected failures (KCADM_BIN) and the comparisons with a JVM per call
# (tests/session-parity.sh, stage_reconcile_session_parity) run kcadm.sh as in production.
#
# KCADM_RESIDENT=0 turns it off: every call is a kcadm.sh of its own.

# kcadm_resident_start CONTAINER: starts the JVM (after Keycloak is up; any time before the first
# call that should use it) and waits until it answers. Exported, so a child script of the run uses it.
kcadm_resident_start() {
  local container=$1 root
  [[ ${KCADM_RESIDENT:-1} != 0 ]] || return 0
  root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
  # ready and pid of a JVM the container had before a restart would answer for the new one.
  docker exec -i "$container" bash -c 'mkdir -p /tmp/kcadm-resident/classes && rm -f /tmp/kcadm-resident/ready /tmp/kcadm-resident/pid && cat >/tmp/kcadm-resident/ReconcileSession.java' \
    <"$root/config/ReconcileSession.java"
  docker exec -i "$container" bash -c 'cat >/tmp/kcadm-resident/container.sh' \
    <"$root/tests/kcadm-resident-container.sh"
  docker exec -d "$container" bash /tmp/kcadm-resident/container.sh start
  docker exec "$container" bash /tmp/kcadm-resident/container.sh ready || {
    printf 'the resident kcadm JVM did not start in %s (KCADM_RESIDENT=0 runs without it)\n' "$container" >&2
    return 1
  }
  export KCADM_RESIDENT_CONTAINER=$container
}

# kcadm_resident_takes COMMAND ARG...: whether the resident JVM runs this call. Not taken: a login
# (config), a set-password that would ask for the password, and what ends or replaces kcadm's own
# command line (--help, -x, --v2).
kcadm_resident_takes() {
  local command=$1 argument password=0
  shift
  for argument in "$@"; do
    case $argument in
      --v2 | --help | -h | -x) return 1 ;;
      -p | --new-password | --new-password=*) password=1 ;;
    esac
  done
  case $command in
    get | create | update | delete | add-roles | remove-roles | get-roles) return 0 ;;
    set-password) ((password)) ;;
    *) return 1 ;;
  esac
}

# kcadm_call CONTAINER COMMAND ARG...: kcadm COMMAND ARG... in the container; in the resident JVM
# when it runs there and takes the call, otherwise with kcadm.sh. stdin reaches the resident JVM only
# when the call reads it (-f -); it is kept in a file, so that kcadm.sh still gets it when the JVM is gone.
kcadm_call() {
  local container=$1 previous='' argument input='' status=0
  shift
  if [[ ${KCADM_RESIDENT:-1} != 0 && ${KCADM_RESIDENT_CONTAINER:-} == "$container" ]] && kcadm_resident_takes "$@"; then
    for argument in "$@"; do
      if [[ $argument == --file=- || ( $argument == - && ( $previous == -f || $previous == --file ) ) ]]; then
        input=$(mktemp "${TMPDIR:-/tmp}/kcadm-stdin.XXXXXX")
        cat >"$input"
        break
      fi
      previous=$argument
    done
    if [[ -n $input ]]; then
      docker exec -i "$container" bash /tmp/kcadm-resident/container.sh call stdin "$@" <"$input" || status=$?
    else
      docker exec "$container" bash /tmp/kcadm-resident/container.sh call no-stdin "$@" || status=$?
    fi
    # 96: the JVM is gone (the container restarted) and nothing was sent.
    if ((status == 96)); then
      status=0
      docker exec -i "$container" /opt/keycloak/bin/kcadm.sh "$@" <"${input:-/dev/null}" || status=$?
    fi
    [[ -z $input ]] || rm -f "$input"
    return "$status"
  fi
  docker exec -i "$container" /opt/keycloak/bin/kcadm.sh "$@"
}
